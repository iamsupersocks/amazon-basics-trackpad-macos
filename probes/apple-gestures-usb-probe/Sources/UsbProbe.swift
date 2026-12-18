#if canImport(IOUSBHost)
import CoreGraphics
import Darwin
import Dispatch
import Foundation
import IOKit
import IOUSBHost

enum ProbeMode: Sendable {
    case present
    case waitForConnection
    case rearm
}

struct ProbeOptions: Sendable {
    let mode: ProbeMode
    let waitSeconds: Int
    let captureSeconds: Int
    let maximumCompletions: Int
    let stream: Bool
    let continuous: Bool
    let service: Bool
    let resetPresent: Bool
    let waitForever: Bool
    let recoverPresent: Bool
}

enum ProbeExit {
    static let contactsObserved: Int32 = 0
    static let usage: Int32 = 1
    static let inconclusive: Int32 = 2
    static let absent: Int32 = 3
    static let restoreUnverified: Int32 = 4
    static let mouseOnly: Int32 = 7
    static let noContact: Int32 = 8
    static let rearmRefused: Int32 = 9
    static let missingAccess: Int32 = 10
    static let deviceGone: Int32 = 20
    static let resetRefused: Int32 = 21
    static let resetFailed: Int32 = 22
    static let resetNotRepublished: Int32 = 23
}

/// Result of the single service-mode software reset, handed from the
/// reset queue back to the control queue.
private enum ResetOutcome: Sendable {
    case done
    case refused(String)
    case failed(String)
}

enum KernelCodes {
    static let success: IOReturn = 0
    static let aborted = IOReturn(bitPattern: 0xE000_02EB)
    static let serviceTerminatedMessage: UInt32 = 0xE000_0010
    static let servicePlane = "IOService"
    static let appleHIDDriverClass = "AppleUserHIDDevice"
    static let genericHIDDriverClass = "IOHIDDevice"
    static let controlTimeoutSeconds: TimeInterval = 1.0
    static let interfacePollSeconds = 2
    static let rematchPollSeconds = 3
    static let finishBudgetSeconds = 20
    static let heartbeatSeconds = 1
}

let probeClockOrigin = DispatchTime.now()
nonisolated(unsafe) var probeLogDescriptor: Int32 = STDOUT_FILENO

func writeAll(_ descriptor: Int32, _ text: String) -> Int32 {
    let bytes = Array(text.utf8)
    var offset = 0
    while offset < bytes.count {
        let written = bytes.withUnsafeBytes { raw in
            Darwin.write(descriptor, raw.baseAddress! + offset, raw.count - offset)
        }
        if written < 0 {
            let failure = errno
            if failure == EINTR {
                continue
            }
            return failure
        }
        offset += written
    }
    return 0
}

func probeLog(_ message: String) {
    let origin = probeClockOrigin.uptimeNanoseconds
    let current = DispatchTime.now().uptimeNanoseconds
    let elapsed = (current >= origin ? current - origin : 0) / 1_000_000
    _ = writeAll(probeLogDescriptor, "[+\(elapsed)ms] \(message)\n")
}

func returnText(_ status: IOReturn) -> String {
    HexCodec.number(UInt32(bitPattern: status), digits: 8)
}

enum StreamWrite {
    case sent
    case dropped
    case broken
}

final class StreamSink: @unchecked Sendable {
    private let lock = NSLock()
    private var broken = false
    private(set) var droppedLines = 0

    func prepare() {
        var status = stat()
        guard fstat(STDOUT_FILENO, &status) == 0, status.st_mode & S_IFMT == S_IFIFO else {
            return
        }
        let flags = fcntl(STDOUT_FILENO, F_GETFL)
        if flags >= 0 {
            _ = fcntl(STDOUT_FILENO, F_SETFL, flags | O_NONBLOCK)
        }
    }

    func send(_ line: String) -> StreamWrite {
        lock.lock()
        defer { lock.unlock() }
        if broken {
            return .broken
        }
        let failure = writeAll(STDOUT_FILENO, line)
        if failure == 0 {
            return .sent
        }
        if failure == EAGAIN {
            droppedLines += 1
            return .dropped
        }
        broken = true
        return .broken
    }
}

final class ReadLane: @unchecked Sendable {
    let label: String
    let endpointAddress: UInt8
    let pipe: IOUSBHostPipe
    let buffer: NSMutableData
    let expectsTouch: Bool
    var submissions = 0
    var completions = 0
    var failures = 0
    var emptyCompletions = 0
    var outstanding = false
    var stopRequested = false

    init(label: String, endpointAddress: UInt8, pipe: IOUSBHostPipe, bufferLength: Int, expectsTouch: Bool) {
        self.label = label
        self.endpointAddress = endpointAddress
        self.pipe = pipe
        self.buffer = NSMutableData(length: bufferLength) ?? NSMutableData()
        self.expectsTouch = expectsTouch
    }
}

final class CaptureEvidence: @unchecked Sendable {
    var validMouseReports = 0
    var validTouchReports = 0
    var malformedReports = 0
    var touchReportsWithContacts = 0
    var maximumActiveContacts = 0
    var richestReport: TouchReport?
    var distinctActiveIDs = Set<Int>()
    var totalCompletions = 0
}

private struct InterfaceRecord {
    let service: io_service_t
    let number: Int
    let interfaceClass: Int
    let interfaceSubclass: Int
    let interfaceProtocol: Int
}

private enum InterfaceListing {
    case complete([InterfaceRecord])
    case uncertain(String)
}

final class UsbGestureProbe: @unchecked Sendable {
    private let options: ProbeOptions
    private let controlQueue = DispatchQueue(label: "apple-gestures-usb-probe.control", qos: .userInteractive)
    private let rawQueue = DispatchQueue(label: "apple-gestures-usb-probe.raw")
    private let watchdogQueue = DispatchQueue(label: "apple-gestures-usb-probe.watchdog")
    private var notificationPort: IONotificationPortRef?
    private var publishIterator: io_iterator_t = 0
    private var signalSources: [DispatchSourceSignal] = []
    private var waitTimer: DispatchWorkItem?
    private var liftTimer: DispatchWorkItem?
    private var rearmSequence = RearmSequence()
    private var heartbeat: DispatchSourceTimer?
    private var deviceService: io_service_t = 0
    private var device: IOUSBHostDevice?
    private var interfaceServices: [io_service_t] = []
    private var interfacesByNumber: [Int: IOUSBHostInterface] = [:]
    private var lanes: [ReadLane] = []
    private let evidence = CaptureEvidence()
    private var contactGate = StreamContactGate()
    private let sink = StreamSink()
    private var consumerGone = false
    private var readLossReported = false
    private var reportGate: RearmReportGate
    private var handlingDevice = false
    private var seized = false
    private var configurationAdequate = false
    private var ready = false
    private var finishing = false
    private var interrupted = false
    private var notes: [String] = []
    private let disconnectLock = NSLock()
    private var disconnectedFlag = false
    private let resetQueue = DispatchQueue(label: "apple-gestures-usb-probe.reset")
    private let resetGroup = DispatchGroup()
    private var resetTarget: io_service_t = 0
    private var resetOriginal: ResetIdentity?
    private var resetAttempted = false
    private var publicationGeneration: UInt64 = 0
    private var mouseFallback = MouseFallbackGate()
    private let resetLock = NSLock()
    private var resetCancelled = false
    private var resetInFlight = false
    private var mainPathTouched = false

    init(options: ProbeOptions) {
        self.options = options
        self.reportGate = RearmReportGate(rearm: options.mode == .rearm)
    }

    private var verbose: Bool {
        !options.stream
    }

    private var isDisconnected: Bool {
        disconnectLock.lock()
        defer { disconnectLock.unlock() }
        return disconnectedFlag
    }

    func start() {
        _ = probeClockOrigin.uptimeNanoseconds
        signal(SIGPIPE, SIG_IGN)
        if options.stream {
            sink.prepare()
        }
        if !options.continuous {
            let rearmBudget = options.mode == .rearm ? RearmRules.liftSeconds + RearmRules.transitionBudgetSeconds : 0
            let budget = options.waitSeconds + options.captureSeconds + 20 + rearmBudget
            watchdogQueue.asyncAfter(deadline: .now() + .seconds(budget)) {
                probeLog("WATCHDOG hard budget \(budget)s exceeded; restoration unverified; unplug and replug the device")
                _exit(ProbeExit.restoreUnverified)
            }
        }
        controlQueue.async { [self] in
            begin()
        }
    }

