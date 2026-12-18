// Logique pure de Gestes Pavé : aucun import, ni Foundation ni AppKit.
// Tout ce qui décide (états, relances, analyse des lignes du moteur,
// réglages TOML, assainissement du journal) vit ici et est vérifié hors
// ligne par `gestes-pave --selftest`.

// MARK: - Textes

enum PolicyText {
    static let plug = "Branchez le pavé"
    static let tooMany = "Trop de reconnexions sans contact ; cliquez sur Réessayer"
    static let permission = "Autorisation d'Accessibilité nécessaire"
    static let alreadyRunning = "Une autre instance du compagnon tient déjà le pavé"
    static let restore = "Restitution non confirmée : débranchez puis rebranchez le pavé"
    static let resetRefused = "Pavé non reconnu ou ambigu : rien n'a été modifié"
    static let resetFailed = "Réinitialisation du pavé refusée par macOS"
    static let notRepublished = "Le pavé n'est pas réapparu après la réinitialisation"
    static let mouseOnly = "Le pavé est repassé en mode souris ; il a été rendu à macOS"
    static func unexpected(_ code: Int32) -> String { "Arrêt inattendu (code \(code))" }

    static func trim(_ s: String) -> String {
        var sub = Substring(s)
        while let f = sub.first, f.isWhitespace { sub.removeFirst() }
        while let l = sub.last, l.isWhitespace { sub.removeLast() }
        return String(sub)
    }
}

// MARK: - États

enum LaunchKind: Equatable, Sendable {
    /// `--service reset --wait-seconds 18` : démarrage, Reprendre, Réessayer.
    case reset
    /// `--service wait` : attente d'un branchement physique, seulement
    /// après DEVICE_GONE (20) ou ABSENT (3).
    case wait
}

enum SupervisorState: Equatable, Sendable {
    case attente(String)
    case reinitialisation
    case pret
    case actif
    case pause
    case echec(String)
    case permission
    case arret

    var statusLine: String {
        switch self {
        case .attente(let m): return m.isEmpty ? "État : En attente du pavé…" : "État : En attente du pavé… (\(m))"
        case .reinitialisation: return "État : Réinitialisation du pavé…"
        case .pret: return "État : Prêt : touchez le pavé"
        case .actif: return "État : Actif"
        case .pause: return "État : En pause"
        case .echec(let m): return "État : Échec : \(m)"
        case .permission: return "État : \(PolicyText.permission)"
        case .arret: return "État : Arrêt"
        }
    }

    var badge: String {
        switch self {
        case .attente, .reinitialisation: return "✋…"
        case .pret, .actif: return "✋"
        case .pause, .arret: return "✋⏸"
        case .echec, .permission: return "✋!"
        }
    }

    var allowsRetry: Bool {
        switch self {
        case .echec, .permission: return true
        default: return false
        }
    }
}

// MARK: - Codes de sortie du moteur

enum ChildExit {
    static let done: Int32 = 0
    static let inconclusive: Int32 = 2
    static let absent: Int32 = 3
    static let restoreUnverified: Int32 = 4
    static let mouseOnly: Int32 = 7
    static let noContact: Int32 = 8
    static let postAccessMissing: Int32 = 10
    static let alreadyRunning: Int32 = 11
    static let deviceGone: Int32 = 20
    static let resetRefused: Int32 = 21
    static let resetFailed: Int32 = 22
    static let resetNotRepublished: Int32 = 23
}

struct ExitDecision: Equatable, Sendable {
    var state: SupervisorState
    var relaunch: LaunchKind?
}

/// Politique de relance : la seule relance automatique est `.wait` après
/// un débranchement (20) ou une absence (3), au plus 3 fois de suite sans
/// qu'une exécution atteigne `actif`.
struct RelaunchPolicy: Equatable, Sendable {
    static let maxConsecutive = 3
    private(set) var consecutive = 0

    mutating func userAction() { consecutive = 0 }

