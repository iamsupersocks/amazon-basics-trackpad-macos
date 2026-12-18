#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
#if canImport(IOUSBHost)
import Dispatch
#endif

let usageText = """
usage:
  apple-gestures-usb-probe selftest
  apple-gestures-usb-probe decode < reports.hex
  apple-gestures-usb-probe present [--capture-seconds 1...60]
  apple-gestures-usb-probe wait [--wait-seconds 1...120] [--capture-seconds 1...60]
  apple-gestures-usb-probe stream present (--seconds 1...3600 | --continuous)
  apple-gestures-usb-probe stream wait [--wait-seconds 1...120] (--seconds 1...3600 | --continuous)
  apple-gestures-usb-probe stream rearm --seconds 1...3600
  apple-gestures-usb-probe stream wait --service --reset-present [--wait-seconds 1...120]
  apple-gestures-usb-probe stream wait --service --wait-forever [--recover-present]
"""

struct LiveArguments {
    var waitSeconds = 60
    var captureSeconds = 15
}

func parseLiveArguments(_ rest: ArraySlice<String>, allowWait: Bool) -> LiveArguments? {
    var parsed = LiveArguments()
    var remaining = rest
    while let flag = remaining.popFirst() {
        guard let rawValue = remaining.popFirst(), let value = Int(rawValue) else {
            return nil
        }
        switch flag {
        case "--capture-seconds" where (1...60).contains(value):
            parsed.captureSeconds = value
        case "--wait-seconds" where allowWait && (1...120).contains(value):
            parsed.waitSeconds = value
        default:
            return nil
        }
    }
    return parsed
}

let commandArguments = Array(CommandLine.arguments.dropFirst())
guard let command = commandArguments.first else {
    print(usageText)
    exit(1)
}

switch command {
case "selftest":
    exit(OfflineModes.runSelfTest())
case "decode":
    exit(OfflineModes.runDecode())
case "present", "wait":
    let isWait = command == "wait"
    guard let live = parseLiveArguments(commandArguments.dropFirst(), allowWait: isWait) else {
        print(usageText)
        exit(1)
    }
    #if canImport(IOUSBHost)
    let probe = UsbGestureProbe(options: ProbeOptions(
        mode: isWait ? .waitForConnection : .present,
        waitSeconds: isWait ? live.waitSeconds : 0,
        captureSeconds: live.captureSeconds,
        maximumCompletions: 20_000,
        stream: false,
        continuous: false,
        service: false,
        resetPresent: false,
        waitForever: false,
        recoverPresent: false
    ))
    probe.start()
    dispatchMain()
    #else
    print("live mode \(command) wait=\(live.waitSeconds)s capture=\(live.captureSeconds)s requires macOS with IOUSBHost; use selftest or decode here")
    exit(1)
    #endif
case "stream":
    guard let streamArguments = parseStreamArguments(commandArguments.dropFirst()) else {
        print(usageText)
        exit(1)
    }
    #if canImport(IOUSBHost)
    probeLogDescriptor = STDERR_FILENO
    let streamMode: ProbeMode
    switch streamArguments.launch {
    case .present:
        streamMode = .present
    case .wait:
        streamMode = .waitForConnection
    case .rearm:
        streamMode = .rearm
    }
    let probe = UsbGestureProbe(options: ProbeOptions(
        mode: streamMode,
        waitSeconds: streamArguments.isWait ? streamArguments.waitSeconds : 0,
        captureSeconds: streamArguments.seconds ?? 0,
        maximumCompletions: Int.max,
        stream: true,
        continuous: streamArguments.continuous,
        service: streamArguments.service,
        resetPresent: streamArguments.resetPresent,
        waitForever: streamArguments.waitForever,
        recoverPresent: streamArguments.recoverPresent
    ))
    probe.start()
    dispatchMain()
    #else
    print("stream mode requires macOS with IOUSBHost; use selftest or decode here")
    exit(1)
    #endif
default:
    print(usageText)
    exit(1)
}
