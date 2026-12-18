#if canImport(AppKit)
import AppKit
import CoreGraphics
import Darwin

// Application de barre des menus. Superviseur mince : elle ne touche jamais
// l'USB et ne poste aucun événement ; elle lance `amazon-gestures`, qui
// lance lui-même la sonde. Toute décision vient de SupervisorPolicy.swift.

// MARK: - Chemins

struct AppPaths: Sendable {
    let engine: URL
    let probe: URL
    let config: URL
    let log: URL

    static func current() -> AppPaths {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let helpers = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers", isDirectory: true)
        return AppPaths(
            engine: helpers.appendingPathComponent(ChildCommand.engineName),
            probe: helpers.appendingPathComponent(ChildCommand.probeName),
            config: home.appendingPathComponent("Library/Application Support/Gestes Pavé/config.toml"),
            log: home.appendingPathComponent("Library/Logs/Gestes Pavé/gestes-pave.log"))
    }
}

private func setCloseOnExec(_ fd: Int32) {
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
}

/// Gestionnaire vide plutôt que SIG_IGN : un signal ignoré serait hérité
/// par le moteur et la sonde à l'exec, un gestionnaire est remis à défaut.
/// Les DispatchSource de signal reçoivent quand même le signal.
private func installNoopSignalHandler(_ sig: Int32) {
    _ = signal(sig, { _ in })
}

// MARK: - Instance unique

private enum InstanceLock {
    case acquired(Int32)
    case busy
    case failed(String)

    static func acquire() -> InstanceLock {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/gestes-pave", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return .failed("dossier du verrou impossible à créer")
        }
        let path = dir.appendingPathComponent("app.lock").path
        let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return .failed("verrou impossible à ouvrir (errno \(errno))") }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            return .busy
        }
        return .acquired(fd)
    }
}

private func writeStderr(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

// MARK: - Journal plafonné (confiné à la file du ChildRunner)

final class LogFile {
    static let cap: UInt64 = 1_000_000
    private let url: URL
    private let rotated: URL
    private var handle: FileHandle?
    private var size: UInt64 = 0
    private let formatter = ISO8601DateFormatter()

    init(url: URL) {
        self.url = url
        self.rotated = url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + ".1")
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    }

    func write(_ line: String) {
        guard let clean = LogSanitizer.sanitize(line) else { return }
        let data = Data("\(formatter.string(from: Date())) \(clean)\n".utf8)
        if handle == nil { openFile() }
        if size + UInt64(data.count) > Self.cap { rotate() }
        guard let h = handle else { return }
        do {
            try h.write(contentsOf: data)
            size += UInt64(data.count)
        } catch {
            try? h.close()
            handle = nil
        }
    }

    private func openFile() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            _ = fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        setCloseOnExec(h.fileDescriptor)
        size = (try? h.seekToEnd()) ?? 0
        handle = h
    }

    private func rotate() {
        try? handle?.close()
        handle = nil
        let fm = FileManager.default
        try? fm.removeItem(at: rotated)
        try? fm.moveItem(at: url, to: rotated)
        openFile()
    }
}

// MARK: - Processus enfant

/// Boîte pour franchir une frontière @Sendable avec un objet confiné.
private struct Unchecked<T>: @unchecked Sendable {
    let value: T
}

/// Un enfant lancé. `finished` n'est lu et écrit que sur la file du runner.
final class ChildIO: @unchecked Sendable {
    let process: Process
    let stdin: FileHandle
    let stdout: FileHandle
    let stderr: FileHandle
    let group = DispatchGroup()
    let generation: Int
    var finished = false

    init(process: Process, stdin: FileHandle, stdout: FileHandle, stderr: FileHandle, generation: Int) {
        self.process = process
        self.stdin = stdin
        self.stdout = stdout
        self.stderr = stderr
        self.generation = generation
    }
}

/// Lance, alimente et arrête `amazon-gestures`. Tout état mutable est
/// confiné à `queue` (série) ; les rappels partent de cette file.
final class ChildRunner: @unchecked Sendable {
    struct Callbacks: Sendable {
        let line: @Sendable (Int, ChildEvent) -> Void
        let exited: @Sendable (Int, Int32?) -> Void
        let launchFailed: @Sendable (Int, String) -> Void
    }

    static let stopTimeout: Double = 30
    static let drainTimeout: Double = 5