    /// `exitCode == nil` : moteur tué par un signal (traité comme 4).
    /// `launch` est conservé pour la trace ; il ne change pas la décision.
    mutating func decide(exitCode: Int32?, stopRequestedByUser: Bool, quitting: Bool,
                         reachedActive: Bool, launch: LaunchKind) -> ExitDecision {
        if reachedActive { consecutive = 0 }
        if quitting { return ExitDecision(state: .arret, relaunch: nil) }
        guard let code = exitCode else { return ExitDecision(state: .echec(PolicyText.restore), relaunch: nil) }
        if stopRequestedByUser {
            // Une restitution non confirmée reste signalée même après une pause.
            if code == ChildExit.restoreUnverified { return ExitDecision(state: .echec(PolicyText.restore), relaunch: nil) }
            return ExitDecision(state: .pause, relaunch: nil)
        }
        switch code {
        case ChildExit.deviceGone, ChildExit.absent:
            if consecutive >= Self.maxConsecutive { return ExitDecision(state: .echec(PolicyText.tooMany), relaunch: nil) }
            consecutive += 1
            return ExitDecision(state: .attente(PolicyText.plug), relaunch: .wait)
        case ChildExit.postAccessMissing: return ExitDecision(state: .permission, relaunch: nil)
        case ChildExit.alreadyRunning: return ExitDecision(state: .echec(PolicyText.alreadyRunning), relaunch: nil)
        case ChildExit.restoreUnverified: return ExitDecision(state: .echec(PolicyText.restore), relaunch: nil)
        case ChildExit.resetRefused: return ExitDecision(state: .echec(PolicyText.resetRefused), relaunch: nil)
        case ChildExit.resetFailed: return ExitDecision(state: .echec(PolicyText.resetFailed), relaunch: nil)
        case ChildExit.resetNotRepublished: return ExitDecision(state: .echec(PolicyText.notRepublished), relaunch: nil)
        case ChildExit.mouseOnly: return ExitDecision(state: .echec(PolicyText.mouseOnly), relaunch: nil)
        default: return ExitDecision(state: .echec(PolicyText.unexpected(code)), relaunch: nil)
        }
    }
}

// MARK: - Lignes machine du moteur (stdout)

enum ChildEvent: Equatable, Sendable {
    case attente, reinitialisation, arme, actif, restitution, permission
    case fin(String, Int32)
}

enum ChildLineParser {
    /// Ligne inconnue, vide ou malformée : `nil` (ignorée).
    static func parse(_ raw: String) -> ChildEvent? {
        let tokens = raw.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let head = tokens.first else { return nil }
        switch head {
        case "etat":
            guard tokens.count == 2 else { return nil }
            switch tokens[1] {
            case "attente": return .attente
            case "reinitialisation": return .reinitialisation
            case "arme": return .arme
            case "actif": return .actif
            case "restitution": return .restitution
            case "permission": return .permission
            default: return nil
            }
        case "fin":
            guard tokens.count == 3, isVerdict(tokens[1]), let code = Int32(tokens[2]) else { return nil }
            return .fin(tokens[1], code)
        default:
            return nil
        }
    }

    static func isVerdict(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 48 && s.allSatisfy { $0.isASCII && ($0.isUppercase || $0.isNumber || $0 == "_" || $0 == "+") }
    }
}

// MARK: - Superviseur (machine d'états pure)

enum ChildPhase: Equatable, Sendable { case idle, running, stopping }

struct LaunchOrder: Equatable, Sendable {
    let kind: LaunchKind
    let generation: Int
}

/// Un seul enfant à la fois : tout lancement est refusé tant que la phase
/// n'est pas `idle`. Chaque lancement reçoit une génération ; les
/// événements d'une génération périmée sont ignorés.
struct SupervisorCore: Sendable {
    private(set) var state: SupervisorState = .arret
    private(set) var phase: ChildPhase = .idle
    private(set) var generation = 0
    private(set) var launchKind: LaunchKind = .reset
    private(set) var reachedActive = false
    private(set) var stopRequested = false
    private(set) var quitting = false
    private(set) var lastVerdict: String?
    private(set) var policy = RelaunchPolicy()

