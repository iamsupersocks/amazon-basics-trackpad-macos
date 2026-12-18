enum OfflineModes {
    static let publicVectorHex = "04 03 44 04 71 01 07 01 04 92 02 0b b6 04 4f 03 0f bd 06 a2 03 00 00 00 00 00 fc 86 04 00"

    static func runDecode() -> Int32 {
        var lineNumber = 0
        var accepted = 0
        var rejected = 0
        while let line = readLine(strippingNewline: true) {
            lineNumber += 1
            let trimmed = String(line.drop(while: { character in character == " " || character == "\t" }))
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                continue
            }
            do {
                let bytes = try HexCodec.parse(trimmed)
                let report = try ReportDecoder.decodeStandalone(bytes)
                accepted += 1
                print("line \(lineNumber) OK \(ReportDecoder.describe(report))")
            } catch {
                rejected += 1
                print("line \(lineNumber) REJECT \(error)")
            }
        }
        print("summary accepted=\(accepted) rejected=\(rejected)")
        return accepted > 0 && rejected == 0 ? 0 : 5
    }

    static func runSelfTest() -> Int32 {
        var failures = 0
        var checks = 0

        func check(_ name: String, _ passed: Bool) {
            checks += 1
            if !passed {
                failures += 1
            }
            print("\(passed ? "PASS" : "FAIL") \(name)")
        }

        func expectRejection(_ name: String, bytes: [UInt8], expected: ReportRejection) {
            do {
                let report = try ReportDecoder.decodeStandalone(bytes)
                check("\(name) rejected (decoded \(ReportDecoder.describe(report)))", false)
            } catch {
                check("\(name) rejected as \(expected)", error == expected)
            }
        }

        func expectHexRejection(_ name: String, text: String, expected: ReportRejection) {
            do {
                let bytes = try HexCodec.parse(text)
                check("\(name) rejected (parsed \(bytes.count) bytes)", false)
            } catch {
                check("\(name) rejected as \(expected)", error == expected)
            }
        }

        func mutated(_ source: [UInt8], _ changes: [(Int, UInt8)]) -> [UInt8] {
            var copy = source
            for (offset, value) in changes {
                copy[offset] = value
            }
            return copy
        }

        let publicVector: [UInt8]
        do {
            publicVector = try HexCodec.parse(publicVectorHex)
        } catch {
            print("FAIL public vector hex parse \(error)")
            return 6
        }
        check("public vector length 30", publicVector.count == ProbeLayout.touchReportLength)

        do {
            let report = try ReportDecoder.decodeTouch(publicVector)
            let active = report.activeContacts
            check("public vector four active contacts", active.count == 4)
            check("public vector distinct ids 0...3", active.map { contact in contact.contactID } == [0, 1, 2, 3])
            let coordinates = active.map { contact in [contact.positionX, contact.positionY] }
            check("public vector coordinates", coordinates == [[1092, 369], [1025, 658], [1206, 847], [1725, 930]])
            check("public vector confidence on all", active.allSatisfy { contact in contact.confidence })
            check("public vector scan time 34556", report.scanTime == 34556)
            check("public vector button released", report.buttonPressed == false)
            print("     \(ReportDecoder.describe(.touch(report)))")
        } catch {
            check("public vector decodes (\(error))", false)
        }

        let boundary = mutated(publicVector, [(2, 0xb5), (3, 0x07), (4, 0xb2), (5, 0x05)])
        do {
            let report = try ReportDecoder.decodeTouch(boundary)
            check("boundary x=1973 y=1458 accepted", report.activeContacts.first?.positionX == 1973 && report.activeContacts.first?.positionY == 1458)
        } catch {
            check("boundary x=1973 y=1458 accepted (\(error))", false)
        }

        var liftVector = [UInt8](repeating: 0, count: ProbeLayout.touchReportLength)
        liftVector[0] = 0x04
        liftVector[1] = 0x05
        liftVector[2] = 0x01
        liftVector[3] = 0x04
        liftVector[4] = 0x92
        liftVector[5] = 0x02
        liftVector[ProbeLayout.contactCountOffset] = 1
        do {
            let report = try ReportDecoder.decodeTouch(liftVector)
            check("lift report one reported zero active", report.reportedContacts.count == 1 && report.activeContacts.isEmpty)
        } catch {
            check("lift report decodes (\(error))", false)
        }

        do {
            let mouse = try ReportDecoder.decodeStandalone(try HexCodec.parse("01 fe 03 00"))
            check("mouse report 4 bytes without id", mouse == .mouse(MouseReport(buttons: 1, deltaX: -2, deltaY: 3, wheel: 0)))
        } catch {
            check("mouse report decodes (\(error))", false)
        }

        expectRejection("report id 0x05", bytes: mutated(publicVector, [(0, 0x05)]), expected: .unexpectedReportID(0x05))
        expectRejection("contact count 6", bytes: mutated(publicVector, [(28, 6)]), expected: .contactCountOutOfRange(6))
        expectRejection("x 1974", bytes: mutated(publicVector, [(2, 0xb6), (3, 0x07)]), expected: .coordinateOutOfRange(slot: 0, positionX: 1974, positionY: 369))
        expectRejection("y 1459", bytes: mutated(publicVector, [(4, 0xb3), (5, 0x05)]), expected: .coordinateOutOfRange(slot: 0, positionX: 1092, positionY: 1459))
        expectRejection("duplicate id 0", bytes: mutated(publicVector, [(6, 0x03)]), expected: .duplicateContactID(0))
        expectRejection("count 3 with 4 slots filled", bytes: mutated(publicVector, [(28, 3)]), expected: .unusedSlotNotEmpty(slot: 3))
        expectRejection("reserved flag bits", bytes: mutated(publicVector, [(1, 0x23)]), expected: .reservedFlagBits(slot: 0, flags: 0x23))
        expectRejection("reserved button bits", bytes: mutated(publicVector, [(29, 0x02)]), expected: .reservedButtonBits(0x02))
        expectRejection("truncated 29 bytes", bytes: Array(publicVector.prefix(29)), expected: .unexpectedLength(29))
        expectRejection("oversized 31 bytes", bytes: publicVector + [0x00], expected: .unexpectedLength(31))
        expectRejection("5 byte report", bytes: [1, 2, 3, 4, 5], expected: .unexpectedLength(5))
        expectHexRejection("odd hex", text: "04 0", expected: .oddHexDigitCount(3))
        expectHexRejection("non hex character", text: "04 zz", expected: .invalidHexCharacter("z"))
        expectHexRejection("empty line", text: "   ", expected: .emptyInput)

        var silent = StreamContactGate()
        check("gate silence stops with NO_CONTACT", silent.stopsAtDeadline && silent.verdict == .noContact)
        check("gate touch report without Tip is not a contact", !silent.observeTouch(activeContacts: 0) && silent.verdict == .noContact)

        var mouseOnly = StreamContactGate()
        let mouseSignals = (0..<5).map { _ in mouseOnly.observeMouse() }
        check("gate grace requested once at third mouse report", mouseSignals == [false, false, true, false, false])
        check("gate mouse only stops with MOUSE_ONLY", mouseOnly.stopsAtDeadline && mouseOnly.verdict == .mouseOnly)

        var contactDuringGrace = StreamContactGate()
        for _ in 0..<3 {
            _ = contactDuringGrace.observeMouse()
        }
        check("gate first Tip contact signalled once", contactDuringGrace.observeTouch(activeContacts: 1) && !contactDuringGrace.observeTouch(activeContacts: 2))
        check("gate contact during grace keeps the stream", !contactDuringGrace.stopsAtDeadline && contactDuringGrace.verdict == .gesturesObserved)

        var contactFirst = StreamContactGate()
        _ = contactFirst.observeTouch(activeContacts: 4)
        let lateMouse = (0..<4).map { _ in contactFirst.observeMouse() }
        check("gate mouse after contact never requests grace", lateMouse.allSatisfy { signal in !signal } && contactFirst.verdict == .gesturesObserved)
        check("gate long pause after contact keeps the stream", !contactFirst.stopsAtDeadline)

        runRearmChecks(check)
        runStreamArgumentChecks(check)
        runMouseFallbackChecks(check)
        runResetChecks(check)

        print("selftest checks=\(checks) failures=\(failures)")
        return failures == 0 ? 0 : 6
    }

    static func runRearmChecks(_ check: (String, Bool) -> Void) {
        func interface(_ number: Int, apple: Bool, hid: Bool, boot: Bool = true, listed: Bool = true) -> RearmInterfaceState {
            RearmInterfaceState(number: number, bootHID: boot, appleDriver: apple, anyHIDDriver: hid, childrenListed: listed)
        }
        let driven = [interface(1, apple: true, hid: true), interface(0, apple: true, hid: true)]
        check("rearm precondition both Apple drivers accepted", RearmRules.preconditionRefusal(driven) == nil)
        check("rearm precondition driver missing on if1 refused", RearmRules.preconditionRefusal([interface(0, apple: true, hid: true), interface(1, apple: false, hid: false)]) != nil)
        check("rearm precondition generic HID only refused", RearmRules.preconditionRefusal([interface(0, apple: true, hid: true), interface(1, apple: false, hid: true)]) != nil)
        check("rearm precondition single interface refused", RearmRules.preconditionRefusal([interface(0, apple: true, hid: true)]) != nil)
        check("rearm precondition no interface refused", RearmRules.preconditionRefusal([]) != nil)
        check("rearm precondition extra interface refused", RearmRules.preconditionRefusal(driven + [interface(2, apple: true, hid: true)]) != nil)

        let bare = [interface(0, apple: false, hid: false), interface(1, apple: false, hid: false)]
        check("rearm reconfigured without HID accepted", RearmRules.parasiticRefusal(bare) == nil)
        check("rearm Apple driver reattached on if0 refused", RearmRules.parasiticRefusal([interface(0, apple: true, hid: true), interface(1, apple: false, hid: false)]) != nil)
        check("rearm generic HID reattached on if1 refused", RearmRules.parasiticRefusal([interface(0, apple: false, hid: false), interface(1, apple: false, hid: true)]) != nil)
        check("rearm interface missing after reconfigure refused", RearmRules.parasiticRefusal([interface(0, apple: false, hid: false)]) != nil)

        check("rearm precondition if1 not boot 3/1/2 refused before seize", RearmRules.preconditionRefusal([interface(0, apple: true, hid: true), interface(1, apple: true, hid: true, boot: false)]) != nil)
        check("rearm precondition if0 not boot 3/1/2 refused before seize", RearmRules.preconditionRefusal([interface(0, apple: true, hid: true, boot: false), interface(1, apple: true, hid: true)]) != nil)
        check("rearm boot 3/1/2 recognised", RearmRules.isBootHID(interfaceClass: 3, interfaceSubclass: 1, interfaceProtocol: 2))
        check("rearm boot keyboard 3/1/1 and unknown -1 rejected", !RearmRules.isBootHID(interfaceClass: 3, interfaceSubclass: 1, interfaceProtocol: 1)
            && !RearmRules.isBootHID(interfaceClass: -1, interfaceSubclass: -1, interfaceProtocol: -1))
        let unlisted = [interface(0, apple: true, hid: true), interface(1, apple: true, hid: true, listed: false)]
        check("rearm unlisted HID children refused before seize", RearmRules.childUncertainty(unlisted) != nil && RearmRules.preconditionRefusal(unlisted) != nil)
        check("rearm unlisted HID children refused after reconfigure", RearmRules.parasiticRefusal([interface(0, apple: false, hid: false), interface(1, apple: false, hid: false, listed: false)]) != nil)
        check("rearm fully listed children are certain", RearmRules.childUncertainty(driven) == nil && RearmRules.childUncertainty(bare) == nil)

        check("walk complete is certain", RearmRules.walkUncertainty(iteratorOpened: true, iteratorStillValid: true, unnumberedInterfaces: 0) == nil)
        check("walk without iterator is uncertain, not empty", RearmRules.walkUncertainty(iteratorOpened: false, iteratorStillValid: true, unnumberedInterfaces: 0) != nil)
        check("walk invalidated mid-way is uncertain", RearmRules.walkUncertainty(iteratorOpened: true, iteratorStillValid: false, unnumberedInterfaces: 0) != nil)
        check("walk with unnumbered interface is uncertain", RearmRules.walkUncertainty(iteratorOpened: true, iteratorStillValid: true, unnumberedInterfaces: 1) != nil)

        var uncertainFirst = DeconfigureWatch()
        let uncertainFirstState = uncertainFirst.observe(interfacesPresent: nil, elapsedMilliseconds: 0)
        check("deconfigure uncertain first sample fails, never read as empty", uncertainFirstState != .waiting && uncertainFirstState != .stable && uncertainFirst.clearedAt == nil)
        var uncertainDwell = DeconfigureWatch()
        _ = uncertainDwell.observe(interfacesPresent: 0, elapsedMilliseconds: 0)
        _ = uncertainDwell.observe(interfacesPresent: 0, elapsedMilliseconds: 500)
        let uncertainDwellState = uncertainDwell.observe(interfacesPresent: nil, elapsedMilliseconds: 900)
        let afterUncertain = uncertainDwell.observe(interfacesPresent: 0, elapsedMilliseconds: 1_200)
        check("deconfigure uncertain sample during dwell fails for good", uncertainDwellState != .waiting && uncertainDwellState != .stable && afterUncertain == uncertainDwellState && uncertainDwell.emptySamples == 2)

        var producer = RearmReportGate(rearm: true)
        let beforeTouch = (0..<3).map { _ in producer.admit() }
        check("rearm producer discards every report before TOUCH", beforeTouch == [false, false, false] && producer.discarded == 3)
        producer.inviteTouch()
        let afterTouch = (0..<2).map { _ in producer.admit() }
        check("rearm producer forwards after TOUCH without replaying earlier reports", afterTouch == [true, true] && producer.discarded == 3)
        var normal = RearmReportGate(rearm: false)
        check("non-rearm producer forwards from the first report", normal.admit() && normal.discarded == 0)

        var quick = DeconfigureWatch()
        let quickStates = [(0, 0), (0, 500), (0, 999), (0, 1_000)].map { sample in
            quick.observe(interfacesPresent: sample.0, elapsedMilliseconds: sample.1)
        }
        check("deconfigure stable only after the full dwell", quickStates == [.waiting, .waiting, .waiting, .stable] && quick.emptySamples == 4)

        var late = DeconfigureWatch()
        let lateStates = [(2, 0), (2, 1_500), (0, 1_600), (0, 2_500), (0, 2_600)].map { sample in
            late.observe(interfacesPresent: sample.0, elapsedMilliseconds: sample.1)
        }
        check("deconfigure dwell counted from the first empty sample", lateStates == [.waiting, .waiting, .waiting, .waiting, .stable] && late.clearedAt == 1_600)

        var lingering = DeconfigureWatch()
        _ = lingering.observe(interfacesPresent: 2, elapsedMilliseconds: 0)
        let lingeringState = lingering.observe(interfacesPresent: 1, elapsedMilliseconds: DeconfigureWatch.clearDeadlineMilliseconds)
        check("deconfigure interfaces still present at deadline fails", lingeringState != .waiting && lingeringState != .stable)

        var flapping = DeconfigureWatch()
        _ = flapping.observe(interfacesPresent: 0, elapsedMilliseconds: 100)
        let reappeared = flapping.observe(interfacesPresent: 2, elapsedMilliseconds: 600)
        let afterwards = flapping.observe(interfacesPresent: 0, elapsedMilliseconds: 2_000)
        check("deconfigure reappearance fails for good", reappeared != .waiting && reappeared != .stable && afterwards == reappeared)

        var ordered = RearmSequence()
        let accepted = RearmStep.allCases.map { step in ordered.advance(to: step) }
        check("rearm full order accepted", accepted.allSatisfy { passed in passed } && ordered.touchSignalled)
        check("rearm second attempt refused", !ordered.advance(to: .preconditionsVerified) && ordered.stopped)

        var skipped = RearmSequence()
        let verifiedFirst = skipped.advance(to: .preconditionsVerified)
        let seizedBeforeLift = skipped.advance(to: .seized)
        let liftAfterRefusal = skipped.advance(to: .liftStarted)
        check("rearm seize before lift refused and attempt stopped", verifiedFirst && !seizedBeforeLift && !liftAfterRefusal && skipped.stopped)

        var early = RearmSequence()
        for step in RearmStep.allCases where step.rawValue < RearmStep.activationRequested.rawValue {
            _ = early.advance(to: step)
        }
        check("rearm touch before armed reads refused", !early.advance(to: .touchSignalled) && !early.touchSignalled)

        var halted = RearmSequence()
        _ = halted.advance(to: .preconditionsVerified)
        halted.stop()
        check("rearm stop refuses every later step", !halted.advance(to: .liftStarted) && halted.completed == [.preconditionsVerified])

        var repeated = RearmSequence()
        _ = repeated.advance(to: .preconditionsVerified)
        check("rearm repeated step refused", !repeated.advance(to: .preconditionsVerified))

        check("rearm lift before seize, deconfigure dwell before reconfigure, activation before touch", RearmStep.liftStarted.rawValue < RearmStep.seized.rawValue
            && RearmStep.deconfiguredStable.rawValue < RearmStep.reconfigured.rawValue
            && RearmStep.interfacesWithoutHID.rawValue < RearmStep.activationRequested.rawValue
            && RearmStep.readsArmed.rawValue < RearmStep.touchSignalled.rawValue)
    }

    static func runStreamArgumentChecks(_ check: (String, Bool) -> Void) {
        func parse(_ words: [String]) -> StreamArguments? {
            parseStreamArguments(words[...])
        }
        let rearm = parse(["rearm", "--seconds", "60"])
        check("stream rearm bounded accepted", rearm?.launch == .rearm && rearm?.seconds == 60 && rearm?.continuous == false)
        check("stream rearm continuous refused", parse(["rearm", "--continuous"]) == nil)
        check("stream rearm without seconds refused", parse(["rearm"]) == nil)
        check("stream rearm wait seconds refused", parse(["rearm", "--wait-seconds", "10", "--seconds", "60"]) == nil)
        check("stream rearm seconds and continuous refused", parse(["rearm", "--seconds", "60", "--continuous"]) == nil)
        check("stream wait continuous unchanged", parse(["wait", "--wait-seconds", "30", "--continuous"]) == StreamArguments(launch: .wait, waitSeconds: 30, seconds: nil, continuous: true))
        check("stream present bounded unchanged", parse(["present", "--seconds", "120"]) == StreamArguments(launch: .present, waitSeconds: 60, seconds: 120, continuous: false))
        check("stream present wait seconds refused", parse(["present", "--wait-seconds", "30", "--seconds", "120"]) == nil)

        check("stream service reset-present accepted, continuous implied", parse(["wait", "--service", "--reset-present"]) == StreamArguments(launch: .wait, waitSeconds: 60, seconds: nil, continuous: true, service: true, resetPresent: true, waitForever: false))
        check("stream service reset-present wait seconds accepted", parse(["wait", "--reset-present", "--wait-seconds", "30", "--service"]) == StreamArguments(launch: .wait, waitSeconds: 30, seconds: nil, continuous: true, service: true, resetPresent: true, waitForever: false))
        check("stream service wait-forever accepted", parse(["wait", "--service", "--wait-forever"]) == StreamArguments(launch: .wait, waitSeconds: 60, seconds: nil, continuous: true, service: true, resetPresent: false, waitForever: true))
        let recovery = ["wait", "--service", "--wait-forever", "--recover-present"]
        check("opt-in recovery", parse(recovery)?.recoverPresent == true)
        check("no duplicate recovery", parse(recovery + ["--recover-present"]) == nil)
        check("no recovery on reset", parse(["wait", "--service", "--reset-present", "--recover-present"]) == nil)
        check("no recovery outside service", parse(["wait", "--continuous", "--recover-present"]) == nil)
        check("stream service without reset-present or wait-forever refused", parse(["wait", "--service"]) == nil)
        check("stream service with both reset-present and wait-forever refused", parse(["wait", "--service", "--reset-present", "--wait-forever"]) == nil)
        check("stream service seconds refused", parse(["wait", "--service", "--reset-present", "--seconds", "60"]) == nil)
        check("stream service continuous refused", parse(["wait", "--service", "--wait-forever", "--continuous"]) == nil)
        check("stream service wait-forever wait seconds refused", parse(["wait", "--service", "--wait-forever", "--wait-seconds", "30"]) == nil)
        check("stream service wait seconds out of range refused", parse(["wait", "--service", "--reset-present", "--wait-seconds", "121"]) == nil)
        check("stream reset-present without service refused", parse(["wait", "--reset-present", "--continuous"]) == nil)
        check("stream wait-forever without service refused", parse(["wait", "--wait-forever", "--continuous"]) == nil)
        check("stream present service refused", parse(["present", "--service", "--reset-present"]) == nil)
        check("stream rearm service refused", parse(["rearm", "--service", "--wait-forever"]) == nil)
        check("stream duplicate service refused", parse(["wait", "--service", "--service", "--reset-present"]) == nil)
        check("stream duplicate reset-present refused", parse(["wait", "--service", "--reset-present", "--reset-present"]) == nil)
        check("stream duplicate wait-forever refused", parse(["wait", "--service", "--wait-forever", "--wait-forever"]) == nil)
        check("stream service duplicate wait seconds refused", parse(["wait", "--service", "--reset-present", "--wait-seconds", "30", "--wait-seconds", "40"]) == nil)
    }

    static func runMouseFallbackChecks(_ check: (String, Bool) -> Void) {
        var beforeContact = MouseFallbackGate()
        let early = (0..<5).map { _ in beforeContact.observeMouse(contactSeen: false) }
        check("fallback no trigger before the first contact", early.allSatisfy { token in token == nil } && beforeContact.streak == 0)

        var fallen = MouseFallbackGate()
        fallen.observeTouch()
        let signals = (0..<5).map { _ in fallen.observeMouse(contactSeen: true) }
        check("fallback triggers once at the third consecutive mouse report", signals.map { token in token != nil } == [false, false, true, false, false])
        if let trigger = signals[2] {
            check("fallback stops at deadline without any id 4 report", fallen.stopsAtDeadline(trigger: trigger))
        } else {
            check("fallback stops at deadline without any id 4 report (no trigger)", false)
        }

        var recovered = MouseFallbackGate()
        recovered.observeTouch()
        var firstTrigger: Int?
        for _ in 0..<3 {
            firstTrigger = recovered.observeMouse(contactSeen: true) ?? firstTrigger
        }
        recovered.observeTouch()
        if let firstTrigger {
            check("fallback id 4 report during grace keeps the stream", !recovered.stopsAtDeadline(trigger: firstTrigger))
        } else {
            check("fallback id 4 report during grace keeps the stream (no trigger)", false)
        }
        let again = (0..<3).map { _ in recovered.observeMouse(contactSeen: true) }
        check("fallback id 4 report re-allows a later trigger", again[0] == nil && again[1] == nil && again[2] != nil)
        if let firstTrigger, let secondTrigger = again[2] {
            check("fallback stale grace check ignored, new one stops", !recovered.stopsAtDeadline(trigger: firstTrigger) && recovered.stopsAtDeadline(trigger: secondTrigger))
        } else {
            check("fallback stale grace check ignored, new one stops (no trigger)", false)
        }

        var interleaved = MouseFallbackGate()
        interleaved.observeTouch()
        _ = interleaved.observeMouse(contactSeen: true)
        _ = interleaved.observeMouse(contactSeen: true)
        interleaved.observeTouch()
        let afterBreak = (0..<2).map { _ in interleaved.observeMouse(contactSeen: true) }
        check("fallback id 4 report between mouse reports breaks the streak", afterBreak.allSatisfy { token in token == nil } && interleaved.streak == 2)
    }

    static func runResetChecks(_ check: (String, Bool) -> Void) {
        let target = ResetIdentity(
            conformsToHostDevice: true,
            productName: "amazonbasics_touchpad",
            vendorName: "Telink",
            vendorID: 0x248a,
            productID: 0x8278,
            deviceRelease: 0x0105,
            locationID: 0x0110_0000,
            registryID: 0x0000_0001_0000_0abc
        )
        check("reset identity accepted", ResetRules.identityRefusal(target) == nil)

        let mismatches: [(String, (inout ResetIdentity) -> Void)] = [
            ("not IOUSBHostDevice", { identity in identity.conformsToHostDevice = false }),
            ("product name mismatch", { identity in identity.productName = "Amazonbasics_touchpad" }),
            ("vendor name mismatch", { identity in identity.vendorName = "telink" }),
            ("idVendor mismatch", { identity in identity.vendorID = 0x248b }),
            ("idProduct mismatch", { identity in identity.productID = 0x8279 }),
            ("bcdDevice mismatch", { identity in identity.deviceRelease = 0x0106 }),
            ("product name missing", { identity in identity.productName = nil }),
            ("vendor name missing", { identity in identity.vendorName = nil }),
            ("idVendor missing", { identity in identity.vendorID = nil }),
            ("idProduct missing", { identity in identity.productID = nil }),
            ("bcdDevice missing", { identity in identity.deviceRelease = nil }),
            ("locationID missing", { identity in identity.locationID = nil }),
            ("registryID missing", { identity in identity.registryID = nil }),
        ]
        for (name, change) in mismatches {
            var identity = target
            change(&identity)
            check("reset identity refused: \(name)", ResetRules.identityRefusal(identity) != nil)
        }

        check("reset selection none present is absent", ResetRules.selection(presentCount: 0) == .absent)
        check("reset selection single present accepted", ResetRules.selection(presentCount: 1) == .single)
        check("reset selection two present refused as ambiguous", ResetRules.selection(presentCount: 2) == .ambiguous(2))

        check("reset re-check same service accepted", ResetRules.recheckRefusal(target, original: target) == nil)
        var moved = target
        moved.registryID = 0x0000_0001_0000_0abd
        check("reset re-check other registryID refused", ResetRules.recheckRefusal(moved, original: target) != nil)

        var republished = target
        republished.registryID = 0x0000_0001_0000_0b00
        check("reset republished target accepted (same location, new registryID)", ResetRules.republishRefusal(republished, original: target) == nil)
        check("reset republished same registryID refused (old service)", ResetRules.republishRefusal(target, original: target) != nil)
        var otherPort = republished
        otherPort.locationID = 0x0120_0000
        check("reset republished other locationID refused", ResetRules.republishRefusal(otherPort, original: target) != nil)
        var foreign = republished
        foreign.productName = "other_touchpad"
        check("reset republished foreign identity refused", ResetRules.republishRefusal(foreign, original: target) != nil)
        var unreadable = republished
        unreadable.registryID = nil
        check("reset republished unreadable registryID refused", ResetRules.republishRefusal(unreadable, original: target) != nil)

        runPermanentChecks(check, target: target)
    }

    /// Service wait-forever connection rule: strict identity, single
    /// publication, single same-pair device in the registry.
    static func runPermanentChecks(_ check: (String, Bool) -> Void, target: ResetIdentity) {
        check("permanent nominal single strict pad accepted", ResetRules.permanentRefusal(published: [target], present: [target]) == nil)

        var wrongVendor = target
        wrongVendor.vendorName = "OtherVendor"
        check("permanent wrong vendor name refused", ResetRules.permanentRefusal(published: [wrongVendor], present: [wrongVendor]) != nil)
        var wrongRelease = target
        wrongRelease.deviceRelease = 0x0106
        check("permanent wrong bcdDevice refused", ResetRules.permanentRefusal(published: [wrongRelease], present: [wrongRelease]) != nil)
        var wrongProduct = target
        wrongProduct.productName = "other_touchpad"
        check("permanent wrong product name refused", ResetRules.permanentRefusal(published: [wrongProduct], present: [wrongProduct]) != nil)
        var noClass = target
        noClass.conformsToHostDevice = false
        check("permanent non IOUSBHostDevice refused", ResetRules.permanentRefusal(published: [noClass], present: [noClass]) != nil)

        let incomplete: [(String, (inout ResetIdentity) -> Void)] = [
            ("product name", { identity in identity.productName = nil }),
            ("vendor name", { identity in identity.vendorName = nil }),
            ("idVendor", { identity in identity.vendorID = nil }),
            ("idProduct", { identity in identity.productID = nil }),
            ("bcdDevice", { identity in identity.deviceRelease = nil }),
            ("locationID", { identity in identity.locationID = nil }),
            ("registryID", { identity in identity.registryID = nil }),
        ]
        for (name, change) in incomplete {
            var identity = target
            change(&identity)
            check("permanent incomplete identity refused: \(name) unreadable", ResetRules.permanentRefusal(published: [identity], present: [identity]) != nil)
        }

        var twin = target
        twin.registryID = 0x0000_0001_0000_0b01
        twin.locationID = 0x0120_0000
        check("permanent two strict pads published together refused", ResetRules.permanentRefusal(published: [target, twin], present: [target, twin]) != nil)
        check("permanent strict pad published while another is present refused", ResetRules.permanentRefusal(published: [target], present: [target, twin]) != nil)
        var sameIDOtherModel = twin
        sameIDOtherModel.productName = "other_touchpad"
        check("permanent strict pad with another same-pair model present refused", ResetRules.permanentRefusal(published: [target], present: [target, sameIDOtherModel]) != nil)
        check("permanent strict pad with foreign publication in the same batch refused", ResetRules.permanentRefusal(published: [target, sameIDOtherModel], present: [target, sameIDOtherModel]) != nil)
        check("permanent empty publication refused", ResetRules.permanentRefusal(published: [], present: [target]) != nil)
        check("permanent registry snapshot unavailable refused", ResetRules.permanentRefusal(published: [target], present: nil) != nil)
        check("permanent publication absent from registry refused", ResetRules.permanentRefusal(published: [target], present: []) != nil)
        check("permanent registry holds another registryID refused", ResetRules.permanentRefusal(published: [target], present: [twin]) != nil)
        var movedPort = target
        movedPort.locationID = 0x0130_0000
        check("permanent registry locationID mismatch refused", ResetRules.permanentRefusal(published: [target], present: [movedPort]) != nil)
        var staleRegistry = target
        staleRegistry.deviceRelease = 0x0106
        check("permanent registry identity mismatch refused", ResetRules.permanentRefusal(published: [target], present: [staleRegistry]) != nil)
        check("absent at startup", ResetRules.connection(published: [], present: [], initial: true, recover: true) == .wait)
        check("passive ignores initial pad", ResetRules.connection(published: [target], present: [target], initial: true, recover: false) == .wait)
        check("initial pad needs recheck", ResetRules.connection(published: [target], present: [target], initial: true, recover: true) == .recheck)
        check("fresh connection", ResetRules.connection(published: [target], present: [target], initial: false, recover: true) == .seize)
        check("snapshot in flux", ResetRules.connection(published: [target], present: nil, initial: false, recover: true) == .recheck)
        check("passive never retries", ResetRules.connection(published: [target], present: nil, initial: false, recover: false) == .refuse)
        check("ambiguous publication", ResetRules.connection(published: [target, twin], present: nil, initial: false, recover: true) == .refuse)
        check("wrong model never retried", ResetRules.connection(published: [wrongRelease], present: nil, initial: false, recover: true) == .refuse)
        func recover(_ snapshot: [ResetIdentity]?, current: ResetIdentity? = nil, waiting: Bool = true, attempted: Bool = false) -> Bool {
            ResetRules.canRecover(original: target, current: current ?? target, present: snapshot, waiting: waiting, attempted: attempted)
        }
        check("stable unique original", recover([target]))
        check("must still exist", !recover(nil) && !recover([]))
        check("never a different pad", !recover([twin], current: twin) && !recover([twin]))
        check("never a moved pad", !recover([movedPort], current: movedPort))
        check("never ambiguous", !recover([target, twin]))
        check("never during shutdown", !recover([target], waiting: false))
        check("one reset per session", !recover([target], attempted: true))
    }
}
