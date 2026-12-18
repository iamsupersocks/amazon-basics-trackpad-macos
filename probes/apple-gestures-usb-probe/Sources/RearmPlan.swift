/// Hot rearm rules for the pad already attached to the Apple HID drivers,
/// kept free of IOUSBHost so `selftest` can exercise them on any Swift 6
/// toolchain. One attempt only: a refused precondition never seizes, and
/// any step out of order stops the attempt for good.
struct RearmInterfaceState: Equatable, Sendable {
    let number: Int
    let bootHID: Bool
    let appleDriver: Bool
    let anyHIDDriver: Bool
    let childrenListed: Bool
}

enum RearmRules {
    static let liftSeconds = 3
    static let pollMilliseconds = 100
    static let transitionBudgetSeconds = 20

    static var expectedNumbers: [Int] {
        [ProbeLayout.mouseInterfaceNumber, ProbeLayout.touchInterfaceNumber]
    }

    /// Whether an interface descriptor is HID boot mouse 3/1/2.
    static func isBootHID(interfaceClass: Int, interfaceSubclass: Int, interfaceProtocol: Int) -> Bool {
        interfaceClass == ProbeLayout.expectedInterfaceClass
            && interfaceSubclass == ProbeLayout.expectedInterfaceSubclass
            && interfaceProtocol == ProbeLayout.expectedInterfaceProtocol
    }

    /// Reason a registry walk below the device cannot be trusted, or nil
    /// when it is complete. A failed or invalidated iterator, or an
    /// interface without its number, is never read as an empty set.
    static func walkUncertainty(iteratorOpened: Bool, iteratorStillValid: Bool, unnumberedInterfaces: Int) -> String? {
        guard iteratorOpened else {
            return "child iterator unavailable"
        }
        guard iteratorStillValid else {
            return "registry changed during the walk"
        }
        guard unnumberedInterfaces == 0 else {
            return "\(unnumberedInterfaces) interface(s) without bInterfaceNumber"
        }
        return nil
    }

    /// Reason the HID children of some interface could not be listed, or
    /// nil when every interface was fully walked.
    static func childUncertainty(_ states: [RearmInterfaceState]) -> String? {
        let unlisted = states.filter { state in !state.childrenListed }.map { state in state.number }.sorted()
        guard unlisted.isEmpty else {
            return "HID children not listed under interfaces \(unlisted)"
        }
        return nil
    }

    /// Refusal reason before any seize, or nil when exactly interfaces
    /// 0 and 1 exist, both are HID boot 3/1/2 and each one carries an
    /// `AppleUserHIDDevice` child.
    static func preconditionRefusal(_ states: [RearmInterfaceState]) -> String? {
        let numbers = states.map { state in state.number }.sorted()
        guard numbers == expectedNumbers else {
            return "expected exactly interfaces \(expectedNumbers), found \(numbers)"
        }
        if let uncertain = childUncertainty(states) {
            return uncertain
        }
        let foreign = states.filter { state in !state.bootHID }.map { state in state.number }.sorted()
        guard foreign.isEmpty else {
            return "interfaces \(foreign) are not HID boot 3/1/2"
        }
        let missing = states.filter { state in !state.appleDriver }.map { state in state.number }.sorted()
        guard missing.isEmpty else {
            return "Apple HID driver not attached under interfaces \(missing)"
        }
        return nil
    }

    /// Refusal reason after reconfiguration without matching, or nil when
    /// exactly interfaces 0 and 1 exist and no HID driver came back.
    static func parasiticRefusal(_ states: [RearmInterfaceState]) -> String? {
        let numbers = states.map { state in state.number }.sorted()
        guard numbers == expectedNumbers else {
            return "expected exactly interfaces \(expectedNumbers) after reconfigure, found \(numbers)"
        }
        if let uncertain = childUncertainty(states) {
            return uncertain
        }
        let attached = states.filter { state in state.appleDriver || state.anyHIDDriver }.map { state in state.number }.sorted()
        guard attached.isEmpty else {
            return "HID driver reattached under interfaces \(attached)"
        }
        return nil
    }
}

