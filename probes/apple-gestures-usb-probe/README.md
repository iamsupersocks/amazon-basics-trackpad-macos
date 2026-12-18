# apple-gestures-usb-probe

Cette sonde Swift distingue deux flux du pavé USB Amazon Basics de Telink `248a:8278` (révision `0105`) : les déplacements d’une souris et les positions individuelles des doigts (Precision Touchpad, rapport 4). Son mode `stream` alimente le moteur Rust `amazon-gestures` de [Gestes Pavé](../../README.fr.md). Le [carnet d’essais](../../bench/README.md) explique pourquoi le moment de la prise USB compte autant que le décodage.

**Pour tester sans toucher au matériel, utilise `selftest` et `decode`.** Les autres modes sont expérimentaux et peuvent prendre le contrôle exclusif du pavé. Quitte l’app et les autres compagnons avant un essai réel. Garde un autre pointeur disponible. Ne lance pas la sonde avec `sudo`. Elle n’installe ni extension noyau ni service. Les modes de diagnostic `present` et `wait` affichent des rapports bruts et des identifiants locaux ; le flux `stream` contient les positions des doigts. Ne publie pas ces sorties.

## Fichiers

| Fichier | Rôle |
| --- | --- |
| `Sources/ReportDecoder.swift` | Décodage strict souris 4 octets et PTP id 4 de 30 octets (Swift pur, sans Foundation) |
| `Sources/OfflineModes.swift` | Modes hors matériel `selftest` et `decode` |
| `Sources/StreamGate.swift` | Décision du mode flux entre lectures armées, premier contact, souris seule et silence ; retour en mode souris après contact du mode service (Swift pur) |
| `Sources/StreamArguments.swift` | Arguments du mode `stream`, dont `rearm` borné et `wait --service` avec reprise facultative (Swift pur) |
| `Sources/RearmPlan.swift` | Règles de la reprise à chaud : préconditions, état déconfiguré, absence de pilote HID, ordre des étapes (Swift pur) |
| `Sources/ResetPlan.swift` | Règles du mode service : identité stricte de la cible du reset, choix parmi les appareils présents, reconnaissance de la cible republiée (Swift pur) |
| `Sources/UsbProbe.swift` | Mode réel IOUSBHost, compilé seulement si `canImport(IOUSBHost)` |
| `Sources/main.swift` | Arguments et codes de sortie |
| `vectors/valid.hex`, `vectors/malformed.hex` | Séries de rapports hex pour `decode` |

## Compilation

macOS 27, Apple Silicon, Swift 6.4 :

```sh
cd probes/apple-gestures-usb-probe
swiftc -swift-version 6 -O -framework IOKit -framework IOUSBHost -framework CoreGraphics -o apple-gestures-usb-probe Sources/*.swift
```

Toute toolchain Swift 6 sans IOUSBHost (Linux par exemple) compile seulement les modes hors matériel :

```sh
swiftc -swift-version 6 -O -o apple-gestures-usb-probe Sources/*.swift
```

## Mode hors matériel

```sh
./apple-gestures-usb-probe selftest
./apple-gestures-usb-probe decode < vectors/valid.hex
./apple-gestures-usb-probe decode < vectors/malformed.hex
```

Résultats attendus :

- `selftest` : uniquement des `PASS`, puis `failures=0`, code 0. Le vecteur public donne quatre contacts actifs id0..3 : (1092,369) (1025,658) (1206,847) (1725,930), scan 34556, bouton relâché.
- `decode < vectors/valid.hex` : `accepted=4 rejected=0`, code 0.
- `decode < vectors/malformed.hex` : 13 lignes `REJECT`, `accepted=0 rejected=13`, code 5.
- `decode < vectors/amazon-swipe-left.hex` : `accepted=9 rejected=0`, code 0 (série de balayage à trois doigts vers la gauche, rejouée aussi par `amazon-gestures replay`).

Format de `decode` : un rapport par ligne, octets hex séparés ou non par des espaces. Les lignes vides et celles qui commencent par `#` sont ignorées. Une ligne de 4 octets est lue comme souris, une ligne de 30 octets comme PTP. Toute autre longueur est rejetée.