    /// Renvoie la génération à lancer, ou `nil` si le lancement est refusé
    /// (enfant présent, arrêt de l'app, ou autorisation absente → `permission`).
    mutating func requestLaunch(_ kind: LaunchKind, accessGranted: Bool, userInitiated: Bool) -> Int? {
        guard !quitting, phase == .idle else { return nil }
        if userInitiated { policy.userAction() }
        guard accessGranted else {
            state = .permission
            return nil
        }
        generation += 1
        phase = .running
        launchKind = kind
        reachedActive = false
        stopRequested = false
        lastVerdict = nil
        state = kind == .reset ? .reinitialisation : .attente(PolicyText.plug)
        return generation
    }

    mutating func launchFailed(generation gen: Int, message: String) {
        guard gen == generation, phase != .idle else { return }
        phase = .idle
        state = quitting ? .arret : .echec("Lancement impossible : \(message)")
    }

    mutating func handle(_ event: ChildEvent, generation gen: Int) {
        guard gen == generation, phase != .idle else { return }
        if case .fin(let verdict, _) = event {
            lastVerdict = verdict
            return
        }
        guard phase == .running else { return } // pendant l'arrêt, l'état affiché ne bouge plus
        switch event {
        case .attente:
            if case .attente = state {} else { state = .attente("") }
        case .reinitialisation: state = .reinitialisation
        case .arme: state = .pret
        case .actif:
            state = .actif
            reachedActive = true
        case .restitution, .fin: break
        case .permission: state = .permission
        }
    }

    /// Renvoie la génération à arrêter (SIGTERM), ou `nil` s'il n'y a rien à signaler.
    mutating func requestStop(quit: Bool) -> Int? {
        if quit { quitting = true }
        switch phase {
        case .running:
            phase = .stopping
            stopRequested = true
            return generation
        case .stopping:
            return nil
        case .idle:
            if quit { state = .arret }
            return nil
        }
    }

    /// Fin de l'enfant. Renvoie au plus UN ordre de lancement automatique.
    mutating func childExited(generation gen: Int, code: Int32?, accessGranted: Bool) -> LaunchOrder? {
        guard gen == generation, phase != .idle else { return nil }
        let decision = policy.decide(exitCode: code, stopRequestedByUser: stopRequested, quitting: quitting,
                                     reachedActive: reachedActive, launch: launchKind)
        phase = .idle
        state = decision.state
        guard let kind = decision.relaunch,
              let next = requestLaunch(kind, accessGranted: accessGranted, userInitiated: false) else { return nil }
        return LaunchOrder(kind: kind, generation: next)
    }
}

// MARK: - Ligne de commande du moteur

enum ChildCommand {
    static let engineName = "amazon-gestures"
    static let probeName = "apple-gestures-usb-probe"

    static func arguments(kind: LaunchKind, probePath: String, configPath: String) -> [String] {
        var args = ["live", "--probe", probePath, "--service"]
        switch kind {
        case .reset: args += ["reset", "--wait-seconds", "18"]
        case .wait: args += ["wait"]
        }
        return args + ["--config", configPath]
    }
}

// MARK: - Réglages (config.toml de l'app)

struct AppSettings: Equatable, Sendable {
    var cursor: Double = SettingsCodec.defaultCursor
    var scroll: Double = SettingsCodec.defaultScroll
}

enum SettingsCodec {
    static let defaultCursor = 25.0
    static let defaultScroll = 20.0
    static let range: ClosedRange<Double> = 5.0...80.0