    private let queue = DispatchQueue(label: "local.gestes-pave.child")
    private let logFile: LogFile
    private let callbacks: Callbacks
    private var current: ChildIO?

    init(logURL: URL, callbacks: Callbacks) {
        self.logFile = LogFile(url: logURL)
        self.callbacks = callbacks
    }

    func log(_ message: String) {
        queue.async { self.logFile.write("[app] " + message) }
    }

    func start(kind: LaunchKind, generation: Int, paths: AppPaths) {
        queue.async { self.startOnQueue(kind: kind, generation: generation, paths: paths) }
    }

    func stop(generation: Int) {
        queue.async { self.stopOnQueue(generation: generation) }
    }

    func send(_ command: String, generation: Int) {
        queue.async {
            guard let io = self.current, io.generation == generation, !io.finished else { return }
            do {
                try io.stdin.write(contentsOf: Data(command.utf8))
                self.logFile.write("[app] commande transmise : " + PolicyText.trim(command))
            } catch {
                self.logFile.write("[app] commande non transmise (moteur déjà arrêté ?)")
            }
        }
    }

    private func startOnQueue(kind: LaunchKind, generation: Int, paths: AppPaths) {
        guard current == nil else {
            logFile.write("[app] lancement refusé : un moteur tourne encore")
            callbacks.launchFailed(generation, "un moteur tourne encore")
            return
        }
        let process = Process()
        process.executableURL = paths.engine
        process.arguments = ChildCommand.arguments(kind: kind, probePath: paths.probe.path, configPath: paths.config.path)
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe
        // Les extrémités côté app ne doivent jamais être héritées : seule l'app
        // tient l'écriture du stdin de l'enfant, pour que sa mort donne EOF.
        setCloseOnExec(inPipe.fileHandleForWriting.fileDescriptor)
        setCloseOnExec(outPipe.fileHandleForReading.fileDescriptor)
        setCloseOnExec(errPipe.fileHandleForReading.fileDescriptor)

        let io = ChildIO(process: process, stdin: inPipe.fileHandleForWriting,
                         stdout: outPipe.fileHandleForReading, stderr: errPipe.fileHandleForReading,
                         generation: generation)
        io.group.enter() // fin du processus
        io.group.enter() // EOF stdout
        io.group.enter() // EOF stderr
        process.terminationHandler = { _ in
            io.group.leave()
            self.queue.asyncAfter(deadline: .now() + ChildRunner.drainTimeout) { self.finish(io) }
        }
        do {
            try process.run()
        } catch {
            logFile.write("[app] lancement impossible : \(error.localizedDescription)")
            callbacks.launchFailed(generation, "moteur introuvable ou non exécutable")
            return
        }
        current = io
        logFile.write("[app] moteur lancé (pid \(process.processIdentifier), service \(kind == .reset ? "reset" : "wait"))")

        pump(io.stdout, group: io.group) { line in
            self.queue.async {
                guard let event = ChildLineParser.parse(line) else { return }
                if case .fin(let verdict, let code) = event { self.logFile.write("[moteur] fin \(verdict) \(code)") }
                self.callbacks.line(io.generation, event)
            }
        }
        pump(io.stderr, group: io.group) { line in
            self.queue.async { self.logFile.write("[moteur] " + line) }
        }
        io.group.notify(queue: queue) { self.finish(io) }
    }

    /// Lecture bloquante ligne par ligne sur un fil d'arrière-plan.
    private func pump(_ handle: FileHandle, group: DispatchGroup, onLine: @escaping @Sendable (String) -> Void) {
        let box = Unchecked(value: (handle, group))
        DispatchQueue.global(qos: .utility).async {
            let (reader, readers) = box.value
            var buffer: [UInt8] = []
            var chunk = [UInt8](repeating: 0, count: 16_384)
            func emit() {
                if !buffer.isEmpty { onLine(String(decoding: buffer, as: UTF8.self)) }
                buffer.removeAll(keepingCapacity: true)
            }
            while true {
                let count = chunk.withUnsafeMutableBytes { bytes in
                    Darwin.read(reader.fileDescriptor, bytes.baseAddress, bytes.count)
                }
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                for byte in chunk.prefix(count) {
                    if byte == 0x0A { emit() } else if buffer.count < 4096 { buffer.append(byte) }
                }
            }
            emit()
            try? reader.close()
            readers.leave()
        }
    }

