/// Stream-mode decision between armed reads and real gestures, kept free
/// of IOUSBHost so `selftest` can exercise it on any Swift 6 toolchain.
/// Armed reads alone prove nothing: only a valid id 4 report with a Tip
/// contact does. Mouse reports without any contact mean the pad left PTP
/// mode, so the probe stops quickly and hands the pad back to macOS.
enum StreamVerdict: Equatable, Sendable {
    case gesturesObserved
    case mouseOnly
    case noContact
}

struct StreamContactGate: Equatable, Sendable {
    static let mouseReportsBeforeGrace = 3
    static let mouseOnlyGraceMilliseconds = 1_500
    static let silenceMilliseconds = 12_000

    private(set) var contactSeen = false
    private(set) var mouseReports = 0
    private(set) var mouseGraceRequested = false

    /// Counts one valid mouse report. Returns true exactly once, when the
    /// threshold is reached before any contact: the caller then schedules
    /// one grace check.
    mutating func observeMouse() -> Bool {
        mouseReports += 1
        guard !contactSeen, !mouseGraceRequested, mouseReports >= Self.mouseReportsBeforeGrace else {
            return false
        }
        mouseGraceRequested = true
        return true
    }

    /// Records one valid id 4 report. Returns true exactly once, on the
    /// first report carrying at least one Tip contact.
    mutating func observeTouch(activeContacts: Int) -> Bool {
        guard activeContacts > 0, !contactSeen else {
            return false
        }
        contactSeen = true
        return true
    }

    /// Whether a grace or silence deadline must stop the stream now.
    var stopsAtDeadline: Bool {
        !contactSeen
    }

    var verdict: StreamVerdict {
        if contactSeen {
            return .gesturesObserved
        }
        return mouseReports > 0 ? .mouseOnly : .noContact
    }
}

/// Service mode only, after the first contact: the pad may fall back to
/// mouse mode, whose reports are not forwarded, leaving the pointer dead.
/// Three consecutive valid mouse reports without any valid id 4 report
/// between them request one grace check; the stream stops at that check
/// only if no valid id 4 report arrived since the trigger. A valid id 4
/// report resets the streak and allows a later trigger.
struct MouseFallbackGate: Equatable, Sendable {
    static let mouseReportsBeforeGrace = 3
    static let graceMilliseconds = 1_500

    private(set) var streak = 0
    private(set) var touchReports = 0
    private(set) var triggered = false

    /// Records one valid id 4 report, with or without a Tip contact.
    mutating func observeTouch() {
        touchReports += 1
        streak = 0
        triggered = false
    }

    /// Counts one valid mouse report. Before the first contact it does
    /// nothing. Returns a trigger token exactly once per streak, at the
    /// threshold: the caller then schedules one grace check with it.
    mutating func observeMouse(contactSeen: Bool) -> Int? {
        guard contactSeen else {
            return nil
        }
        streak += 1
        guard !triggered, streak >= Self.mouseReportsBeforeGrace else {
            return nil
        }
        triggered = true
        return touchReports
    }

    /// Whether the grace check of `trigger` must stop the stream now: no
    /// valid id 4 report arrived since that trigger.
    func stopsAtDeadline(trigger: Int) -> Bool {
        touchReports == trigger
    }
}
