import Foundation
import Darwin

@main
struct ProbeRunnerQA {
    static func main() throws {
        if CommandLine.arguments.dropFirst().first == "live" {
            try FileHandle.standardOutput.write(contentsOf: Data("etat ar".utf8))
            usleep(40_000)
            try FileHandle.standardOutput.write(contentsOf: Data("me\netat actif\n".utf8))
            try FileHandle.standardError.write(contentsOf: Data("QA_PIPE_EARLY\n".utf8))
            usleep(2_000_000)
            try FileHandle.standardOutput.write(contentsOf: Data("etat restitution\nfin OK 0\n".utf8))
            return
        }
        let binary = URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL
        let root = binary.deletingLastPathComponent()
        let currentLog = root.appendingPathComponent("qa-\(getpid()).log")
        let paths = AppPaths(engine: binary, probe: root.appendingPathComponent("no-probe"), config: root.appendingPathComponent("no-config"), log: currentLog)
        let armed = DispatchSemaphore(value: 0)
        let active = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let begin = DispatchTime.now().uptimeNanoseconds
        let runner = ChildRunner(logURL: currentLog, callbacks: .init(line: { generation, event in
            guard generation == 7 else { exit(4) }
            print(event, "at", (DispatchTime.now().uptimeNanoseconds - begin) / 1_000_000, "ms")
            if event == .arme { armed.signal() }
            if event == .actif { active.signal() }
        }, exited: { generation, code in
            guard generation == 7 && code == 0 else { exit(5) }
            finished.signal()
        }, launchFailed: { _, message in print(message); exit(6) }))
        runner.start(kind: .reset, generation: 7, paths: paths)
        let deadline = DispatchTime.now() + .milliseconds(1100)
        let earlyArmed = armed.wait(timeout: deadline) == .success
        let earlyActive = active.wait(timeout: deadline) == .success
        usleep(120_000)
        let earlyLog = (try? String(contentsOf: currentLog, encoding: .utf8))?.contains("QA_PIPE_EARLY") == true
        let ended = finished.wait(timeout: .now() + .seconds(5)) == .success
        print("before EOF: armed", earlyArmed, "active", earlyActive, "stderr", earlyLog, "clean exit", ended)
        guard ended && earlyArmed && earlyActive && earlyLog else { exit(7) }
    }
}
