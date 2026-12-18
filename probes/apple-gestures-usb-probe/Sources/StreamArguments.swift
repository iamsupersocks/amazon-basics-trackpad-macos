/// `stream` argument parsing, kept free of IOUSBHost so `selftest` can
/// check it. `rearm` only accepts a bounded `--seconds` trial. `--service`
/// only goes with `wait`, implies a continuous stream and requires exactly
/// one of `--reset-present` and `--wait-forever`.
enum StreamLaunch: Equatable, Sendable {
    case present
    case wait
    case rearm
}

struct StreamArguments: Equatable, Sendable {
    var launch: StreamLaunch
    var waitSeconds = 60
    var seconds: Int?
    var continuous = false
    var service = false
    var resetPresent = false
    var waitForever = false
    var recoverPresent = false

    var isWait: Bool {
        launch == .wait
    }
}

func parseStreamArguments(_ rest: ArraySlice<String>) -> StreamArguments? {
    var remaining = rest
    let launch: StreamLaunch
    switch remaining.popFirst() {
    case "present"?:
        launch = .present
    case "wait"?:
        launch = .wait
    case "rearm"?:
        launch = .rearm
    default:
        return nil
    }
    var parsed = StreamArguments(launch: launch)
    var waitSecondsGiven = 0
    while let flag = remaining.popFirst() {
        if flag == "--continuous" {
            guard !parsed.continuous, launch != .rearm else {
                return nil
            }
            parsed.continuous = true
            continue
        }
        if flag == "--service" {
            guard !parsed.service, parsed.isWait else {
                return nil
            }
            parsed.service = true
            continue
        }
        if flag == "--reset-present" {
            guard !parsed.resetPresent else {
                return nil
            }
            parsed.resetPresent = true
            continue
        }
        if flag == "--recover-present" {
            guard !parsed.recoverPresent else { return nil }
            parsed.recoverPresent = true
            continue
        }
        if flag == "--wait-forever" {
            guard !parsed.waitForever else {
                return nil
            }
            parsed.waitForever = true
            continue
        }
        guard let rawValue = remaining.popFirst(), let value = Int(rawValue) else {
            return nil
        }
        switch flag {
        case "--seconds" where parsed.seconds == nil && (1...3600).contains(value):
            parsed.seconds = value
        case "--wait-seconds" where parsed.isWait && (1...120).contains(value):
            parsed.waitSeconds = value
            waitSecondsGiven += 1
        default:
            return nil
        }
    }
    if parsed.service {
        guard !parsed.recoverPresent || parsed.waitForever else { return nil }
        guard !parsed.continuous, parsed.seconds == nil, parsed.resetPresent != parsed.waitForever, waitSecondsGiven <= 1 else {
            return nil
        }
        guard !parsed.waitForever || waitSecondsGiven == 0 else {
            return nil
        }
        parsed.continuous = true
        return parsed
    }
    guard !parsed.resetPresent, !parsed.waitForever, !parsed.recoverPresent else {
        return nil
    }
    guard parsed.continuous != (parsed.seconds != nil) else {
        return nil
    }
    return parsed
}