enum DeconfigureState: Equatable, Sendable {
    case waiting
    case stable
    case failed(String)
}

/// Deconfigured state check after `configure(0)`. The interfaces must
/// disappear within `clearDeadlineMilliseconds`, then stay absent for
/// `dwellMilliseconds` (the Linux capture held about 1022 ms between
/// configurations 0 and 1). A reappearance is final. A nil sample means
/// the registry walk was uncertain; it is never read as an empty set and
/// is final as well.
struct DeconfigureWatch: Equatable, Sendable {
    static let clearDeadlineMilliseconds = 2_000
    static let dwellMilliseconds = 1_000

    private(set) var clearedAt: Int?
    private(set) var emptySamples = 0
    private(set) var state = DeconfigureState.waiting

    mutating func observe(interfacesPresent sample: Int?, elapsedMilliseconds: Int) -> DeconfigureState {
        guard state == .waiting else {
            return state
        }
        guard let interfacesPresent = sample else {
            state = .failed("interface enumeration uncertain \(elapsedMilliseconds)ms after configure 0")
            return state
        }
        if let clearedAt {
            if interfacesPresent > 0 {
                state = .failed("\(interfacesPresent) interface(s) reappeared \(elapsedMilliseconds - clearedAt)ms into the deconfigured dwell")
                return state
            }
            emptySamples += 1
            if elapsedMilliseconds - clearedAt >= Self.dwellMilliseconds {
                state = .stable
            }
            return state
        }
        if interfacesPresent == 0 {
            clearedAt = elapsedMilliseconds
            emptySamples = 1
        } else if elapsedMilliseconds >= Self.clearDeadlineMilliseconds {
            state = .failed("\(interfacesPresent) interface(s) still present \(elapsedMilliseconds)ms after configure 0")
        }
        return state
    }
}

/// Producer-side report order of a rearm stream. Reports pass only once
/// the `#touch` marker has been written; earlier ones are dropped for
/// good, never counted and never replayed. Other modes pass everything.
struct RearmReportGate: Equatable, Sendable {
    let rearm: Bool
    private(set) var touchInvited = false
    private(set) var discarded = 0

    init(rearm: Bool) {
        self.rearm = rearm
    }

    mutating func inviteTouch() {
        touchInvited = true
    }

    /// Whether one report may be processed now.
    mutating func admit() -> Bool {
        guard rearm, !touchInvited else {
            return true
        }
        discarded += 1
        return false
    }
}

enum RearmStep: Int, CaseIterable, Sendable {
    case preconditionsVerified
    case liftStarted
    case seized
    case deconfigured
    case deconfiguredStable
    case reconfigured
    case interfacesWithoutHID
    case activationRequested
    case readsArmed
    case touchSignalled

    var name: String {
        switch self {
        case .preconditionsVerified: "preconditions-verified"
        case .liftStarted: "lift-started"
        case .seized: "seized"
        case .deconfigured: "deconfigured"
        case .deconfiguredStable: "deconfigured-stable"
        case .reconfigured: "reconfigured-without-matching"
        case .interfacesWithoutHID: "interfaces-without-hid"
        case .activationRequested: "activation-requested"
        case .readsArmed: "reads-armed"
        case .touchSignalled: "touch-signalled"
        }
    }
}

/// Strict step order of one rearm attempt. A skipped, repeated or late
/// step, or an explicit stop, refuses every later step.
struct RearmSequence: Equatable, Sendable {
    private(set) var completed: [RearmStep] = []
    private(set) var stopped = false

    mutating func advance(to step: RearmStep) -> Bool {
        guard !stopped, step.rawValue == completed.count else {
            stopped = true
            return false
        }
        completed.append(step)
        return true
    }

    mutating func stop() {
        stopped = true
    }

    var touchSignalled: Bool {
        completed.last == .touchSignalled
    }
}