Règles PTP : id 4 ; 5 emplacements à l'offset `1+5*i` (bit0 Confidence, bit1 Tip, bits 2-4 id, bits 5-7 réservés à zéro, x/y UInt16 LE bornés à 1973/1458) ; scan time LE à 26 ; nombre de contacts ≤ 5 à 28 ; bouton bit0 à 29, autres bits à zéro. Les emplacements au-delà du nombre annoncé doivent être nuls. Un id en double est rejeté. Un contact est actif seulement si Tip vaut 1.

## Diagnostic USB sur Mac

```sh
./apple-gestures-usb-probe present --capture-seconds 15
./apple-gestures-usb-probe wait --wait-seconds 60 --capture-seconds 15
```

- `present` : l'appareil doit déjà être branché. S'il est absent, la sonde rend `ABSENT` (code 3). Si plusieurs appareils correspondent, elle refuse de choisir.
- `wait` : un appareil déjà branché est ignoré. La sonde attend un nouveau branchement pendant la durée bornée et rend `WAIT_TIMEOUT` (code 3) si rien n'arrive. C'est le mode qui prend l'appareil le plus tôt, à la publication de `IOUSBHostDevice`.

Déroulé, chaque étape étant journalisée à la soumission et à la complétion :

1. `IOServiceMatching("IOUSBHostDevice")` restreint à `idVendor`/`idProduct` sur une file série de QoS `userInteractive`. En `wait`, notification `kIOFirstPublishNotification` (émise par XNU au début de `doServiceMatch`, avant l'appariement des pilotes) ; en `present`, `kIOPublishNotification`. Les objets déjà présents sont ignorés en `wait`.
2. Avant toute prise, relecture de la classe, du VID et du PID du service. Tout écart arrête la sonde sans prise. En `wait`, le rappel prend le premier service sans journal, annulation de minuterie ni arrêt de l'observateur ; ces étapes, l'écart rappel→prise (`seized …us`) et la description du candidat viennent après la prise. Une notification tardive ou répétée ne reprend jamais l'appareil.
3. `IOUSBHostDevice(__ioService:options: .deviceSeize, queue:)`, sans option capture.
4. `__configure(withValue: 0, matchInterfaces: false)` puis `__configure(withValue: 1, matchInterfaces: false)`.
5. Enfants IORegistry directs de ce seul appareil : exactement les interfaces 0 et 1, HID boot 3/1/2. Ouverture `IOUSBHostInterface`, `copyPipe` 0x82 (interrupt IN, MPS 8) et 0x84 (interrupt IN, MPS 64).
6. Requêtes de classe, dans l'ordre vérifié par la QA matérielle : SET_IDLE(0) puis GET_DESCRIPTOR report (52 octets) sur if0, puis SET_IDLE(0) puis GET_DESCRIPTOR report (581 octets) sur if1, puis GET_REPORT feature `0x0309` sur if1. Les SET_REPORT feature `0x0307 [07 00]`, `0x0303 [03 03]`, `0x0305 [05 03]` ne partent que si les quatre requêtes précédentes ont réussi et si `0x0309` a rendu exactement `09 05` ; sinon la sonde s'arrête et restaure. Pas de SET_PROTOCOL, aucune autre écriture, pas de requête constructeur.
7. Deux lectures interrupt IN asynchrones armées en même temps (0x82 et 0x84). `READY` n'est écrit que si les deux sont armées et que l'étape 6 est passée. Chaque complétion est journalisée (statut, longueur, hex, décodage ou `MALFORMED`), puis resoumise. Une erreur arrête la voie sans resoumission. Le total est plafonné à 20 000 complétions.
8. Fin, quelle qu'en soit la cause (fenêtre écoulée, erreur, Ctrl-C, SIGTERM, SIGHUP, déconnexion, consommateur du flux disparu) : arrêt synchrone des tuyaux, `destroy` des interfaces, `__configure(withValue: 0, matchInterfaces: false)` (déconfiguration obligatoire ; en cas d'échec, l'étape suivante est tentée quand même), puis `__configure(withValue: 1, matchInterfaces: true)`, `destroy` de l'appareil, puis vérification sur 3 s qu'un enfant `AppleUserHIDDevice` (`IOObjectConformsTo`) est revenu sous chacune des deux interfaces. Un enfant d'une autre classe ne compte pas. Un chien de garde de 20 s encadre cette fin et rend le code 4 s'il est dépassé.

## Mode flux (`stream`)

```sh
./apple-gestures-usb-probe stream wait --wait-seconds 60 --seconds 120
./apple-gestures-usb-probe stream wait --continuous
./apple-gestures-usb-probe stream present --seconds 120
```

Même prise, même séquence de contrôle et même restitution que ci-dessus. Différences :

- stdout ne porte que des lignes compactes : `#hb` (battement chaque seconde, dès le lancement), `#ready` (les deux lectures sont armées), puis un rapport PTP id 4 valide par ligne en 60 chiffres hex. Les rapports souris et malformés ne sont pas transmis. Le journal passe sur stderr, sans hex ni coordonnées par complétion ; le résumé final ne contient pas de coordonnées.
- `--seconds N` (1 à 3600) borne la capture ; `--continuous` court jusqu'à Ctrl-C, SIGTERM, SIGHUP, débranchement ou disparition du consommateur. Le chien de garde global ne s'applique qu'au mode borné ; le chien de garde de fin s'applique toujours.
- SIGPIPE est ignoré et stdout passe en non bloquant quand c'est un tuyau. Un tuyau fermé (`EPIPE`) sur un battement ou un rapport déclenche la fin normale avec restitution. Un tuyau plein fait perdre la ligne (compteur `streamDroppedLines`) sans bloquer la file USB.
- Si une voie cesse de lire hors de la fin normale (resoumission refusée, complétion en erreur, abandon inattendu), la sonde planifie une seule fois la fin normale sur la file de contrôle : abandon des voies, déconfiguration 0 puis 1 et vérification d'`AppleUserHIDDevice` sous les deux interfaces. Elle n'émet donc plus `#hb` avec un pavé capturé mais muet. Un débranchement garde son propre chemin. Le mode diagnostic n'est pas modifié.
- Les lectures armées (`READY`, `#ready`) ne prouvent rien. Le premier rapport id 4 valide portant un contact Tip est transmis comme les autres et journalisé `CONTACT` sans coordonnées. Avant ce contact, la sonde s'arrête et restaure 1,5 s après le troisième rapport souris (`MOUSE_ONLY`, code 7), ou 12 s après `READY` d'un essai borné (`--seconds`) resté sans contact. Après un contact, aucune limite ne s'ajoute.
- Verdicts : `STREAM_DONE` (code 0) seulement si un contact Tip a été reçu ; `MOUSE_ONLY` (7) si des rapports souris sont arrivés sans contact ; `NO_CONTACT` (8) sinon, quelle que soit la cause de fin (signal, débranchement, fenêtre écoulée) ; `STREAM_READ_LOST` (2) après une perte de lecture ; mêmes codes 2 et 3 qu'ailleurs. Le code 4 (`+RESTORE_UNVERIFIED`) l'emporte toujours. Logique de décision testée hors ligne par `selftest` (`Sources/StreamGate.swift`).

Ce mode est lancé par `amazon-gestures live` (voir [l’architecture de l’app](../../apps/gestes-pave/README.md)). La fermeture du lecteur déclenche la restitution.

## Reprise à chaud expérimentale (`stream rearm`)

```sh
./apple-gestures-usb-probe stream rearm --seconds 60
```

Chemin volontaire, pour falsifier une seule question : le pavé déjà branché et déjà pris par les pilotes Apple livre-t-il des trames id 4 après une vraie déconfiguration stabilisée, puis une reconfiguration sans appariement, l'activation étant demandée mains levées ? Il ne remplace ni `wait` ni `present`, qui restent inchangés. Lancé normalement par `amazon-gestures live --rearm --seconds N`.

- Borné seulement : `--seconds 1..3600` obligatoire ; `--continuous` et `--wait-seconds` sont refusés. Une seule tentative, sans boucle, sans reset, sans nouvelle reprise dans le même processus.
- Même protocole que les autres modes, rien de plus : `.deviceSeize`, configurations 0 puis 1, SET_IDLE(0) et GET_DESCRIPTOR sur if0 puis if1, GET_REPORT `0x0309` contrôlé (`09 05`), puis seulement SET_REPORT `0x0307 [07 00]`, `0x0303 [03 03]`, `0x0305 [05 03]`. Jamais SET_PROTOCOL, capture, reset, requête constructeur ni autre appareil.

Étapes, chacune journalisée `REARM step=<nom>` sur stderr ; une étape sautée, répétée ou tardive arrête la tentative (`REARM_OUT_OF_ORDER`) :

1. `preconditions-verified` : exactement un appareil 248a:8278 présent (sinon `ABSENT` ou `INCONCLUSIVE_AMBIGUOUS`), filtre classe/VID/PID, puis exactement les interfaces 0 et 1, chacune HID boot 3/1/2 et avec un enfant `AppleUserHIDDevice`. Sinon `REARM_REFUSED_DRIVERS`, code 9, **rien n'est pris**. L'état lu est journalisé (`if0 boot=… apple=… hid=…`). Un parcours incertain (itérateur indisponible ou invalidé pendant le parcours, interface sans `bInterfaceNumber`, enfants HID non listés) n'est jamais lu comme une liste vide : `REARM_UNCERTAIN` (code 2), rien n'est pris avant la prise, restitution après.
2. `lift-started` : `#lift` sur stdout et `LIFT` sur stderr. Phase mains levées de 3 s, minuterie non bloquante (battements, signaux et perte du consommateur restent traités). Les doigts doivent rester levés jusqu'au signal de toucher.
3. `seized` : nouvelle vérification de 3/1/2 et des deux pilotes Apple juste avant la prise (même refus sans prise), puis `.deviceSeize`.
4. `deconfigured` : `configure(0, matchInterfaces: false)`.
5. `deconfigured-stable` : échantillonnage toutes les 100 ms des enfants `IOUSBHostInterface`. Ils doivent avoir disparu en 2 s au plus, puis rester absents au moins 1000 ms (ordre de grandeur des 1022 ms de la capture Linux). Une réapparition, un échantillon incertain ou des interfaces encore là à 2 s donnent `REARM_NOT_DECONFIGURED` (code 2) avec restitution. Le journal donne la fenêtre et le nombre d'échantillons vides. Chaque échantillon rend la main à la file de contrôle : signaux, débranchement et perte du consommateur sont traités entre deux échantillons, et aucune étape suivante ne part une fois la fin engagée.
6. `reconfigured-without-matching` : `configure(1, matchInterfaces: false)`, puis ouverture des interfaces et des tuyaux comme ailleurs.
7. `interfaces-without-hid` : aucun enfant `AppleUserHIDDevice` ni `IOHIDDevice` sous les interfaces 0 et 1 (une liste illisible compte comme pilote présent). Sinon `REARM_PARASITIC_HID` (code 2) avec restitution.
8. SET_IDLE, GET_DESCRIPTOR et GET_REPORT `0x0309`, puis `activation-requested` : nouveau contrôle d'absence de pilote HID juste avant la bascule, puis les trois SET_REPORT. Leurs ACK ne prouvent rien.
9. `reads-armed` puis `touch-signalled` : les deux lectures sont armées (`#ready`), puis `#touch` sur stdout et `TOUCH now` sur stderr. C'est le seul moment où toucher. Aucun rapport n'est traité ni écrit sur stdout avant que `#touch` ait été écrit : les rapports antérieurs sont écartés, ni comptés ni rejoués (`earlyReportsDiscarded` dans le résumé). Un marqueur `#lift`, `#ready` ou `#touch` perdu (tuyau plein) arrête la tentative : `REARM_MARKER_LOST` (code 2), avec restitution si l'appareil est pris.
10. Le premier rapport id 4 valide avec un contact Tip est journalisé `CONTACT`, comme en mode flux. Protections inchangées : `MOUSE_ONLY` 1,5 s après le troisième rapport souris sans contact, `NO_CONTACT` 12 s après `READY` sans contact.

Fin et restitution identiques aux autres modes dès que l'appareil a été pris, quelle que soit l'erreur : abandon des tuyaux, `configure 0`, `configure 1 matchInterfaces:true`, vérification d'`AppleUserHIDDevice` sous les deux interfaces ; `+RESTORE_UNVERIFIED` (code 4) l'emporte. Le chien de garde global gagne 23 s dans ce mode. Le résumé final liste les étapes atteintes (`summary rearm steps=[…] touchSignalled=…`), sans coordonnées ni trame brute.

Hors ligne, `selftest` vérifie les préconditions et refus, l'état des interfaces après reconfiguration, la fenêtre de déconfiguration, l'ordre des étapes, l'arrêt définitif et le refus de `rearm --continuous`, ainsi que le refus de 3/1/2 absent, les parcours incertains, l'échantillon incertain pendant la déconfiguration et l'écart des rapports antérieurs à `#touch`.

Limites : sur l’exemplaire testé, la reprise à chaud a donné 25 rapports souris et aucun rapport tactile. Ce résultat ne suffit pas à exclure une autre séquence. L’absence d’enfants `IOUSBHostInterface` sert d’indicateur de déconfiguration ; la sonde ne lit pas la configuration active sur le bus. Elle ne peut pas vérifier que les doigts sont levés avant d’armer les lectures. Un signal reçu pendant l’ouverture des interfaces ou les requêtes de contrôle est traité après celles-ci, avec restitution.

Verdicts :

| Verdict | Code |
| --- | --- |
| `PTP_CONTACTS_OBSERVED` : au moins un rapport PTP id 4 valide avec un contact actif, après `READY` | 0 |
| `INCONCLUSIVE_*` : pas prêt, aucune donnée, rapports souris seulement, PTP sans contact actif, filtre, ambiguïté | 2 |
| `ABSENT` ou `WAIT_TIMEOUT` | 3 |
| `+RESTORE_UNVERIFIED` : restauration échouée ou non observée, ou chien de garde dépassé | 4 |
| `REARM_REFUSED_DRIVERS` : `stream rearm` sans pilote Apple sous les deux interfaces, rien n'est pris | 9 |
| `MOUSE_ONLY` (mode service, après un contact) : retour du pavé en mode souris, aucun rapport id 4 dans les 1,5 s de grâce | 7 |
| `DEVICE_GONE` : débranchement en mode service | 20 |
| `POST_ACCESS_MISSING` : autorisation d’émettre des événements absente lors de la reconnexion | 10 |
| `RESET_REFUSED` : cible ambiguë, identité non conforme ou contrôle de reprise non concluant | 21 |
| `RESET_FAILED` : le reset logiciel a levé une erreur (ou bloque plus de 10 s sans prise par le chemin d'attente) | 22 |
| `RESET_NOT_REPUBLISHED` : la cible n'a pas été republiée dans `--wait-seconds` | 23 |

En diagnostic, le résumé donne, par voie, les soumissions, complétions, échecs et retours vides, puis les nombres de rapports souris et PTP valides et malformés, le maximum de contacts actifs simultanés, les id distincts et les coordonnées du rapport le plus riche. Un ACK de contrôle ne vaut pas preuve : seuls les rapports d’entrée comptent.

## Mode service (`stream wait --service`)

```sh
./apple-gestures-usb-probe stream wait --service --reset-present --wait-seconds 18
./apple-gestures-usb-probe stream wait --service --wait-forever
./apple-gestures-usb-probe stream wait --service --wait-forever --recover-present
```

Ces trois commandes sont des alternatives, pas des étapes successives. Le superviseur de l’app utilise la première au démarrage et la troisième en attente de reconnexion. La deuxième attend passivement un nouveau branchement.

Faits de labo qui fondent ce mode :

- `--rearm` seul n’a pas rétabli les contacts pendant l’essai.
- En T5, la sonde a reçu **1 483 rapports tactiles dont 1 476 actifs**. En T7b, avec le moteur de gestes, elle en a reçu **2 898 dont 2 858 actifs**. Les deux essais ont atteint trois doigts après abonnement aux notifications puis reset logiciel unique du service initial.
- En T7a, l'ouverture exclusive a été refusée : la course avec les pilotes est réelle. La prise reste donc strictement bornée : une seule tentative, puis la main est rendue.
- En T6, aucun contact n'est arrivé en 12 s. Le mode continu n'applique pas cette limite.

Arguments :

- `--service` va seulement avec `wait`. Il implique le mode continu : `--seconds` et `--continuous` sont refusés.
- Il faut exactement un drapeau parmi `--reset-present` et `--wait-forever`. Sans `--service`, ces deux drapeaux sont refusés.
- `--wait-forever` refuse `--wait-seconds`. Avec `--reset-present`, `--wait-seconds` vaut 60 par défaut (1 à 120).
- `--recover-present` n’est accepté qu’avec `--service --wait-forever`.
- Un drapeau répété est refusé.

Déroulé commun : même notification `kIOFirstPublishNotification` qu’en `wait`. Les services déjà présents sont retirés de l’itérateur et ne sont jamais pris directement pour le flux. Après le journal `WAITING`, la sonde écrit le marqueur `#waiting` sur stdout. Si le tuyau est fermé, elle passe par la fin normale (consommateur disparu). Un tuyau plein fait perdre la ligne sans arrêter la sonde.

`--wait-forever` **sans reprise** : aucune minuterie d’attente, et jamais de reset (mode passif). À chaque publication, avant toute ouverture, la sonde lit tout le lot de la notification et prend un instantané du registre (tous les `IOUSBHostDevice` 0x248a:0x8278 présents, en lecture seule). Elle n’accepte la publication que si les conditions suivantes sont toutes réunies (`ResetRules.permanentRefusal`) :

- un seul service est publié dans le lot ;
- ce service porte l'identité stricte décrite au point 2 de `--reset-present` (classe, nom, fabricant, VID/PID, `bcdDevice` 0x0105, `locationID` et `registryID` lisibles) ;
- l'instantané contient un seul appareil de cette paire, avec le même `registryID`, la même identité stricte et le même `locationID`.

Sinon (mauvais fabricant ou révision, identité incomplète, plusieurs publications, autre appareil de même paire déjà présent, instantané illisible ou incohérent), chaque service est libéré sans être ouvert ni modifié, le refus est journalisé et l'attente continue jusqu'à la publication suivante. Il n'y a ni nouvelle tentative ni boucle. Un pavé refusé parce qu'un autre appareil de même paire était présent n'est repris qu'à son prochain branchement. Une fois la publication acceptée, la sonde suit exactement le chemin de `wait` : prise, séquence de contrôle, lectures, en continu. Les autocontrôles `permanent …` de `selftest` couvrent ces cas.

`--wait-forever --recover-present` **avec reprise** : une publication nouvelle, unique et cohérente permet une prise directe. Si un seul candidat d’identité stricte était déjà là au démarrage de l’attente, ou si l’instantané est momentanément vide ou illisible, la sonde refait un seul contrôle après 600 ms. Une publication plus récente annule ce contrôle. Un appareil disparu laisse la sonde en attente. Un changement d’identité, une ambiguïté ou un contrôle toujours incertain provoque un refus (21). La sonde vérifie le droit d’émettre des événements avant la prise ou la reprise (10 si absent). Seul le même service, seul sur le même port et vérifié à nouveau, peut déclencher un reset. La sonde attend au plus 18 s sa republication sur ce port avec un nouvel identifiant de registre. Pas de boucle de reset.

`--reset-present` :

1. La cible du reset est choisie parmi les services vidés, avant leur libération. Aucun appareil : `ABSENT` (code 3), rien n'est touché, et le superviseur attend alors un branchement. Plusieurs appareils : `RESET_REFUSED` (21), rien n'est touché.
2. Pour l'appareil unique, l'identité est vérifiée strictement : `IOObjectConformsTo` `IOUSBHostDevice`, `USB Product Name` = `amazonbasics_touchpad`, `USB Vendor Name` = `Telink`, `idVendor` 0x248a, `idProduct` 0x8278, `bcdDevice` 0x0105, et `locationID` comme `registryID` lisibles. Tout écart ou champ illisible donne `RESET_REFUSED` (21), rien n'est touché. Le service reste retenu jusqu'à la fin du reset.
3. La minuterie d'attente (`--wait-seconds`) démarre comme en `wait`. À l'échéance, la sonde rend `RESET_NOT_REPUBLISHED` (23).
4. Après `WAITING` et `#waiting`, la sonde lance le reset logiciel une seule fois par processus, de façon asynchrone sur une file série séparée (`apple-gestures-usb-probe.reset`). La file de contrôle reste libre pour traiter aussitôt la publication de l'appareil republié. Sur cette file, la sonde revérifie l'identité, le `registryID` et le `locationID` de la cible. Elle ouvre ensuite `IOUSBHostDevice(__ioService:options: .deviceSeize, queue:)`, appelle `reset()`, puis `destroy()`. Aucune autre requête ne passe par cette poignée : ni configuration, ni SET_PROTOCOL, ni requête constructeur, ni hub, ni autre appareil.
5. Le reset n'est pas lancé si la fin a déjà commencé ou si le chemin d'attente a déjà pris un appareil republié. Un drapeau empêche toute seconde tentative.
6. Si le reset réussit, la sonde écrit `RESET done` sur stderr et `#reset` sur stdout ; un tuyau plein est toléré. `#reset` peut arriver après `#ready` : l'ordre n'est pas garanti. Si la revérification échoue, la sonde rend `RESET_REFUSED` (21). Toute erreur levée donne `RESET_FAILED` (22). La poignée est détruite dans tous les cas, donc rien ne reste pris.
7. Un chien de garde de 10 s encadre l'appel. S'il est dépassé et que le chemin d'attente n'a rien pris, la sonde sort par `_exit(22)`. Si le chemin d'attente tient un appareil, le chien de garde le journalise et laisse agir la fin normale. Cette fin attend au plus 10 s le retour du reset.
8. En attente, seule la cible republiée est acceptée : identité stricte, même `locationID`, nouveau `registryID`. Ces propriétés sont lues avant la prise, sans journal. Toute autre publication est libérée puis journalisée, et l'attente continue sans arrêter les notifications. L'ancien service, qui garde le même `registryID`, n'est jamais pris par ce chemin.

Après la prise, tout se passe comme en `stream wait --continuous` :

- Une ouverture exclusive refusée garde le comportement existant : fin, sans nouvelle tentative ni boucle. Il y a une seule tentative de prise par processus.
- Il n'y a ni fenêtre de capture, ni chien de garde global, ni limite de 12 s sans contact. La règle `MOUSE_ONLY` d'avant le contact reste en place : arrêt 1,5 s après le troisième rapport souris sans contact (code 7).
- Propre au mode service, après le premier contact : trois rapports souris valides consécutifs, sans rapport id 4 valide entre eux, déclenchent une seule vérification 1,5 s plus tard. Si aucun rapport id 4 valide n'est arrivé depuis ce déclenchement, la sonde rend `MOUSE_ONLY` (7) avec la restitution normale. Le pavé est en effet revenu en mode souris, dont les rapports ne sont pas transmis, et le pointeur resterait mort. Un rapport id 4 valide remet la série à zéro et permet un déclenchement ultérieur (`MouseFallbackGate` dans `Sources/StreamGate.swift`).
- Un débranchement (message de terminaison) donne `DEVICE_GONE` (20) au lieu de `STREAM_DONE` ou `NO_CONTACT`.
- Toute autre fin (signal, consommateur disparu, lecture perdue…) suit la fin et la restitution existantes, avec les mêmes verdicts. `+RESTORE_UNVERIFIED` (4) l'emporte toujours. Le chien de garde de fin ne change pas.

Codes de sortie propres au mode service : 20 `DEVICE_GONE`, 21 `RESET_REFUSED`, 22 `RESET_FAILED`, 23 `RESET_NOT_REPUBLISHED`. `MOUSE_ONLY` (7) et `ABSENT` (3) gardent leur code.

Hors ligne, `selftest` ajoute :

- les arguments `--service`, acceptés et refusés, y compris les répétitions ;
- l'identité du reset : acceptation, refus pour chaque champ différent ou manquant ;
- le choix de la cible (absente, unique, ambiguë) et la revérification ;
- la cible republiée : acceptée, refusée si le `registryID` est le même, si le `locationID` diffère, si l'identité est étrangère ou si le `registryID` est illisible ;
- le retour en mode souris : déclenchement unique, arrêt, rapport id 4 pendant la grâce, nouveau déclenchement et rupture de série.

Les règles de reprise ont été testées hors ligne, y compris les refus. La version 0.2.0 a reçu un contact sur le Mac après redémarrage du service. Ce test n’est pas un débranchement physique : le délai de reprise de 600 ms reste à valider dans ce cas.

## Retour arrière

- Pendant l'exécution, Ctrl-C ou `kill` déclenche la restauration décrite à l'étape 8.
- Si le code est 4 ou si le processus est tué par `SIGKILL` : débrancher puis rebrancher le pavé. La sonde ne laisse aucun état persistant, et un nouveau branchement repasse par l'appariement normal.
- Pour retirer la sonde autonome, supprime seulement le binaire compilé. Garde le dossier `Sources` pour reconstruire l’app. Pour retirer l’app complète, suis le [guide de désinstallation](../../README.fr.md#retrait-et-confidentialité).

## Limites réelles

- Une première fenêtre sur Mac (macOS 27, arm64) a reçu 2 688 trames id 4, dont 840 à trois doigts. Les pilotes Apple ont repris les deux interfaces après correction de la restitution. D’autres fenêtres n’ont produit que des rapports souris. Voir les [résultats agrégés](../../bench/results.csv).
- Signatures IOUSBHost confirmées par cette QA sous Swift 6 / macOS 27 : `__send(_:data:bytesTransferred:completionTimeout:)`, `enqueueIORequest(with:completionTimeout:)` avec gestionnaire en fermeture finale, `__abort(with: .synchronous)`, `pipe.descriptors.pointee.descriptor`. Les constantes `kIOReturnAborted` (`0xE00002EB`) et `kIOMessageServiceIsTerminated` (`0xE0000010`) sont recopiées en valeurs brutes.
- `selftest` et `decode` testent le décodage et les règles de décision, sans simuler les courses entre IOUSBHost et les pilotes. Une réussite hors ligne ne garantit pas la prise exclusive.
- `probeClockOrigin` est une globale paresseuse : elle est forcée au démarrage et lue avant `now` dans `probeLog`, pour que la première horodatation ne déborde pas.
- Sans droit particulier, macOS peut refuser `.deviceSeize` ou l'ouverture des interfaces. La sonde rend alors `INCONCLUSIVE` et ne cherche pas à élever ses privilèges.
- En mode `present`, les pilotes HID ont déjà pris l'appareil avant la sonde. Le mode `wait` réduit cette fenêtre sans l'éliminer, puisque la notification de publication et l'appariement des pilotes sont concurrents.
- Le décodage strict (bits réservés, emplacements inutilisés nuls) vient de la trace Linux et du descripteur supposé. S'il rejette des rapports réels, l'hex brut journalisé permet de trancher.
- Les interfaces sont supposées toutes deux HID boot 3/1/2, comme l'indique le contrat. Un autre triplet arrête la sonde avant toute requête de contrôle.
