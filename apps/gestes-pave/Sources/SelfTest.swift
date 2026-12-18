// `gestes-pave --selftest` : vérifications hors ligne de la logique pure.
// Aucun matériel, aucun réseau, aucun processus lancé.

enum SelfTest {
    static func run() -> Int32 {
        var failures = 0
        func check(_ name: String, _ ok: Bool) {
            print("\(ok ? "PASS" : "FAIL") \(name)")
            if !ok { failures += 1 }
        }
        func decide(_ code: Int32?, stop: Bool = false, quit: Bool = false, active: Bool = false) -> ExitDecision {
            var p = RelaunchPolicy()
            return p.decide(exitCode: code, stopRequestedByUser: stop, quitting: quit, reachedActive: active, launch: .reset)
        }

        // Correspondance de chaque code de sortie.
        let expected: [(Int32?, ExitDecision)] = [
            (20, ExitDecision(state: .attente(PolicyText.plug), relaunch: .wait)),
            (3, ExitDecision(state: .attente(PolicyText.plug), relaunch: .wait)),
            (10, ExitDecision(state: .permission, relaunch: nil)),
            (11, ExitDecision(state: .echec(PolicyText.alreadyRunning), relaunch: nil)),
            (4, ExitDecision(state: .echec(PolicyText.restore), relaunch: nil)),
            (nil, ExitDecision(state: .echec(PolicyText.restore), relaunch: nil)),
            (21, ExitDecision(state: .echec(PolicyText.resetRefused), relaunch: nil)),
            (22, ExitDecision(state: .echec(PolicyText.resetFailed), relaunch: nil)),
            (23, ExitDecision(state: .echec(PolicyText.notRepublished), relaunch: nil)),
            (7, ExitDecision(state: .echec(PolicyText.mouseOnly), relaunch: nil)),
            (0, ExitDecision(state: .echec("Arrêt inattendu (code 0)"), relaunch: nil)),
            (2, ExitDecision(state: .echec("Arrêt inattendu (code 2)"), relaunch: nil)),
            (8, ExitDecision(state: .echec("Arrêt inattendu (code 8)"), relaunch: nil)),
            (99, ExitDecision(state: .echec("Arrêt inattendu (code 99)"), relaunch: nil)),
        ]
        for (code, want) in expected {
            check("code \(code.map { String($0) } ?? "signal") -> \(want.state.statusLine)", decide(code) == want)
        }

        // Aucune relance après un échec ou une restitution.
        var noRelaunch = true
        let failureCodes: [Int32] = [0, 2, 4, 7, 8, 10, 11, 21, 22, 23, 1, 5, 99, -1]
        for code in failureCodes {
            if decide(code).relaunch != nil { noRelaunch = false }
        }
        check("aucune relance hors 3/20", noRelaunch && decide(nil).relaunch == nil)

        // Borne des relances : 3 puis échec ; remise à zéro par actif ou par l'utilisateur.
        var p = RelaunchPolicy()
        var relaunches = 0
        for _ in 0..<3 {
            let d = p.decide(exitCode: 20, stopRequestedByUser: false, quitting: false, reachedActive: false, launch: .wait)
            if d.relaunch == .wait { relaunches += 1 }
        }
        let fourth = p.decide(exitCode: 3, stopRequestedByUser: false, quitting: false, reachedActive: false, launch: .wait)
        check("3 relances automatiques permises", relaunches == 3)
        check("4e relance refusée -> échec", fourth == ExitDecision(state: .echec(PolicyText.tooMany), relaunch: nil))
        let afterActive = p.decide(exitCode: 20, stopRequestedByUser: false, quitting: false, reachedActive: true, launch: .wait)
        check("compteur remis à zéro par actif", afterActive.relaunch == .wait && p.consecutive == 1)
        p.userAction()
        check("compteur remis à zéro par l'utilisateur", p.consecutive == 0)

        // Arrêt demandé.
        check("pause utilisateur -> pause", decide(0, stop: true) == ExitDecision(state: .pause, relaunch: nil))
        check("pause utilisateur pendant débranchement -> pas de relance", decide(20, stop: true).relaunch == nil)
        check("pause utilisateur, restitution non confirmée -> échec", decide(4, stop: true).state == .echec(PolicyText.restore))
        check("quitter -> arrêt sans relance", decide(20, stop: true, quit: true) == ExitDecision(state: .arret, relaunch: nil))

        // Analyse des lignes.
        let lines: [(String, ChildEvent?)] = [
            ("etat attente", .attente), ("etat reinitialisation", .reinitialisation), ("etat arme", .arme),
            ("etat actif", .actif), ("etat restitution", .restitution), ("etat permission", .permission),
            ("  etat actif\r", .actif), ("fin GESTURES_DONE 0", .fin("GESTURES_DONE", 0)),
            ("fin RESTORE_UNVERIFIED 4", .fin("RESTORE_UNVERIFIED", 4)), ("fin STREAM_DONE+RESTORE_UNVERIFIED 4", .fin("STREAM_DONE+RESTORE_UNVERIFIED", 4)),
            ("", nil), ("   ", nil), ("etat", nil), ("etat inconnu", nil), ("etat actif en trop", nil),
            ("fin minuscule 0", nil), ("fin DONE", nil), ("fin DONE x", nil), ("fin DONE 99999999999", nil),
            ("ETAT ACTIF", nil), ("0a1b2c3d4e5f", nil), ("\u{0}\u{1}é£", nil), ("bonjour", nil),
        ]
        for (line, want) in lines {
            check("ligne \"\(line.filter { $0.isASCII && !$0.isWhitespace || $0 == " " })\"", ChildLineParser.parse(line) == want)
        }

        // Réglages : écriture, relecture, bornes.
        let defaultsText = "[cursor]\nsensitivity = 25.0\n\n[scroll]\nsensitivity = 20.0\n"
        check("écriture des réglages par défaut", SettingsCodec.write(AppSettings()) == defaultsText)
        let custom = AppSettings(cursor: 32, scroll: 26)
        check("aller-retour des réglages", SettingsCodec.read(SettingsCodec.write(custom)) == custom)
        check("lecture vide -> défauts", SettingsCodec.read("") == AppSettings())
        check("lecture texte quelconque -> défauts", SettingsCodec.read("n'importe quoi\n[[x]\n=\n") == AppSettings())
        check("borne haute", SettingsCodec.read("[cursor]\nsensitivity = 500\n").cursor == 80)
        check("borne basse", SettingsCodec.read("[scroll]\nsensitivity = -3\n").scroll == 5)
        check("valeur non finie -> défaut", SettingsCodec.read("[cursor]\nsensitivity = nan\n").cursor == 25)
        check("entier, CRLF, commentaires, autres clés",
              SettingsCodec.read("# c\r\n[scroll]\r\nnatural = true\r\n[ cursor ] # x\r\nsensitivity=40 # y\r\n") == AppSettings(cursor: 40, scroll: 20))
        check("écriture bornée", SettingsCodec.write(AppSettings(cursor: 1000, scroll: .nan)) == "[cursor]\nsensitivity = 80.0\n\n[scroll]\nsensitivity = 20.0\n")
        check("commande curseur", Presets.cursorCommand(25) == "curseur 25.0\n" && Presets.cursorCommand(99) == "curseur 80.0\n")
        check("préréglages dans la plage", (Presets.cursor + Presets.scroll).allSatisfy { SettingsCodec.range.contains($0.value) })
        check("préréglages par défaut présents",
              Presets.cursor.contains { Presets.matches($0, 25) } && Presets.scroll.contains { Presets.matches($0, 20) })

        // Ligne de commande du moteur.
        check("arguments reset", ChildCommand.arguments(kind: .reset, probePath: "/P", configPath: "/C c.toml")
              == ["live", "--probe", "/P", "--service", "reset", "--wait-seconds", "18", "--config", "/C c.toml"])
        check("arguments wait", ChildCommand.arguments(kind: .wait, probePath: "/P", configPath: "/C")
              == ["live", "--probe", "/P", "--service", "wait", "--config", "/C"])

        // Superviseur : un seul lancement en attente à la fois.
        var core = SupervisorCore()
        let g1 = core.requestLaunch(.reset, accessGranted: true, userInitiated: true)
        check("premier lancement accepté", g1 == 1 && core.state == .reinitialisation)
        check("second lancement refusé pendant l'exécution", core.requestLaunch(.reset, accessGranted: true, userInitiated: true) == nil)
        core.handle(.arme, generation: 1)
        check("arme -> prêt", core.state == .pret)
        core.handle(.actif, generation: 0)
        check("événement périmé ignoré", core.state == .pret)
        let order = core.childExited(generation: 1, code: 20, accessGranted: true)
        check("débranchement -> une seule relance wait", order == LaunchOrder(kind: .wait, generation: 2) && core.phase == .running)
        check("pas de second lancement pendant la relance", core.requestLaunch(.reset, accessGranted: true, userInitiated: true) == nil)
        check("fin périmée ignorée", core.childExited(generation: 1, code: 20, accessGranted: true) == nil && core.generation == 2)
        let stopGen = core.requestStop(quit: false)
        check("pause -> arrêt de la génération courante", stopGen == 2 && core.phase == .stopping)
        check("pas de lancement pendant l'arrêt", core.requestLaunch(.reset, accessGranted: true, userInitiated: true) == nil)
        check("pas de second SIGTERM", core.requestStop(quit: false) == nil)
        check("fin après pause -> en pause, sans relance",
              core.childExited(generation: 2, code: 0, accessGranted: true) == nil && core.state == .pause && core.phase == .idle)
        check("autorisation absente -> permission, rien lancé",
              core.requestLaunch(.reset, accessGranted: false, userInitiated: true) == nil && core.state == .permission && core.phase == .idle)
        let g3 = core.requestLaunch(.reset, accessGranted: true, userInitiated: true)
        check("relance automatique sans autorisation -> permission",
              g3 != nil && core.childExited(generation: g3 ?? -1, code: 3, accessGranted: false) == nil && core.state == .permission)
        let g4 = core.requestLaunch(.reset, accessGranted: true, userInitiated: true) ?? -1
        check("échec -> aucune relance", core.childExited(generation: g4, code: 22, accessGranted: true) == nil
              && core.state == .echec(PolicyText.resetFailed))

        // Chaîne complète : 3 relances, puis échec ; actif remet le compteur à zéro.
        var chain = SupervisorCore()
        var gen = chain.requestLaunch(.reset, accessGranted: true, userInitiated: true) ?? -1
        var autoCount = 0
        while let next = chain.childExited(generation: gen, code: 20, accessGranted: true) {
            autoCount += 1
            gen = next.generation
            if autoCount > 10 { break }
        }
        check("chaîne : 3 relances puis échec", autoCount == 3 && chain.state == .echec(PolicyText.tooMany))
        gen = chain.requestLaunch(.reset, accessGranted: true, userInitiated: true) ?? -1
        chain.handle(.actif, generation: gen)
        check("chaîne : actif", chain.state == .actif && chain.reachedActive)
        let afterContact = chain.childExited(generation: gen, code: 20, accessGranted: true)
        check("chaîne : relance après contact", afterContact?.kind == .wait && chain.policy.consecutive == 1)

        // Quitter : aucune relance, état arrêt, plus aucun lancement.
        var q = SupervisorCore()
        let qg = q.requestLaunch(.reset, accessGranted: true, userInitiated: true) ?? -1
        check("quitter signale l'enfant", q.requestStop(quit: true) == qg)
        check("quitter -> arrêt sans relance", q.childExited(generation: qg, code: 20, accessGranted: true) == nil && q.state == .arret)
        check("aucun lancement après quitter", q.requestLaunch(.reset, accessGranted: true, userInitiated: true) == nil)
        var lf = SupervisorCore()
        let lg = lf.requestLaunch(.wait, accessGranted: true, userInitiated: false) ?? -1
        lf.launchFailed(generation: lg, message: "introuvable")
        check("lancement impossible -> échec, idle", lf.phase == .idle && lf.state == .echec("Lancement impossible : introuvable"))

        // Journal.
        check("journal : rapport brut écarté", LogSanitizer.sanitize("04 01 0a 1b 2c 3d 4e 5f 60 71 82 93") == nil)
        check("journal : préfixe du moteur", LogSanitizer.sanitize("[moteur] 04010a1b2c3d4e5f60718293") == nil)
        check("journal : identifiant masqué", LogSanitizer.sanitize("[moteur] registryID=42") == nil)
        check("journal : geste individuel masqué", LogSanitizer.sanitize("[moteur] shortcut ctrl+right") == nil)
        check("journal : ligne humaine gardée", LogSanitizer.sanitize("  pavé prêt \n") == "pavé prêt")
        check("journal : ligne vide écartée", LogSanitizer.sanitize("   ") == nil)
        check("journal : ligne longue tronquée",
              LogSanitizer.sanitize(String(repeating: "x", count: 1000))?.count == LogSanitizer.maxLength + 1)
        check("journal : caractères de contrôle neutralisés", LogSanitizer.sanitize("a\u{7}b") == "a?b")

        // Textes d'état.
        let states: [SupervisorState] = [.attente(""), .reinitialisation, .pret, .actif, .pause, .echec("x"), .permission, .arret]
        check("libellés et badges", states.allSatisfy { $0.statusLine.hasPrefix("État : ") && $0.badge.hasPrefix("✋") })
        check("Réessayer seulement en échec/permission", states.filter { $0.allowsRetry } == [.echec("x"), .permission])

        print("failures=\(failures)")
        return failures == 0 ? 0 : 1
    }
}