    private func begin() {
        installSignalHandlers()
        if options.stream {
            startHeartbeat()
        }
        let modeName: String
        switch options.mode {
        case .present:
            modeName = "present"
        case .waitForConnection:
            modeName = "wait"
        case .rearm:
            modeName = "rearm"
        }
        let captureText = options.continuous ? "continuous" : "\(options.captureSeconds)s"
        let serviceText: String
        if !options.service {
            serviceText = ""
        } else if options.waitForever {
            serviceText = " service=wait-forever"
        } else {
            serviceText = " service=reset-present"
        }
        probeLog("probe start mode=\(modeName) stream=\(options.stream) vid=\(HexCodec.number(ProbeLayout.vendorID, digits: 4)) pid=\(HexCodec.number(ProbeLayout.productID, digits: 4)) wait=\(options.waitSeconds)s capture=\(captureText)\(serviceText)")
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else {
            finish(reason: "notification port unavailable", early: ("INCONCLUSIVE", ProbeExit.inconclusive))
        }
        IONotificationPortSetDispatchQueue(port, controlQueue)
        notificationPort = port
        guard let matching = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary? else {
            finish(reason: "matching dictionary unavailable", early: ("INCONCLUSIVE", ProbeExit.inconclusive))
        }
        matching["idVendor"] = ProbeLayout.vendorID
        matching["idProduct"] = ProbeLayout.productID
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceMatchingCallback = { context, iterator in
            guard let context else {
                return
            }
            Unmanaged<UsbGestureProbe>.fromOpaque(context).takeUnretainedValue().handlePublished(iterator: iterator)
        }
        let notificationType = options.mode == .waitForConnection ? kIOFirstPublishNotification : kIOPublishNotification
        let status = IOServiceAddMatchingNotification(port, notificationType, matching as CFDictionary, callback, refcon, &publishIterator)
        guard status == KERN_SUCCESS else {
            finish(reason: "IOServiceAddMatchingNotification failed \(returnText(status))", early: ("INCONCLUSIVE", ProbeExit.inconclusive))
        }
        let existing = drain(publishIterator)
        switch options.mode {
        case .present, .rearm:
            stopNotifications()
            if existing.isEmpty {
                finish(reason: "no matching IOUSBHostDevice present", early: ("ABSENT", ProbeExit.absent))
            }
            if existing.count > 1 {
                for service in existing {
                    IOObjectRelease(service)
                }
                finish(reason: "\(existing.count) matching devices present, refusing to choose", early: ("INCONCLUSIVE_AMBIGUOUS", ProbeExit.inconclusive))
            }
            handlingDevice = true
            if options.mode == .rearm {
                beginRearm(existing[existing.startIndex])
            } else {
                takeDevice(existing[existing.startIndex])
            }
        case .waitForConnection:
            if options.resetPresent {
                chooseResetTarget(existing)
            } else if options.recoverPresent {
                _ = acceptConnection(existing, initial: true)
            } else {
                for service in existing {
                    probeLog("already present device registryID=\(registryID(service)) ignored; unplug then replug it during the wait window")
                    IOObjectRelease(service)
                }
            }
            if options.service && options.waitForever {
                probeLog("WAITING for connection, recover missed publication=\(options.recoverPresent)")
            } else if options.resetPresent {
                limitResetWait(seconds: options.waitSeconds)
                probeLog("WAITING for the republished reset target, bounded \(options.waitSeconds)s (service reset-present, initial registry ignored)")
            } else {
                let timer = DispatchWorkItem { [weak self] in
                    self?.finish(reason: "no new connection within \(self?.options.waitSeconds ?? 0)s", early: ("WAIT_TIMEOUT", ProbeExit.absent))
                }
                waitTimer = timer
                controlQueue.asyncAfter(deadline: .now() + .seconds(options.waitSeconds), execute: timer)
                probeLog("WAITING for next connection, bounded \(options.waitSeconds)s")
            }
            if options.service {
                if sink.send("#waiting\n") == .broken {
                    finish(reason: "stream consumer gone (waiting marker write failed)", early: nil)
                }
                scheduleReset()
            }
        }
    }

    private func limitResetWait(seconds: Int) {
        let timer = DispatchWorkItem { [weak self] in
            self?.finish(reason: "reset target not republished within \(seconds)s", early: ("RESET_NOT_REPUBLISHED", ProbeExit.resetNotRepublished))
        }
        waitTimer = timer
        controlQueue.asyncAfter(deadline: .now() + .seconds(seconds), execute: timer)
    }

    private func acceptConnection(_ batch: [io_service_t], initial: Bool) -> Bool {
        publicationGeneration &+= 1
        let generation = publicationGeneration
        let identities = batch.map { readResetIdentity($0) }
        let snapshot = batch.isEmpty ? [] : presentIdentities()
        switch ResetRules.connection(published: identities, present: snapshot, initial: initial, recover: options.recoverPresent) {
        case .seize:
            checkRecoveryAccess()
            return true
        case .wait:
            for service in batch { IOObjectRelease(service) }
        case .refuse:
            for service in batch { IOObjectRelease(service) }
            let reason = ResetRules.permanentRefusal(published: identities, present: snapshot) ?? "inconsistent connection"
            if options.recoverPresent {
                finish(reason: reason, early: ("RESET_REFUSED", ProbeExit.resetRefused))
            }
            probeLog("connection refused: \(reason); still waiting")
        case .recheck:
            let target = batch[0]
            let original = identities[0]
            probeLog("missed publication: checking the same device once after stabilization")
            controlQueue.asyncAfter(deadline: .now() + .milliseconds(600)) { [self] in
                guard generation == publicationGeneration, !handlingDevice, !finishing, !resetAttempted else {
                    IOObjectRelease(target)
                    return
                }
                let present = presentIdentities()
                if present?.isEmpty == true {
                    IOObjectRelease(target)
                    probeLog("candidate disconnected; still waiting")
                    return
                }
                guard ResetRules.canRecover(original: original, current: readResetIdentity(target), present: present,
                                            waiting: !handlingDevice && !finishing, attempted: resetAttempted) else {
                    IOObjectRelease(target)
                    finish(reason: "recovery identity or snapshot changed", early: ("RESET_REFUSED", ProbeExit.resetRefused))
                }
                checkRecoveryAccess()
                resetOriginal = original
                resetTarget = target
                if sink.send("#reset\n") == .broken {
                    finish(reason: "stream consumer gone before recovery", early: nil)
                }
                limitResetWait(seconds: ResetRules.recoveryWaitSeconds)
                scheduleReset()
            }
        }
        return false
    }

    private func checkRecoveryAccess() {
        if options.recoverPresent && !CGPreflightPostEventAccess() {
            finish(reason: "event access missing before reconnect", early: ("POST_ACCESS_MISSING", ProbeExit.missingAccess))
        }
    }

    /// Service reset-present only, before the initial registry is
    /// released: exactly one present service with the strict identity is
    /// kept retained as the reset target; anything else finishes with
    /// nothing touched.
    private func chooseResetTarget(_ existing: [io_service_t]) {
        switch ResetRules.selection(presentCount: existing.count) {
        case .absent:
            finish(reason: "no matching IOUSBHostDevice present to reset, nothing touched", early: ("ABSENT", ProbeExit.absent))
        case .ambiguous(let count):
            for service in existing {
                IOObjectRelease(service)
            }
            finish(reason: "\(count) matching devices present, refusing to choose a reset target, nothing touched", early: ("RESET_REFUSED", ProbeExit.resetRefused))
        case .single:
            break
        }
        let target = existing[existing.startIndex]
        let identity = readResetIdentity(target)
        probeLog("reset candidate \(identity.summary)")
        if let refusal = ResetRules.identityRefusal(identity) {
            IOObjectRelease(target)
            finish(reason: "reset target refused: \(refusal); nothing touched", early: ("RESET_REFUSED", ProbeExit.resetRefused))
        }
        resetTarget = target
        resetOriginal = identity
        probeLog("already present device registryID=\(registryID(target)) kept as the single reset target; never seized by the waiting path")
    }

    /// Control queue, after WAITING and `#waiting`. Hands the target to the
    /// reset queue exactly once per process, so the control queue stays
    /// free for the first-publish callback of the republished pad.
    private func scheduleReset() {
        guard options.resetPresent || options.recoverPresent, !resetAttempted, !finishing, resetTarget != 0, let original = resetOriginal else {
            return
        }
        resetAttempted = true
        let target = resetTarget
        resetTarget = 0
        resetGroup.enter()
        probeLog("RESET scheduled once on the reset queue for registryID=\(registryID(target))")
        resetQueue.async { [self] in
            runReset(target, original: original)
        }
    }