    private func stopOnQueue(generation: Int) {
        guard let io = current, io.generation == generation, !io.finished, io.process.isRunning else { return }
        logFile.write("[app] arrêt demandé : SIGTERM au moteur")
        io.process.terminate()
        let pid = io.process.processIdentifier
        queue.asyncAfter(deadline: .now() + ChildRunner.stopTimeout) {
            guard !io.finished, io.process.isRunning else { return }
            self.logFile.write("[app] moteur toujours présent après 30 s : SIGKILL (la sonde se restitue sur tube rompu)")
            _ = kill(pid, SIGKILL)
        }
    }

    private func finish(_ io: ChildIO) {
        guard !io.finished, !io.process.isRunning else { return }
        io.finished = true
        let code: Int32? = io.process.terminationReason == .uncaughtSignal ? nil : io.process.terminationStatus
        try? io.stdin.close()
        if current === io { current = nil }
        logFile.write("[app] fin du moteur : " + (code.map { "code \($0)" } ?? "signal \(io.process.terminationStatus)"))
        callbacks.exited(io.generation, code)
    }
}

// MARK: - Contrôleur

private func menuText(_ french: String, _ english: String) -> String {
    Locale.preferredLanguages.first?.hasPrefix("fr") == true ? french : english
}

private extension SupervisorState {
    var menuStatus: String {
        let english: String
        switch self {
        case .attente: english = "Waiting for the USB trackpad"
        case .reinitialisation: english = "Resetting the trackpad…"
        case .pret: english = "Ready — touch the trackpad"
        case .actif: english = "Active"
        case .pause: english = "Paused"
        case .permission: english = "Accessibility permission required"
        case .arret: english = "Stopped"
        case .echec(let reason):
            switch reason {
            case PolicyText.tooMany: english = "Too many reconnects. Click Retry."
            case PolicyText.alreadyRunning: english = "Another app instance is using the trackpad."
            case PolicyText.restore: english = "Release unconfirmed. Unplug the trackpad and reconnect."
            case PolicyText.resetRefused: english = "Device not recognized or multiple candidates found."
            case PolicyText.resetFailed: english = "macOS refused the USB reset."
            case PolicyText.notRepublished: english = "The trackpad did not reconnect after reset."
            case PolicyText.mouseOnly: english = "Mouse mode only. Trackpad returned to macOS."
            default: english = "Engine stopped. Check the local log, then retry."
            }
        }
        return menuText(statusLine, "Status: " + english)
    }
}

@MainActor
final class AppController: NSObject, NSApplicationDelegate {
    private var core = SupervisorCore()
    private var settings = AppSettings()
    private let paths = AppPaths.current()
    private var runner: ChildRunner!
    private var statusItem: NSStatusItem?
    private var statusLine: NSMenuItem!
    private var toggleItem: NSMenuItem!
    private var retryItem: NSMenuItem!
    private var cursorItems: [NSMenuItem] = []
    private var scrollItems: [NSMenuItem] = []
    private var signalSources: [DispatchSourceSignal] = []
    private var terminationPending = false
    private var terminationExpired = false

    override init() {
        super.init()
        runner = ChildRunner(logURL: paths.log, callbacks: ChildRunner.Callbacks(
            line: { gen, event in
                RunLoop.main.perform(inModes: [.common, .modalPanel]) {
                    MainActor.assumeIsolated { self.childLine(gen, event) }
                }
            },
            exited: { gen, code in
                RunLoop.main.perform(inModes: [.common, .modalPanel]) {
                    MainActor.assumeIsolated { self.childExited(gen, code) }
                }
            },
            launchFailed: { gen, message in
                RunLoop.main.perform(inModes: [.common, .modalPanel]) {
                    MainActor.assumeIsolated { self.childLaunchFailed(gen, message) }
                }
            }))
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        settings = loadSettings()
        buildStatusItem()
        installSignalHandlers()
        runner.log("démarrage de Gestes Pavé")
        launch(.reset, user: true)
    }

    // MARK: Réglages

    private func loadSettings() -> AppSettings {
        if let text = try? String(contentsOf: paths.config, encoding: .utf8) {
            return SettingsCodec.read(text)
        }
        let defaults = AppSettings()
        save(defaults)
        return defaults
    }

    private func save(_ s: AppSettings) {
        do {
            try FileManager.default.createDirectory(at: paths.config.deletingLastPathComponent(), withIntermediateDirectories: true)
            try SettingsCodec.write(s).write(to: paths.config, atomically: true, encoding: .utf8)
        } catch {
            runner.log("réglages non enregistrés : \(error.localizedDescription)")
        }
    }