    /// Borne à 5…80, arrondit au dixième ; valeur non finie → défaut.
    static func clamp(_ v: Double, default d: Double) -> Double {
        guard v.isFinite else { return d }
        let c = Swift.min(Swift.max(v, range.lowerBound), range.upperBound)
        return (c * 10).rounded() / 10
    }

    static func format(_ v: Double) -> String { String(v) }

    /// Le fichier appartient à l'app : seules ces deux clés y sont écrites.
    static func write(_ s: AppSettings) -> String {
        let c = format(clamp(s.cursor, default: defaultCursor))
        let r = format(clamp(s.scroll, default: defaultScroll))
        return "[cursor]\nsensitivity = \(c)\n\n[scroll]\nsensitivity = \(r)\n"
    }

    /// Lecture tolérante : clé absente, valeur illisible ou texte quelconque → défaut.
    static func read(_ text: String) -> AppSettings {
        var out = AppSettings()
        var section = ""
        for raw in text.split(whereSeparator: { $0.isNewline }) {
            var line = String(raw)
            if let hash = line.firstIndex(of: "#") { line = String(line[..<hash]) }
            line = PolicyText.trim(line)
            if line.isEmpty { continue }
            if line.hasPrefix("[") {
                section = PolicyText.trim(String(line.dropFirst().prefix { $0 != "]" }))
                continue
            }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = PolicyText.trim(String(line[..<eq]))
            let value = PolicyText.trim(String(line[line.index(after: eq)...]))
            guard key == "sensitivity", let v = Double(value) else { continue }
            if section == "cursor" { out.cursor = clamp(v, default: defaultCursor) }
            if section == "scroll" { out.scroll = clamp(v, default: defaultScroll) }
        }
        return out
    }
}

struct SensitivityPreset: Equatable, Sendable {
    let title: String
    let value: Double
}

enum Presets {
    static let cursor: [SensitivityPreset] = [
        SensitivityPreset(title: "Très lente", value: 15),
        SensitivityPreset(title: "Lente", value: 20),
        SensitivityPreset(title: "Normale", value: 25),
        SensitivityPreset(title: "Rapide", value: 32),
        SensitivityPreset(title: "Très rapide", value: 40),
    ]
    static let scroll: [SensitivityPreset] = [
        SensitivityPreset(title: "Très lent", value: 12),
        SensitivityPreset(title: "Lent", value: 16),
        SensitivityPreset(title: "Normal", value: 20),
        SensitivityPreset(title: "Rapide", value: 26),
        SensitivityPreset(title: "Très rapide", value: 32),
    ]

    static func matches(_ preset: SensitivityPreset, _ value: Double) -> Bool {
        abs(preset.value - value) < 0.05
    }

    /// Commande stdin appliquée à chaud par le moteur.
    static func cursorCommand(_ v: Double) -> String {
        "curseur \(SettingsCodec.format(SettingsCodec.clamp(v, default: SettingsCodec.defaultCursor)))\n"
    }
}

// MARK: - Journal

enum LogSanitizer {
    static let maxLength = 400

    /// Ligne vide ou ressemblant à un rapport brut (longue suite hexadécimale) → `nil`.
    static func sanitize(_ line: String) -> String? {
        let t = PolicyText.trim(line)
        guard !t.isEmpty else { return nil }
        let lower = t.lowercased()
        let privateFields = ["registryid=", "locationid=", "location=", "hex=[", "shortcut ctrl+", "/users/", "contacts=["]
        guard !privateFields.contains(where: { lower.contains($0) }) else { return nil }
        let payload = t.hasPrefix("[moteur] ") ? String(t.dropFirst(9)) : t
        let compact = payload.filter { !$0.isWhitespace }
        if compact.count >= 16 && compact.allSatisfy({ $0.isHexDigit }) { return nil }
        let printable = String(t.map { (c: Character) -> Character in
            if let a = c.asciiValue, a < 32 { return "?" }
            return c
        })
        return printable.count > maxLength ? String(printable.prefix(maxLength)) + "…" : printable
    }
}