    /// Reset queue. Skipped when `finish` has started or the waiting path
    /// already took a device. The target retain is released here, once
    /// the reset block is done.
    private func runReset(_ target: io_service_t, original: ResetIdentity) {
        defer {
            IOObjectRelease(target)
            resetGroup.leave()
        }
        resetLock.lock()
        let skip: String?
        if resetCancelled {
            skip = "finish already started"
        } else if mainPathTouched {
            skip = "the waiting path already took a republished device"
        } else {
            skip = nil
            resetInFlight = true
        }
        resetLock.unlock()
        if let skip {
            probeLog("RESET skipped: \(skip)")
            return
        }
        let watchdog = DispatchWorkItem { [weak self] in
            self?.resetWatchdogFired()
        }
        watchdogQueue.asyncAfter(deadline: .now() + .seconds(ResetRules.watchdogSeconds), execute: watchdog)
        let outcome = performReset(target, original: original)
        watchdog.cancel()
        resetLock.lock()
        resetInFlight = false
        resetLock.unlock()
        controlQueue.async { [weak self] in
            self?.resetCompleted(outcome)
        }
    }

    /// Reset queue. Identity and registryID re-check, then exactly one
    /// seize, one software reset and the destruction of that handle. No
    /// other request is sent on it.
    private func performReset(_ target: io_service_t, original: ResetIdentity) -> ResetOutcome {
        if options.recoverPresent, let refusal = ResetRules.permanentRefusal(published: [original], present: presentIdentities()) {
            return .refused(refusal)
        }
        if let refusal = ResetRules.recheckRefusal(readResetIdentity(target), original: original) {
            return .refused(refusal)
        }
        resetLock.lock()
        let cancelled = resetCancelled || mainPathTouched
        resetLock.unlock()
        guard !cancelled else { return .refused("reset cancelled") }
        do {
            let device = try IOUSBHostDevice(__ioService: target, options: .deviceSeize, queue: resetQueue) { _, _, _ in }
            defer { device.destroy() }
            try device.reset()
        } catch {
            return .failed("\(error)")
        }
        return .done
    }

    private func resetWatchdogFired() {
        resetLock.lock()
        let stuck = resetInFlight
        let mainTouched = mainPathTouched
        resetLock.unlock()
        guard stuck else {
            return
        }
        guard !mainTouched else {
            probeLog("WATCHDOG software reset blocked over \(ResetRules.watchdogSeconds)s; the waiting path holds a device, left to the normal finish")
            return
        }
        probeLog("WATCHDOG software reset blocked over \(ResetRules.watchdogSeconds)s; nothing seized by the waiting path; exiting")
        _exit(ProbeExit.resetFailed)
    }

    /// Control queue. `#reset` may follow `#ready`; ordering is not
    /// guaranteed and not needed.
    private func resetCompleted(_ outcome: ResetOutcome) {
        guard !finishing else {
            return
        }
        switch outcome {
        case .done:
            probeLog("RESET done: one software reset of the old service, reset handle destroyed")
            if sink.send("#reset\n") == .broken {
                finish(reason: "stream consumer gone (reset marker write failed)", early: nil)
            }
        case .refused(let cause):
            finish(reason: "reset target refused at re-check: \(cause); nothing touched", early: ("RESET_REFUSED", ProbeExit.resetRefused))
        case .failed(let cause):
            resetLock.lock()
            let republishedTaken = mainPathTouched
            resetLock.unlock()
            if republishedTaken {
                // The old service may terminate while reset() returns; the
                // republished target (same port, new registryID) is already
                // held, which proves the reset happened. Keep the session.
                probeLog("RESET returned error=\(cause) after the republished target was taken; session kept, reset handle destroyed")
                return
            }
            finish(reason: "software reset failed error=\(cause); reset handle destroyed", early: ("RESET_FAILED", ProbeExit.resetFailed))
        }
    }

    private func readResetIdentity(_ service: io_service_t) -> ResetIdentity {
        ResetIdentity(
            conformsToHostDevice: IOObjectConformsTo(service, ResetRules.hostDeviceClass) != 0,
            productName: stringProperty(service, ResetRules.productNameKey),
            vendorName: stringProperty(service, ResetRules.vendorNameKey),
            vendorID: integerProperty(service, "idVendor"),
            productID: integerProperty(service, "idProduct"),
            deviceRelease: integerProperty(service, "bcdDevice"),
            locationID: integerProperty(service, "locationID"),
            registryID: registryEntryID(service)
        )
    }

    /// Reset-present waiting path: nil only for the republished target.
    private func republishRefusal(_ service: io_service_t) -> String? {
        guard let original = resetOriginal else {
            return "no reset target recorded"
        }
        return ResetRules.republishRefusal(readResetIdentity(service), original: original)
    }

    /// Wait-mode critical path. The first published service is filtered and
    /// seized before any log, timer cancel or observer teardown; the drivers
    /// race this callback. A late or repeated notification never seizes twice.
    /// In service reset-present mode only the republished target (strict
    /// identity, same locationID, new registryID) is seized; any other
    /// publication is released and logged afterwards, and waiting goes on.
    /// In service wait-forever mode the single publication is seized only
    /// when `ResetRules.permanentRefusal` accepts it; otherwise every
    /// published service is released untouched and waiting goes on.
    fileprivate func handlePublished(iterator: io_iterator_t) {
        let notifiedAt = DispatchTime.now().uptimeNanoseconds
        guard publishIterator != 0 else {
            return
        }
        let first = IOIteratorNext(iterator)
        guard first != 0 else {
            return
        }
        guard !handlingDevice, !finishing else {
            IOObjectRelease(first)
            for extra in drain(iterator) {
                IOObjectRelease(extra)
            }
            return
        }
        var service = first
        var passedOver: [(io_service_t, String)] = []
        if options.recoverPresent && resetAttempted {
            let batch = [first] + drain(iterator)
            guard batch.count == 1, republishRefusal(first) == nil,
                  ResetRules.permanentRefusal(published: [readResetIdentity(first)], present: presentIdentities()) == nil else {
                for ignored in batch { IOObjectRelease(ignored) }
                probeLog("recovery ignored a mismatched or ambiguous republication")
                return
            }
            checkRecoveryAccess()
        } else if options.resetPresent {
            service = 0
            var current = first
            while current != 0 {
                if let refusal = republishRefusal(current) {
                    passedOver.append((current, refusal))
                    current = IOIteratorNext(iterator)
                    continue
                }
                service = current
                current = 0
            }
            guard service != 0 else {
                for (ignored, refusal) in passedOver {
                    probeLog("publish registryID=\(registryID(ignored)) ignored, not the republished reset target: \(refusal); still waiting")
                    IOObjectRelease(ignored)
                }
                return
            }
        } else if options.service && options.waitForever {
            guard acceptConnection([first] + drain(iterator), initial: false) else { return }
        }
        handlingDevice = true
        seize(service)
        let seizedAt = DispatchTime.now().uptimeNanoseconds
        let extras = drain(iterator)
        waitTimer?.cancel()
        stopNotifications()
        let elapsed = (seizedAt >= notifiedAt ? seizedAt - notifiedAt : 0) / 1_000
        probeLog("publish notification registryID=\(registryID(service)) seized \(elapsed)us after the first-publish callback")
        for (ignored, refusal) in passedOver {
            probeLog("publish registryID=\(registryID(ignored)) ignored, not the republished reset target: \(refusal)")
            IOObjectRelease(ignored)
        }
        for extra in extras {
            probeLog("extra publish registryID=\(registryID(extra)) ignored")
            IOObjectRelease(extra)
        }
        continueAfterSeize()
    }