    // MARK: Menu

    private func makeItem(_ title: String, _ action: Selector?, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func buildStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        let menu = NSMenu()
        menu.autoenablesItems = false

        statusLine = makeItem("", nil)
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())
        toggleItem = makeItem("", #selector(togglePause(_:)))
        menu.addItem(toggleItem)
        retryItem = makeItem(menuText("Réessayer", "Retry"), #selector(retry(_:)))
        menu.addItem(retryItem)
        menu.addItem(.separator())

        let cursorMenu = NSMenu()
        cursorMenu.autoenablesItems = false
        for (index, preset) in Presets.cursor.enumerated() {
            let mi = makeItem(presetLabel(preset, index: index), #selector(chooseCursor(_:)))
            mi.representedObject = preset.value
            cursorMenu.addItem(mi)
            cursorItems.append(mi)
        }
        let cursorRoot = makeItem(menuText("Sensibilité du curseur", "Pointer speed"), nil)
        cursorRoot.submenu = cursorMenu
        menu.addItem(cursorRoot)

        let scrollMenu = NSMenu()
        scrollMenu.autoenablesItems = false
        for (index, preset) in Presets.scroll.enumerated() {
            let mi = makeItem(presetLabel(preset, index: index), #selector(chooseScroll(_:)))
            mi.representedObject = preset.value
            scrollMenu.addItem(mi)
            scrollItems.append(mi)
        }
        let scrollRoot = makeItem(menuText("Sensibilité du défilement (appliquée à la reprise)", "Scroll speed (applied on resume)"), nil)
        scrollRoot.submenu = scrollMenu
        menu.addItem(scrollRoot)

        menu.addItem(.separator())
        menu.addItem(makeItem(menuText("Ouvrir les réglages d'Accessibilité…", "Open Accessibility Settings…"), #selector(openAccessibility(_:))))
        menu.addItem(.separator())
        menu.addItem(makeItem(menuText("Quitter Gestes Pavé", "Quit Gestes Pavé"), #selector(quit(_:)), key: "q"))

        item.menu = menu
        statusItem = item
        refresh()
    }

    private func presetLabel(_ preset: SensitivityPreset, index: Int) -> String {
        let levels = ["Very slow", "Slow", "Normal", "Fast", "Very fast"]
        let level = levels.indices.contains(index) ? levels[index] : "Custom"
        return "\(menuText(preset.title, level)) (\(Int(preset.value)))"
    }

    private func refresh() {
        let line = core.phase == .stopping ? menuText("État : Arrêt et restitution du pavé…", "Stopping and releasing the trackpad…") : core.state.menuStatus
        statusItem?.button?.title = core.phase == .stopping ? "✋…" : core.state.badge
        statusItem?.button?.toolTip = "Gestes Pavé — " + line
        statusLine?.title = line
        switch core.phase {
        case .running:
            toggleItem?.title = menuText("Mettre en pause", "Pause")
            toggleItem?.isEnabled = true
        case .stopping:
            toggleItem?.title = menuText("Reprendre", "Resume")
            toggleItem?.isEnabled = false
        case .idle:
            toggleItem?.title = menuText("Reprendre", "Resume")
            toggleItem?.isEnabled = !core.quitting
        }
        retryItem?.isEnabled = core.phase == .idle && !core.quitting && core.state.allowsRetry
        for mi in cursorItems {
            let v = mi.representedObject as? Double ?? -1
            mi.state = abs(v - settings.cursor) < 0.05 ? .on : .off
        }
        for mi in scrollItems {
            let v = mi.representedObject as? Double ?? -1
            mi.state = abs(v - settings.scroll) < 0.05 ? .on : .off
        }
    }

    // MARK: Actions

    @objc private func togglePause(_ sender: Any?) {
        switch core.phase {
        case .running:
            if let gen = core.requestStop(quit: false) {
                runner.log("pause demandée")
                runner.stop(generation: gen)
            }
        case .stopping:
            break
        case .idle:
            launch(.reset, user: true)
        }
        refresh()
    }

    @objc private func retry(_ sender: Any?) {
        if core.phase == .idle { launch(.reset, user: true) }
        refresh()
    }

    @objc private func chooseCursor(_ sender: NSMenuItem) {
        guard let v = sender.representedObject as? Double else { return }
        settings.cursor = SettingsCodec.clamp(v, default: SettingsCodec.defaultCursor)
        save(settings)
        if core.phase == .running {
            runner.send(Presets.cursorCommand(settings.cursor), generation: core.generation)
        }
        refresh()
    }

    @objc private func chooseScroll(_ sender: NSMenuItem) {
        guard let v = sender.representedObject as? Double else { return }
        settings.scroll = SettingsCodec.clamp(v, default: SettingsCodec.defaultScroll)
        save(settings)
        refresh()
    }

    @objc private func openAccessibility(_ sender: Any?) {
        // Ouvre seulement les réglages ; aucune demande ni contournement.
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func quit(_ sender: Any?) {
        guard !core.quitting else { return }
        beginTermination()
        if core.phase == .idle { finishTermination() }
    }

    // MARK: Cycle de vie de l'enfant

    private func launch(_ kind: LaunchKind, user: Bool) {
        // Vérifiée avant CHAQUE lancement, sans invite (jamais CGRequestPostEventAccess).
        let granted = CGPreflightPostEventAccess()
        guard let gen = core.requestLaunch(kind, accessGranted: granted, userInitiated: user) else {
            if !granted { runner.log("autorisation d'Accessibilité absente : rien n'est lancé") }
            refresh()
            return
        }
        startChild(LaunchOrder(kind: kind, generation: gen))
        refresh()
    }

    private func startChild(_ order: LaunchOrder) {
        if !FileManager.default.fileExists(atPath: paths.config.path) { save(settings) }
        runner.start(kind: order.kind, generation: order.generation, paths: paths)
    }

    private func childLine(_ gen: Int, _ event: ChildEvent) {
        core.handle(event, generation: gen)
        refresh()
    }

    private func childExited(_ gen: Int, _ code: Int32?) {
        let granted = CGPreflightPostEventAccess()
        let order = core.childExited(generation: gen, code: code, accessGranted: granted)
        runner.log(core.state.statusLine + (order != nil ? " ; relance automatique (attente du branchement)" : ""))
        if let order { startChild(order) }
        refresh()
        if core.quitting && core.phase == .idle { finishTermination() }
    }

    private func childLaunchFailed(_ gen: Int, _ message: String) {
        core.launchFailed(generation: gen, message: message)
        refresh()
        if core.quitting && core.phase == .idle { finishTermination() }
    }

    // MARK: Arrêt de l'application

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        beginTermination()
        if core.phase == .idle || terminationExpired { return .terminateNow }
        terminationPending = true
        return .terminateLater
    }

    private func beginTermination() {
        guard !core.quitting else { return }
        if let gen = core.requestStop(quit: true) {
            runner.log("fermeture : arrêt du moteur")
            runner.stop(generation: gen)
        }
        guard core.phase != .idle else { return }
        refresh()
        // Filet de sécurité : SIGKILL du moteur à 30 s + 5 s de vidange ; au-delà
        // l'app quitte quand même et le moteur s'arrête sur EOF de son stdin.
        let watchdog = Timer(timeInterval: 45, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.core.quitting else { return }
                self.terminationExpired = true
                self.runner.log("fermeture forcée après 45 s")
                self.finishTermination()
            }
        }
        RunLoop.main.add(watchdog, forMode: .common)
        RunLoop.main.add(watchdog, forMode: .modalPanel)
    }

    private func finishTermination() {
        if terminationPending {
            terminationPending = false
            NSApp.reply(toApplicationShouldTerminate: true)
        } else {
            NSApp.terminate(nil)
        }
    }

    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            installNoopSignalHandler(sig)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.quit(nil) }
            }
            source.resume()
            signalSources.append(source)
        }
    }
}

// MARK: - Point d'entrée

@MainActor
func runGestesPaveApp() {
    let lockFD: Int32
    switch InstanceLock.acquire() {
    case .acquired(let fd):
        lockFD = fd
    case .busy:
        writeStderr("Gestes Pavé est déjà lancé ; cette instance s'arrête.")
        exit(0)
    case .failed(let why):
        writeStderr("Gestes Pavé : \(why) ; arrêt par prudence.")
        exit(1)
    }
    installNoopSignalHandler(SIGPIPE) // écriture vers un moteur mort : EPIPE, pas de mort de l'app
    let app = NSApplication.shared
    let controller = AppController()
    app.delegate = controller
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(controller) {
        app.run()
    }
    close(lockFD)
    exit(0)
}
#endif