    private func installSignalHandlers() {
        for signalNumber in [SIGINT, SIGTERM, SIGHUP] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: controlQueue)
            source.setEventHandler { [weak self] in
                guard let self else {
                    return
                }
                interrupted = true
                finish(reason: "signal \(signalNumber)", early: nil)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    private func startHeartbeat() {
        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        timer.schedule(deadline: .now(), repeating: .seconds(KernelCodes.heartbeatSeconds))
        timer.setEventHandler { [weak self] in
            self?.sendHeartbeat()
        }
        timer.resume()
        heartbeat = timer
    }

    private func sendHeartbeat() {
        guard !finishing else {
            return
        }
        if sink.send("#hb\n") == .broken {
            finish(reason: "stream consumer gone (heartbeat write failed)", early: nil)
        }
    }

    private func takeDevice(_ service: io_service_t) {
        seize(service)
        stopNotifications()
        continueAfterSeize()
    }

    /// Rearm entry for the single pad already driven by macOS. Nothing is
    /// seized unless both interfaces carry their Apple HID driver; then a
    /// distinct hands-off phase precedes the transition.
    private func beginRearm(_ service: io_service_t) {
        deviceService = service
        let conforms = IOObjectConformsTo(service, "IOUSBHostDevice") != 0
        let vendor = integerProperty(service, "idVendor")
        let product = integerProperty(service, "idProduct")
        logCandidate(service, conforms: conforms, vendor: vendor, product: product)
        guard conforms, vendor == ProbeLayout.vendorID, product == ProbeLayout.productID else {
            finish(reason: "candidate refused by strict VID/PID/class filter, nothing seized", early: ("INCONCLUSIVE_FILTER", ProbeExit.inconclusive))
        }
        verifyRearmPreconditions(stage: "initial")
        rearmAdvance(.preconditionsVerified)
        rearmAdvance(.liftStarted)
        probeLog("LIFT hands off: keep every finger off the pad for \(RearmRules.liftSeconds)s and through the whole transition; touch only after TOUCH")
        switch sink.send("#lift\n") {
        case .sent:
            break
        case .broken:
            finish(reason: "stream consumer gone before the lift phase, nothing seized", early: nil)
        case .dropped:
            finish(reason: "lift marker lost (stream pipe full), nothing seized", early: ("REARM_MARKER_LOST", ProbeExit.inconclusive))
        }
        let timer = DispatchWorkItem { [weak self] in
            self?.runRearmTransition()
        }
        liftTimer = timer
        controlQueue.asyncAfter(deadline: .now() + .seconds(RearmRules.liftSeconds), execute: timer)
    }

    private func runRearmTransition() {
        guard !finishing else {
            return
        }
        if sink.send("#hb\n") == .broken {
            finish(reason: "stream consumer gone during the lift phase, nothing seized", early: nil)
        }
        verifyRearmPreconditions(stage: "before seize")
        seize(deviceService)
        rearmAdvance(.seized)
        probeLog("seize complete IOUSBHostDevice options=.deviceSeize (drivers were attached before the seize)")
        rearmConfigure(0)
        rearmAdvance(.deconfigured)
        pollDeconfigured(DeconfigureWatch(), started: DispatchTime.now().uptimeNanoseconds)
    }

    /// Second half of the transition, reached only from a stable
    /// deconfigured state and never once `finish` has started.
    private func completeRearmTransition() {
        guard !finishing, !rearmSequence.stopped else {
            return
        }
        rearmAdvance(.deconfiguredStable)
        sendHeartbeat()
        rearmConfigure(1)
        rearmAdvance(.reconfigured)
        guard openInterfacesAndPipes() else {
            finish(reason: "interface or pipe verification failed after reconfigure", early: nil)
        }
        verifyNoParasiticHID(stage: "after reconfigure")
        rearmAdvance(.interfacesWithoutHID)
        sendHeartbeat()
        let controlled = runControlSequence { [self] in
            verifyNoParasiticHID(stage: "before activation")
            rearmAdvance(.activationRequested)
            probeLog("ACTIVATION requested with hands off; SET_REPORT ACKs that follow are not evidence of contacts")
        }
        guard controlled else {
            finish(reason: "control sequence failed", early: nil)
        }
        configurationAdequate = true
        armReads()
    }

    private func rearmAdvance(_ step: RearmStep) {
        guard rearmSequence.advance(to: step) else {
            finish(reason: "rearm step \(step.name) out of order", early: ("REARM_OUT_OF_ORDER", ProbeExit.inconclusive))
        }
        probeLog("REARM step=\(step.name)")
    }

    private func rearmConfigure(_ value: Int) {
        guard let device, !isDisconnected else {
            finish(reason: "device gone before configure \(value)", early: nil)
        }
        do {
            probeLog("configure submit value=\(value) matchInterfaces=false")
            try device.__configure(withValue: value, matchInterfaces: false)
            probeLog("configure complete value=\(value)")
        } catch {
            finish(reason: "configure \(value) failed error=\(error)", early: nil)
        }
    }

    /// Interface and HID child states for a rearm check. Any uncertain
    /// walk stops the attempt; `finish` restores the device when seized.
    private func surveyRearmInterfaces(stage: String) -> [RearmInterfaceState] {
        let records: [InterfaceRecord]
        switch enumerateInterfaces() {
        case .complete(let listed):
            records = listed
        case .uncertain(let cause):
            finishUncertain(stage: stage, cause: cause)
        }
        let states = records.map { record in
            let apple = childConforms(record.service, KernelCodes.appleHIDDriverClass)
            let generic = childConforms(record.service, KernelCodes.genericHIDDriverClass)
            return RearmInterfaceState(
                number: record.number,
                bootHID: RearmRules.isBootHID(
                    interfaceClass: record.interfaceClass,
                    interfaceSubclass: record.interfaceSubclass,
                    interfaceProtocol: record.interfaceProtocol
                ),
                appleDriver: apple ?? false,
                anyHIDDriver: (apple ?? true) || (generic ?? true),
                childrenListed: apple != nil && generic != nil
            )
        }
        for record in records {
            IOObjectRelease(record.service)
        }
        if let cause = RearmRules.childUncertainty(states) {
            finishUncertain(stage: stage, cause: cause)
        }
        return states
    }

    private func finishUncertain(stage: String, cause: String) -> Never {
        let outcome = seized ? "restoring the device" : "nothing seized"
        finish(reason: "rearm stopped \(stage): enumeration uncertain (\(cause)); \(outcome)", early: ("REARM_UNCERTAIN", ProbeExit.inconclusive))
    }

    private func describe(_ states: [RearmInterfaceState]) -> String {
        let parts = states.sorted { left, right in left.number < right.number }.map { state in
            "if\(state.number) boot=\(state.bootHID) apple=\(state.appleDriver) hid=\(state.anyHIDDriver)"
        }
        return parts.isEmpty ? "none" : parts.joined(separator: " ")
    }

    private func verifyRearmPreconditions(stage: String) {
        let states = surveyRearmInterfaces(stage: stage)
        probeLog("rearm precondition \(stage): \(describe(states))")
        if let refusal = RearmRules.preconditionRefusal(states) {
            finish(reason: "rearm refused \(stage): \(refusal); nothing seized", early: ("REARM_REFUSED_DRIVERS", ProbeExit.rearmRefused))
        }
    }

    private func verifyNoParasiticHID(stage: String) {
        let states = surveyRearmInterfaces(stage: stage)
        probeLog("rearm driver check \(stage): \(describe(states))")
        if let refusal = RearmRules.parasiticRefusal(states) {
            finish(reason: "rearm stopped \(stage): \(refusal)", early: ("REARM_PARASITIC_HID", ProbeExit.inconclusive))
        }
    }

    /// One deconfigured-state sample, then a return to the control queue:
    /// signals, disconnection and consumer loss are handled between
    /// samples, and no later step runs once `finish` has started. An
    /// uncertain walk is never read as an empty set.
    private func pollDeconfigured(_ previous: DeconfigureWatch, started: UInt64) {
        guard !finishing, !rearmSequence.stopped else {
            return
        }
        guard !isDisconnected else {
            finish(reason: "device disconnected while deconfigured", early: nil)
        }
        var watch = previous
        let present: Int?
        switch enumerateInterfaces() {
        case .complete(let records):
            present = records.count
            for record in records {
                IOObjectRelease(record.service)
            }
        case .uncertain(let cause):
            probeLog("deconfigured sample uncertain: \(cause)")
            present = nil
        }
        let current = DispatchTime.now().uptimeNanoseconds
        let elapsed = Int((current >= started ? current - started : 0) / 1_000_000)
        switch watch.observe(interfacesPresent: present, elapsedMilliseconds: elapsed) {
        case .stable:
            let clearedAt = watch.clearedAt ?? elapsed
            probeLog("deconfigured state stable: no interface and no HID driver from +\(clearedAt)ms to +\(elapsed)ms after configure 0 (\(watch.emptySamples) samples)")
            completeRearmTransition()
        case .failed(let cause):
            finish(reason: "deconfigured state not stable: \(cause)", early: ("REARM_NOT_DECONFIGURED", ProbeExit.inconclusive))
        case .waiting:
            let pending = watch
            controlQueue.asyncAfter(deadline: .now() + .milliseconds(RearmRules.pollMilliseconds)) { [weak self] in
                self?.pollDeconfigured(pending, started: started)
            }
        }
    }

    /// Nil when the children cannot be listed or the walk was invalidated,
    /// so each caller picks the conservative reading: no Apple driver, but
    /// a possible HID driver.
    private func childConforms(_ entry: io_registry_entry_t, _ className: String) -> Bool? {
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(entry, KernelCodes.servicePlane, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }
        var found = false
        while true {
            let child = IOIteratorNext(iterator)
            if child == 0 {
                break
            }
            if IOObjectConformsTo(child, className) != 0 {
                found = true
            }
            IOObjectRelease(child)
        }
        guard IOIteratorIsValid(iterator) != 0 else {
            return nil
        }
        return found
    }

    /// Strict class and VID/PID check, then `.deviceSeize`. Nothing else
    /// runs before the seize; the candidate is logged afterwards, or before
    /// finishing when it is refused or the seize fails.
    private func seize(_ service: io_service_t) {
        deviceService = service
        let conforms = IOObjectConformsTo(service, "IOUSBHostDevice") != 0
        let vendor = integerProperty(service, "idVendor")
        let product = integerProperty(service, "idProduct")
        guard conforms, vendor == ProbeLayout.vendorID, product == ProbeLayout.productID else {
            logCandidate(service, conforms: conforms, vendor: vendor, product: product)
            finish(reason: "candidate refused by strict VID/PID/class filter, nothing seized", early: ("INCONCLUSIVE_FILTER", ProbeExit.inconclusive))
        }
        if resetAttempted {
            resetLock.lock()
            mainPathTouched = true
            resetLock.unlock()
        }
        do {
            device = try IOUSBHostDevice(__ioService: service, options: .deviceSeize, queue: rawQueue) { [weak self] _, messageType, _ in
                self?.handleInterest(messageType)
            }
            seized = true
        } catch {
            logCandidate(service, conforms: conforms, vendor: vendor, product: product)
            finish(reason: "seize failed \(error)", early: nil)
        }
    }

    private func logCandidate(_ service: io_service_t, conforms: Bool, vendor: Int?, product: Int?) {
        let location = integerProperty(service, "locationID").map { value in HexCodec.number(value, digits: 8) } ?? "unknown"
        probeLog("candidate registryID=\(registryID(service)) class=IOUSBHostDevice:\(conforms) vid=\(vendor.map { value in HexCodec.number(value, digits: 4) } ?? "none") pid=\(product.map { value in HexCodec.number(value, digits: 4) } ?? "none") location=\(location)")
    }

    private func continueAfterSeize() {
        logCandidate(deviceService, conforms: true, vendor: ProbeLayout.vendorID, product: ProbeLayout.productID)
        probeLog("seize complete IOUSBHostDevice options=.deviceSeize")
        guard prepareConfiguration() else {
            finish(reason: "configuration without drivers failed", early: nil)
        }
        guard openInterfacesAndPipes() else {
            finish(reason: "interface or pipe verification failed", early: nil)
        }
        guard runControlSequence() else {
            finish(reason: "control sequence failed", early: nil)
        }
        configurationAdequate = true
        armReads()
    }

    private func prepareConfiguration() -> Bool {
        guard let device else {
            return false
        }
        for value in [0, 1] {
            guard !isDisconnected else {
                return false
            }
            do {
                probeLog("configure submit value=\(value) matchInterfaces=false")
                try device.__configure(withValue: value, matchInterfaces: false)
                probeLog("configure complete value=\(value)")
            } catch {
                probeLog("configure failed value=\(value) error=\(error)")
                return false
            }
        }
        return true
    }

    private func listInterfaces() -> [InterfaceRecord] {
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(deviceService, KernelCodes.servicePlane, &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }
        var records: [InterfaceRecord] = []
        while true {
            let child = IOIteratorNext(iterator)
            if child == 0 {
                break
            }
            if IOObjectConformsTo(child, "IOUSBHostInterface") != 0,
               let number = integerProperty(child, "bInterfaceNumber") {
                records.append(InterfaceRecord(
                    service: child,
                    number: number,
                    interfaceClass: integerProperty(child, "bInterfaceClass") ?? -1,
                    interfaceSubclass: integerProperty(child, "bInterfaceSubClass") ?? -1,
                    interfaceProtocol: integerProperty(child, "bInterfaceProtocol") ?? -1
                ))
            } else {
                IOObjectRelease(child)
            }
        }
        return records
    }

    /// Rearm walk of the interfaces under the device. Unlike
    /// `listInterfaces`, a failed or invalidated iterator or an interface
    /// without its number yields `.uncertain`, never a partial or empty set.
    private func enumerateInterfaces() -> InterfaceListing {
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(deviceService, KernelCodes.servicePlane, &iterator) == KERN_SUCCESS else {
            return .uncertain(RearmRules.walkUncertainty(iteratorOpened: false, iteratorStillValid: false, unnumberedInterfaces: 0) ?? "child iterator unavailable")
        }
        defer { IOObjectRelease(iterator) }
        var records: [InterfaceRecord] = []
        var unnumbered = 0
        while true {
            let child = IOIteratorNext(iterator)
            if child == 0 {
                break
            }
            guard IOObjectConformsTo(child, "IOUSBHostInterface") != 0 else {
                IOObjectRelease(child)
                continue
            }
            guard let number = integerProperty(child, "bInterfaceNumber") else {
                unnumbered += 1
                IOObjectRelease(child)
                continue
            }
            records.append(InterfaceRecord(
                service: child,
                number: number,
                interfaceClass: integerProperty(child, "bInterfaceClass") ?? -1,
                interfaceSubclass: integerProperty(child, "bInterfaceSubClass") ?? -1,
                interfaceProtocol: integerProperty(child, "bInterfaceProtocol") ?? -1
            ))
        }
        let stillValid = IOIteratorIsValid(iterator) != 0
        if let cause = RearmRules.walkUncertainty(iteratorOpened: true, iteratorStillValid: stillValid, unnumberedInterfaces: unnumbered) {
            for record in records {
                IOObjectRelease(record.service)
            }
            return .uncertain(cause)
        }
        return .complete(records)
    }

    private func openInterfacesAndPipes() -> Bool {
        let deadline = DispatchTime.now() + .seconds(KernelCodes.interfacePollSeconds)
        var records = listInterfaces()
        while records.map({ record in record.number }).sorted() != [0, 1], DispatchTime.now() < deadline, !isDisconnected {
            for record in records {
                IOObjectRelease(record.service)
            }
            usleep(100_000)
            records = listInterfaces()
        }
        interfaceServices = records.map { record in record.service }
        for record in records {
            probeLog("interface child registryID=\(registryID(record.service)) number=\(record.number) class/sub/proto=\(record.interfaceClass)/\(record.interfaceSubclass)/\(record.interfaceProtocol)")
        }
        guard records.map({ record in record.number }).sorted() == [ProbeLayout.mouseInterfaceNumber, ProbeLayout.touchInterfaceNumber] else {
            probeLog("interface set mismatch, expected exactly interfaces 0 and 1 under this device")
            return false
        }
        for record in records {
            guard record.interfaceClass == ProbeLayout.expectedInterfaceClass,
                  record.interfaceSubclass == ProbeLayout.expectedInterfaceSubclass,
                  record.interfaceProtocol == ProbeLayout.expectedInterfaceProtocol else {
                probeLog("interface \(record.number) is not HID boot 3/1/2")
                return false
            }
            do {
                let interface = try IOUSBHostInterface(__ioService: record.service, options: [], queue: rawQueue, interestHandler: nil)
                interfacesByNumber[record.number] = interface
                probeLog("interface open number=\(record.number)")
            } catch {
                probeLog("interface open failed number=\(record.number) error=\(error)")
                return false
            }
        }
        let plan: [(Int, UInt8, Int, Bool, String)] = [
            (ProbeLayout.mouseInterfaceNumber, ProbeLayout.mouseEndpointAddress, ProbeLayout.mouseMaxPacketSize, false, "mouse"),
            (ProbeLayout.touchInterfaceNumber, ProbeLayout.touchEndpointAddress, ProbeLayout.touchMaxPacketSize, true, "touch"),
        ]
        var opened: [ReadLane] = []
        for (number, address, packetSize, expectsTouch, label) in plan {
            guard let interface = interfacesByNumber[number] else {
                return false
            }
            do {
                let pipe = try interface.copyPipe(withAddress: Int(address))
                let endpoint = pipe.descriptors.pointee.descriptor
                let transferType = endpoint.bmAttributes & 0x03
                let maximumPacket = Int(UInt16(littleEndian: endpoint.wMaxPacketSize) & 0x07ff)
                probeLog("pipe \(label) address=\(HexCodec.number(endpoint.bEndpointAddress, digits: 2)) transferType=\(transferType) maxPacket=\(maximumPacket)")
                guard endpoint.bEndpointAddress == address, transferType == 0x03, maximumPacket == packetSize else {
                    probeLog("pipe \(label) does not match expected interrupt IN \(HexCodec.number(address, digits: 2)) MPS \(packetSize)")
                    return false
                }
                opened.append(ReadLane(label: label, endpointAddress: address, pipe: pipe, bufferLength: packetSize, expectsTouch: expectsTouch))
            } catch {
                probeLog("copyPipe failed \(label) address=\(HexCodec.number(address, digits: 2)) error=\(error)")
                return false
            }
        }
        lanes = opened
        return true
    }

    private func control(_ interfaceNumber: Int, label: String, requestType: UInt8, request: UInt8, value: UInt16, outgoing: [UInt8] = [], incomingLength: Int = 0) -> [UInt8]? {
        guard let target = interfacesByNumber[interfaceNumber], !isDisconnected else {
            probeLog("control skipped \(label): interface unavailable or device gone")
            return nil
        }
        let length = outgoing.isEmpty ? incomingLength : outgoing.count
        var setup = IOUSBDeviceRequest()
        setup.bmRequestType = requestType
        setup.bRequest = request
        setup.wValue = value
        setup.wIndex = UInt16(interfaceNumber)
        setup.wLength = UInt16(length)
        let data: NSMutableData? = length == 0 ? nil : (outgoing.isEmpty ? NSMutableData(length: length) : NSMutableData(bytes: outgoing, length: outgoing.count))
        probeLog("control submit \(label) bm=\(HexCodec.number(requestType, digits: 2)) req=\(HexCodec.number(request, digits: 2)) wValue=\(HexCodec.number(value, digits: 4)) wIndex=\(interfaceNumber) wLength=\(length) out=[\(HexCodec.format(outgoing))]")
        do {
            var transferred = 0
            try target.__send(setup, data: data, bytesTransferred: &transferred, completionTimeout: KernelCodes.controlTimeoutSeconds)
            let received: [UInt8]
            if let data, outgoing.isEmpty {
                received = [UInt8]((data as Data).prefix(transferred))
            } else {
                received = []
            }
            if verbose || received.count <= 2 {
                probeLog("control complete \(label) transferred=\(transferred) in=[\(HexCodec.format(received))]")
            } else {
                probeLog("control complete \(label) transferred=\(transferred)")
            }
            guard transferred == length else {
                probeLog("control short \(label) transferred=\(transferred) expected=\(length)")
                return nil
            }
            return received
        } catch {
            probeLog("control failed \(label) error=\(error)")
            return nil
        }
    }

    private func runControlSequence(beforeActivation: () -> Void = {}) -> Bool {
        let pairs: [(Int, Int, String)] = [
            (ProbeLayout.mouseInterfaceNumber, ProbeLayout.mouseReportDescriptorLength, "if0"),
            (ProbeLayout.touchInterfaceNumber, ProbeLayout.touchReportDescriptorLength, "if1"),
        ]
        var adequate = true
        for (interfaceNumber, descriptorLength, name) in pairs {
            if control(interfaceNumber, label: "SET_IDLE(0) \(name)", requestType: 0x21, request: 0x0a, value: 0x0000) == nil {
                adequate = false
            }
            if control(interfaceNumber, label: "GET_DESCRIPTOR report \(name)", requestType: 0x81, request: 0x06, value: 0x2200, incomingLength: descriptorLength) == nil {
                adequate = false
            }
        }
        let touch = ProbeLayout.touchInterfaceNumber
        let featureNine = control(touch, label: "GET_REPORT feature 0x09 if1", requestType: 0xa1, request: 0x01, value: 0x0309, incomingLength: 2)
        guard adequate, featureNine == [0x09, 0x05] else {
            probeLog("control sequence refused before SET_REPORT adequate=\(adequate) feature09=[\(HexCodec.format(featureNine ?? []))] expected [09 05]")
            return false
        }
        beforeActivation()
        let featureWrites: [(UInt16, [UInt8])] = [(0x0307, [0x07, 0x00]), (0x0303, [0x03, 0x03]), (0x0305, [0x05, 0x03])]
        for (value, payload) in featureWrites {
            if control(touch, label: "SET_REPORT feature \(HexCodec.number(value, digits: 4)) if1", requestType: 0x21, request: 0x09, value: value, outgoing: payload) == nil {
                adequate = false
            }
        }
        probeLog("control sequence adequate=\(adequate) (an ACK alone is not evidence; only input reports count)")
        return adequate
    }

    private func armReads() {
        let currentLanes = lanes
        let armedCount = rawQueue.sync {
            for lane in currentLanes {
                submit(lane, resubmission: false)
            }
            return currentLanes.filter { lane in lane.outstanding }.count
        }
        guard armedCount == 2, configurationAdequate, !isDisconnected else {
            finish(reason: "reads not armed (\(armedCount)/2)", early: nil)
        }
        ready = true
        let windowText = options.continuous ? "until Ctrl-C, SIGTERM, unplug or consumer exit" : "for \(options.captureSeconds)s"
        probeLog("READY two asynchronous interrupt IN reads armed on 0x82 and 0x84; touch the pad \(windowText)")
        if options.stream {
            switch sink.send("#ready\n") {
            case .broken:
                finish(reason: "stream consumer gone before ready", early: nil)
            case .dropped where options.mode == .rearm:
                finish(reason: "ready marker lost (stream pipe full) before the touch signal", early: ("REARM_MARKER_LOST", ProbeExit.inconclusive))
            default:
                break
            }
        }
        if options.mode == .rearm {
            signalTouch()
        }
        if !options.continuous {
            controlQueue.asyncAfter(deadline: .now() + .seconds(options.captureSeconds)) { [weak self] in
                self?.finish(reason: "capture window elapsed", early: nil)
            }
            if options.stream {
                controlQueue.asyncAfter(deadline: .now() + .milliseconds(StreamContactGate.silenceMilliseconds)) { [weak self] in
                    self?.finishWithoutContact(cause: "no touch contact within \(StreamContactGate.silenceMilliseconds)ms of READY")
                }
            }
        }
    }

    /// Rearm only: the touch signal follows the requested activation and
    /// both armed reads. It is still not a contact; `CONTACT` is. Reports
    /// are forwarded only once `#touch` has been written; earlier ones are
    /// discarded on the raw queue and never replayed.
    private func signalTouch() {
        rearmAdvance(.readsArmed)
        rearmAdvance(.touchSignalled)
        probeLog("TOUCH now: activation requested and both reads armed; no contact counted until the first valid Tip report")
        switch sink.send("#touch\n") {
        case .sent:
            rawQueue.sync {
                reportGate.inviteTouch()
            }
        case .broken:
            finish(reason: "stream consumer gone before the touch signal", early: nil)
        case .dropped:
            finish(reason: "touch marker lost (stream pipe full); no report forwarded", early: ("REARM_MARKER_LOST", ProbeExit.inconclusive))
        }
    }

    /// Control queue only. Stops a stream that never produced a Tip
    /// contact; after the first contact it does nothing, so a long pause
    /// in normal use is never cut short.
    private func finishWithoutContact(cause: String) {
        guard !finishing else {
            return
        }
        let stops = rawQueue.sync { contactGate.stopsAtDeadline }
        guard stops else {
            return
        }
        finish(reason: cause, early: nil)
    }

    /// Service mode, control queue. The pad fell back to mouse mode after
    /// a contact: its reports are not forwarded, so the pointer would stay
    /// dead. Stops with the normal restoration unless a valid id 4 report
    /// arrived since `trigger`.
    private func finishOnMouseFallback(trigger: Int) {
        guard !finishing else {
            return
        }
        let stops = rawQueue.sync { mouseFallback.stopsAtDeadline(trigger: trigger) }
        guard stops else {
            return
        }
        finish(reason: "mouse reports after contact without any id 4 report for \(MouseFallbackGate.graceMilliseconds)ms (pad fell back to mouse mode)", early: ("MOUSE_ONLY", ProbeExit.mouseOnly))
    }

    private func submit(_ lane: ReadLane, resubmission: Bool) {
        lane.submissions += 1
        let sequence = lane.submissions
        if verbose {
            probeLog("io \(resubmission ? "resubmit" : "submit") \(lane.label) ep=\(HexCodec.number(lane.endpointAddress, digits: 2)) seq=\(sequence) length=\(lane.buffer.length)")
        }
        do {
            try lane.pipe.enqueueIORequest(with: lane.buffer, completionTimeout: 0) { [weak self] status, transferred in
                self?.complete(lane, sequence: sequence, status: status, transferred: transferred)
            }
            lane.outstanding = true
        } catch {
            let alreadyStopping = lane.stopRequested
            lane.failures += 1
            lane.outstanding = false
            lane.stopRequested = true
            probeLog("io submit failed \(lane.label) seq=\(sequence) error=\(error)")
            if resubmission && !alreadyStopping {
                streamReadLost(lane, cause: "resubmit failed")
            }
        }
    }

    /// Stream mode only, called on rawQueue. A lane that stops reading
    /// outside `finish` would leave the pad seized while heartbeats keep
    /// the consumer waiting; schedule the normal `finish` once so the
    /// existing abort, deconfigure 0 then 1 and rematch check run.
    private func streamReadLost(_ lane: ReadLane, cause: String) {
        guard options.stream, !readLossReported else {
            return
        }
        readLossReported = true
        probeLog("stream read lost on \(lane.label) (\(cause)); finishing to restore the device")
        let label = lane.label
        controlQueue.async { [weak self] in
            guard let self, !self.finishing else {
                return
            }
            finish(reason: "stream read lost on \(label) (\(cause))", early: nil)
        }
    }

    private func complete(_ lane: ReadLane, sequence: Int, status: IOReturn, transferred: Int) {
        lane.outstanding = false
        lane.completions += 1
        evidence.totalCompletions += 1
        if status == KernelCodes.aborted {
            if verbose {
                probeLog("io complete \(lane.label) seq=\(sequence) status=aborted")
            }
            if !lane.stopRequested && !isDisconnected {
                streamReadLost(lane, cause: "unexpected abort")
            }
            return
        }
        guard status == KernelCodes.success else {
            let alreadyStopping = lane.stopRequested
            lane.failures += 1
            lane.stopRequested = true
            probeLog("io complete \(lane.label) seq=\(sequence) status=\(returnText(status)) FAILED, not resubmitted")
            if !alreadyStopping && !isDisconnected {
                streamReadLost(lane, cause: "completion status \(returnText(status))")
            }
            return
        }
        let bytes = [UInt8]((lane.buffer as Data).prefix(max(0, min(transferred, lane.buffer.length))))
        if bytes.isEmpty {
            lane.emptyCompletions += 1
            if verbose {
                probeLog("io complete \(lane.label) seq=\(sequence) status=success EMPTY")
            }
        } else {
            record(lane, sequence: sequence, bytes: bytes)
        }
        if lane.stopRequested || isDisconnected || evidence.totalCompletions >= options.maximumCompletions {
            probeLog("io not resubmitted \(lane.label) seq=\(sequence) stop=\(lane.stopRequested) disconnected=\(isDisconnected) completions=\(evidence.totalCompletions)")
            return
        }
        submit(lane, resubmission: true)
    }

    private func record(_ lane: ReadLane, sequence: Int, bytes: [UInt8]) {
        guard reportGate.admit() else {
            if reportGate.discarded == 1 {
                probeLog("report before TOUCH on \(lane.label) discarded: not forwarded, not counted, never replayed")
            }
            return
        }
        let prefix = "io complete \(lane.label) seq=\(sequence) status=success length=\(bytes.count) hex=[\(HexCodec.format(bytes))]"
        do {
            if lane.expectsTouch {
                let report = try ReportDecoder.decodeTouch(bytes)
                let active = report.activeContacts
                evidence.validTouchReports += 1
                if !active.isEmpty {
                    evidence.touchReportsWithContacts += 1
                    for contact in active {
                        evidence.distinctActiveIDs.insert(contact.contactID)
                    }
                }
                if active.count > evidence.maximumActiveContacts {
                    evidence.maximumActiveContacts = active.count
                    evidence.richestReport = report
                }
                if options.service {
                    mouseFallback.observeTouch()
                }
                if options.stream {
                    forward(bytes)
                    if contactGate.observeTouch(activeContacts: active.count) {
                        probeLog("CONTACT first valid Tip contact received; gestures can start")
                    }
                } else {
                    probeLog("\(prefix) VALID \(ReportDecoder.describe(.touch(report)))")
                }
            } else {
                let report = try ReportDecoder.decodeMouse(bytes)
                evidence.validMouseReports += 1
                if verbose {
                    probeLog("\(prefix) VALID \(ReportDecoder.describe(.mouse(report)))")
                }
                if options.stream, contactGate.observeMouse() {
                    probeLog("mouse reports without any touch contact; MOUSE_ONLY unless a contact arrives within \(StreamContactGate.mouseOnlyGraceMilliseconds)ms")
                    controlQueue.asyncAfter(deadline: .now() + .milliseconds(StreamContactGate.mouseOnlyGraceMilliseconds)) { [weak self] in
                        self?.finishWithoutContact(cause: "mouse reports without any touch contact")
                    }
                }
                if options.service, let trigger = mouseFallback.observeMouse(contactSeen: contactGate.contactSeen) {
                    probeLog("\(MouseFallbackGate.mouseReportsBeforeGrace) consecutive mouse reports after contact without any id 4 report; MOUSE_ONLY unless an id 4 report arrives within \(MouseFallbackGate.graceMilliseconds)ms")
                    controlQueue.asyncAfter(deadline: .now() + .milliseconds(MouseFallbackGate.graceMilliseconds)) { [weak self] in
                        self?.finishOnMouseFallback(trigger: trigger)
                    }
                }
            }
        } catch {
            evidence.malformedReports += 1
            if verbose {
                probeLog("\(prefix) MALFORMED \(error)")
            }
        }
    }

    private func forward(_ bytes: [UInt8]) {
        guard sink.send(HexCodec.compact(bytes) + "\n") == .broken, !consumerGone else {
            return
        }
        consumerGone = true
        controlQueue.async { [weak self] in
            self?.finish(reason: "stream consumer gone (report write failed)", early: nil)
        }
    }

    private func handleInterest(_ messageType: UInt32) {
        probeLog("device interest message=\(HexCodec.number(messageType, digits: 8))")
        guard messageType == KernelCodes.serviceTerminatedMessage else {
            return
        }
        disconnectLock.lock()
        disconnectedFlag = true
        disconnectLock.unlock()
        probeLog("DISCONNECTED device terminated")
        controlQueue.async { [weak self] in
            self?.finish(reason: "device disconnected", early: nil)
        }
    }

    private func finish(reason: String, early: (String, Int32)?) -> Never {
        if finishing {
            probeLog("finish already in progress, ignoring \(reason)")
            while true {
                sleep(60)
            }
        }
        finishing = true
        watchdogQueue.asyncAfter(deadline: .now() + .seconds(KernelCodes.finishBudgetSeconds)) {
            probeLog("WATCHDOG finish exceeded \(KernelCodes.finishBudgetSeconds)s; restoration unverified; unplug and replug the device")
            _exit(ProbeExit.restoreUnverified)
        }
        probeLog("FINISH reason=\(reason)")
        waitTimer?.cancel()
        liftTimer?.cancel()
        rearmSequence.stop()
        heartbeat?.cancel()
        heartbeat = nil
        stopNotifications()
        resetLock.lock()
        resetCancelled = true
        resetLock.unlock()
        if resetGroup.wait(timeout: .now() + .seconds(ResetRules.watchdogSeconds)) == .timedOut {
            probeLog("software reset still running after \(ResetRules.watchdogSeconds)s; finishing anyway")
        }
        if resetTarget != 0 {
            IOObjectRelease(resetTarget)
            resetTarget = 0
        }
        let currentLanes = lanes
        rawQueue.sync {
            for lane in currentLanes {
                lane.stopRequested = true
            }
        }
        for lane in currentLanes {
            do {
                probeLog("abort submit \(lane.label)")
                try lane.pipe.__abort(with: .synchronous)
                probeLog("abort complete \(lane.label)")
            } catch {
                probeLog("abort failed \(lane.label) error=\(error)")
            }
        }
        let laneSummary = rawQueue.sync {
            currentLanes.map { lane in
                "\(lane.label) submissions=\(lane.submissions) completions=\(lane.completions) failures=\(lane.failures) empty=\(lane.emptyCompletions) outstanding=\(lane.outstanding)"
            }
        }
        for (_, interface) in interfacesByNumber {
            interface.destroy()
        }
        interfacesByNumber = [:]
        lanes = []
        var restoreVerified = !seized
        if let device {
            if seized && !isDisconnected {
                do {
                    probeLog("restore submit configure value=0 matchInterfaces=false")
                    try device.__configure(withValue: 0, matchInterfaces: false)
                    probeLog("restore deconfigure complete")
                } catch {
                    probeLog("restore deconfigure failed error=\(error); configuring 1 anyway")
                }
                do {
                    probeLog("restore submit configure value=1 matchInterfaces=true")
                    try device.__configure(withValue: 1, matchInterfaces: true)
                    probeLog("restore configure complete")
                    restoreVerified = true
                } catch {
                    probeLog("RESTORE FAILED error=\(error)")
                }
            } else if isDisconnected {
                probeLog("device gone; nothing to restore, next plug-in matches the normal drivers")
                restoreVerified = true
            }
            device.destroy()
            self.device = nil
            probeLog("device released (destroy)")
        }
        for service in interfaceServices {
            IOObjectRelease(service)
        }
        interfaceServices = []
        if restoreVerified && seized && !isDisconnected {
            restoreVerified = waitForDriverRematch()
        }
        if deviceService != 0 {
            IOObjectRelease(deviceService)
            deviceService = 0
        }
        let snapshot = rawQueue.sync { evidence }
        let streamVerdict = rawQueue.sync { contactGate.verdict }
        let readLost = rawQueue.sync { readLossReported }
        var verdict: String
        var code: Int32
        if let early {
            verdict = early.0
            code = early.1
        } else if options.service && isDisconnected {
            verdict = "DEVICE_GONE"
            code = ProbeExit.deviceGone
        } else if !ready {
            verdict = "INCONCLUSIVE_NOT_READY"
            code = ProbeExit.inconclusive
        } else if options.stream && readLost {
            verdict = "STREAM_READ_LOST"
            code = ProbeExit.inconclusive
        } else if options.stream && streamVerdict == .mouseOnly {
            verdict = "MOUSE_ONLY"
            code = ProbeExit.mouseOnly
        } else if options.stream && streamVerdict == .noContact {
            verdict = "NO_CONTACT"
            code = ProbeExit.noContact
        } else if options.stream {
            verdict = "STREAM_DONE"
            code = ProbeExit.contactsObserved
        } else if snapshot.touchReportsWithContacts > 0 {
            verdict = "PTP_CONTACTS_OBSERVED"
            code = ProbeExit.contactsObserved
        } else if snapshot.validTouchReports > 0 {
            verdict = "INCONCLUSIVE_PTP_REPORTS_WITHOUT_ACTIVE_CONTACT"
            code = ProbeExit.inconclusive
        } else if snapshot.validMouseReports > 0 {
            verdict = "INCONCLUSIVE_MOUSE_REPORTS_ONLY"
            code = ProbeExit.inconclusive
        } else {
            verdict = "INCONCLUSIVE_NO_DATA"
            code = ProbeExit.inconclusive
        }
        if !restoreVerified {
            code = ProbeExit.restoreUnverified
            verdict += "+RESTORE_UNVERIFIED (unplug and replug the device)"
        }
        for line in laneSummary {
            probeLog("summary lane \(line)")
        }
        if options.mode == .rearm {
            let discarded = rawQueue.sync { reportGate.discarded }
            probeLog("summary rearm steps=\(rearmSequence.completed.map { step in step.name }) touchSignalled=\(rearmSequence.touchSignalled) earlyReportsDiscarded=\(discarded)")
        }
        probeLog("summary ready=\(ready) adequateConfiguration=\(configurationAdequate) interrupted=\(interrupted) disconnected=\(isDisconnected)")
        probeLog("summary validMouse=\(snapshot.validMouseReports) validTouch=\(snapshot.validTouchReports) touchWithContacts=\(snapshot.touchReportsWithContacts) malformed=\(snapshot.malformedReports)")
        probeLog("summary maxActiveContacts=\(snapshot.maximumActiveContacts) distinctActiveIDs=\(snapshot.distinctActiveIDs.sorted())")
        if options.stream {
            probeLog("summary streamDroppedLines=\(sink.droppedLines)")
        } else if let richest = snapshot.richestReport {
            probeLog("summary richestReport \(ReportDecoder.describe(.touch(richest)))")
        }
        for note in notes {
            probeLog("note \(note)")
        }
        probeLog("VERDICT \(verdict) exit=\(code)")
        exit(code)
    }

    private func waitForDriverRematch() -> Bool {
        let deadline = DispatchTime.now() + .seconds(KernelCodes.rematchPollSeconds)
        while DispatchTime.now() < deadline {
            let records = listInterfaces()
            let matched = records.filter { record in hasAppleHIDChild(record.service) }.map { record in record.number }.sorted()
            for record in records {
                IOObjectRelease(record.service)
            }
            if matched == [ProbeLayout.mouseInterfaceNumber, ProbeLayout.touchInterfaceNumber] {
                probeLog("restore verified: \(KernelCodes.appleHIDDriverClass) attached again under interfaces \(matched)")
                return true
            }
            usleep(200_000)
        }
        probeLog("restore not observed within \(KernelCodes.rematchPollSeconds)s: no \(KernelCodes.appleHIDDriverClass) under both interfaces")
        return false
    }

    private func hasAppleHIDChild(_ entry: io_registry_entry_t) -> Bool {
        var iterator: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(entry, KernelCodes.servicePlane, &iterator) == KERN_SUCCESS else {
            return false
        }
        defer { IOObjectRelease(iterator) }
        var found = false
        while true {
            let child = IOIteratorNext(iterator)
            if child == 0 {
                break
            }
            if IOObjectConformsTo(child, KernelCodes.appleHIDDriverClass) != 0 {
                found = true
            }
            IOObjectRelease(child)
        }
        return found
    }

    private func stopNotifications() {
        if publishIterator != 0 {
            IOObjectRelease(publishIterator)
            publishIterator = 0
        }
        if let port = notificationPort {
            IONotificationPortDestroy(port)
            notificationPort = nil
        }
    }

    /// Fresh snapshot of every same-VID/PID `IOUSBHostDevice` currently
    /// registered, read only (no open); nil when it cannot be taken.
    private func presentIdentities() -> [ResetIdentity]? {
        guard let matching = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary? else {
            return nil
        }
        matching["idVendor"] = ProbeLayout.vendorID
        matching["idProduct"] = ProbeLayout.productID
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching as CFDictionary, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }
        let services = drain(iterator)
        defer {
            for service in services {
                IOObjectRelease(service)
            }
        }
        guard IOIteratorIsValid(iterator) != 0 else {
            return nil
        }
        return services.map { readResetIdentity($0) }
    }

    private func drain(_ iterator: io_iterator_t) -> [io_service_t] {
        var services: [io_service_t] = []
        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 {
                break
            }
            services.append(service)
        }
        return services
    }

    private func integerProperty(_ entry: io_registry_entry_t, _ key: String) -> Int? {
        guard let unmanaged = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0) else {
            return nil
        }
        return (unmanaged.takeRetainedValue() as? NSNumber)?.intValue
    }

    private func stringProperty(_ entry: io_registry_entry_t, _ key: String) -> String? {
        guard let unmanaged = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0) else {
            return nil
        }
        return (unmanaged.takeRetainedValue() as? NSString).map { value in value as String }
    }

    private func registryEntryID(_ entry: io_registry_entry_t) -> UInt64? {
        var entryID: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(entry, &entryID) == KERN_SUCCESS else {
            return nil
        }
        return entryID
    }

    private func registryID(_ entry: io_registry_entry_t) -> String {
        var entryID: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(entry, &entryID) == KERN_SUCCESS else {
            return "unknown"
        }
        return HexCodec.number(entryID, digits: 16)
    }
}
#endif
