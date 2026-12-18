# Amazon Basics touchpad on macOS: from mouse-only USB to multitouch

[App & download](../README.md) · [Guide en français](../README.fr.md) · [Aggregate data (CSV)](results.csv) · [Reproduce offline](#offline-reproduction) · [USB details](../probes/apple-gestures-usb-probe/README.md)

**One device, two hosts, no firmware modification.** The symptom was a working pointer but no multitouch gestures. On Linux, isolating `SET_PROTOCOL(1)` on interface 0 reproduced mouse-only mode. Sending `SET_PROTOCOL(0)` did not undo it. One software USB reset **plus host reconfiguration** restored up to three simultaneous contacts. On macOS, the successful sequence was to subscribe first, reset only the identified pad, then acquire its new service on the same port. We saw 2,898 valid touch reports in a 60-second live run. This is a case study, not a population-wide compatibility or latency benchmark.

The detailed notebook follows in French. Counts are reports, **not gestures**. `active` means at least one Tip bit was on. Blank CSV cells mean unknown or not measured, never zero. All timings below are relative to the named event, not to the start of the entire investigation. No raw movement traces, machine identifiers, personal paths, captures or signing identities are distributed.

## Point de départ : une souris qui sait compter les doigts

Le pavé déplaçait déjà le curseur. L’installation d’un compagnon HID générique, sa signature et l’autorisation d’Accessibilité n’ont pas suffi à faire changer le Mac de bureau. Un curseur qui bouge ne distingue pas deux explications : le matériel ne transmet qu’un déplacement relatif, ou il sait transmettre plusieurs contacts mais le système l’a placé dans un autre mode. Il fallait regarder les deux flux en même temps.

Matériel étudié : un `amazonbasics_touchpad` de Telink, USB `248a:8278`, `bcdDevice 0105`. Banc de comparaison Linux x86-64 et Mac Apple Silicon sous macOS 27.0. Les essais ont porté sur ce pavé, pas sur tous les produits qui portent la même marque. Aucun micrologiciel extrait, flashé ou redistribué. Aucune commande constructeur nécessaire au fonctionnement de l’app.

| Interface | Classe / sous-classe / protocole | Entrée interruption | Paquet maximal | Descripteur HID de rapports | Donnée utile |
| --- | --- | --- | ---: | ---: | --- |
| IF0 | `03/01/02` | `0x82` | 8 octets | 52 octets | Souris, 4 octets |
| IF1 | `03/01/02` | `0x84` | 64 octets | 581 octets | Tactile PTP, ID `04`, 30 octets |

Les deux interfaces se présentent comme des souris de démarrage HID. Les comparaisons de descripteurs ont donné le même contenu avant et après le rétablissement du tactile. Le second descripteur annonce cependant un format beaucoup plus riche que les déplacements de souris.

### Ce qu’on décode

| Octets, à partir de zéro | Lecture et contrôles |
| --- | --- |
| 0 | Identifiant `04`. Toute autre valeur est refusée par le décodeur tactile. |
| 1 à 25 | Cinq emplacements de 5 octets. Bit 0 : confiance ; bit 1 : contact Tip ; bits 2 à 4 : identifiant ; trois bits réservés à zéro. Puis X et Y, chacun sur 16 bits, octet faible en premier. |
| 26–27 | Horloge de balayage sur 16 bits, avec gestion du retour à zéro. Ce n’est pas l’heure de livraison USB. |
| 28 | Nombre d’emplacements déclarés, de 0 à 5. Les identifiants doivent être distincts et les emplacements inutilisés nuls. Un doigt déclaré peut déjà être levé. |
| 29 | Bit 0 : bouton physique. Les autres bits doivent être nuls. |

Le moteur convertit X de 0 à 1 973 sur 155,8 mm et Y de 0 à 1 458 sur 115,2 mm. Ces valeurs sont les échelles utilisées par le code. Cinq emplacements ne prouvent pas que cinq doigts fonctionnent sur le matériel testé. [Décodeur Swift](../probes/apple-gestures-usb-probe/Sources/ReportDecoder.swift) · [Décodage et gestes en Rust](../src/amazon.rs).

## E1–E6 : première capture Linux

Sur 7 116 paquets, aucun tronqué. Première période : 669 rapports tactiles et aucune souris. Ensuite, plusieurs changements se superposent : rapports de fonction IF1 `07 01`, `03 03`, `05 00`, puis `SET_PROTOCOL(1)` sur IF0, `SET_IDLE` et relecture du descripteur. Des rapports souris arrivent. **Cette capture seule ne permet pas de désigner la cause.**

Un rapport tactile isolé arrive encore. L’horloge du pavé n’a progressé que de 70 unités, environ 7 ms pour ce pas, alors que les livraisons sont espacées d’environ 1 390 ms. Une trame en attente est plausible, sans preuve. La lecture tactile suivante reste ouverte 10,265 s ; 926 rapports souris arrivent durant cet intervalle.

Deux séquences d’activation IF1 `07 00`, `03 03`, `05 03` sont acquittées. Après la première séquence complète : 920 rapports souris, aucun tactile, dont 441 souris après la deuxième séquence. Ces fenêtres se recouvrent, il ne faut pas additionner ces nombres. Un acquittement USB ne garantit donc pas que le pavé ait changé de mode.

## Enquête sur Mac : pourquoi examiner SET_PROTOCOL ?

Après restitution, le registre du Mac montre un pilote HID Apple sous chaque interface. L’examen statique du chemin de démarrage du pilote renvoie à HIDDriverKit : le code consulte le descripteur d’interface, teste la sous-classe `1` et peut demander le protocole de rapport via `setProtocol(1)`. La requête correspond à `21 0B`, avec le protocole en valeur, le numéro d’interface en index et une longueur nulle. Le test du clavier concerne un autre réglage, `setIdle`.

**C’est une hypothèse sur le Mac, pas une capture de son bus.** Nous n’avons pas démontré quelle requête précise macOS a envoyée à cet exemplaire. L’étude du chemin logiciel a servi à choisir une variable à isoler sous Linux. Aucun binaire, extrait de pilote ou désassemblage Apple n’est fourni.

Sur les quatre fenêtres Mac préliminaires (M1 à M4 dans le CSV), les couples (tactile, souris) ont été `(2688, 0)`, `(0, 795)`, `(0, 94)` et `(0, 25)`. La première fenêtre comportait 840 rapports à trois doigts. La prise à chaud a aussi été tentée après retrait des pilotes : mains levées, configuration 0, disparition stable des interfaces, configuration 1 sans appariement, activation, puis reprise des lectures. Cette procédure `--rearm` seule n’a pas rétabli le tactile. Les pilotes sont revenus après restitution. Une arrivée précoce lors du branchement restait plus prometteuse qu’une simple réouverture.

## T1–T3 : isoler le changement de mode sous Linux

Méthode : conserver une lecture sur chaque voie, établir un témoin avec mouvement, attendre une pause, effectuer une seule intervention ciblée puis reprendre les gestes. Vérifier les requêtes intercalées, les changements de configuration, les lectures encore ouvertes et le retour des pilotes. Les trois captures retenues n’ont signalé ni perte ni troncature. Une première fenêtre T1a sans geste témoin a été écartée : aucune commande n’y a été envoyée.

| Essai | Témoin tactile / souris | Intervention | Après : tactile / souris | Paquets |
| --- | ---: | --- | ---: | ---: |
| T1 | 237 / 0 | IF0 `SET_PROTOCOL(1)` | **0 / 590** | 1 677 |
| T2 | 0 / 53 | IF0 `SET_PROTOCOL(0)` | **0 / 456** | 1 080 |
| T3 | 0 / 23 | Reset USB logiciel puis reconfiguration native | **2 177 / 0** | 4 440 |

**T1.** Sur 237 rapports, 231 portent au moins un contact et 184 arrivent après armement des deux lectures. Le dernier rapport est sans contact ni pression. Après 682,385 ms de silence, l’unique contrôle entre les deux séries de mouvements est `21 0B 01 00 00 00 00 00`. Acquittement en 1,591 ms. Premier mouvement souris 211,992 ms plus tard. La lecture tactile reste ouverte 21,037 s après l’acquittement, sans erreur ni nouvelle soumission. Cette requête suffit à reproduire le passage à la souris **dans cet état, sur cet exemplaire**. Le délai jusqu’au prochain mouvement n’est pas une mesure de latence interne. IF1 seule n’a pas fait l’objet du même test isolé.

**T2.** Le pavé était déjà en souris. Les écritures automatiques d’ouverture et les 15 premiers rapports précèdent le témoin. Après 53 mouvements de quatre octets et 682,517 ms de silence : `21 0B 00 00 00 00 00 00`, acquittée en 1,465 ms. Les deux lectures sont ouvertes. La première souris suit à 16,997 ms. Les 456 rapports suivants ont quatre octets, 454 portent un mouvement, aucun n’a trois octets. La lecture tactile reste ouverte jusqu’à 23,039 s. Le retour au protocole de démarrage demandé n’a pas rétabli le tactile ; l’acquittement ne prouve même pas un changement effectif du format souris.

**T3.** Après 23 mouvements et une pause de 752,910 ms, un seul `USBDEVFS_RESET` a rendu la main en 275,089 ms, sans débrancher le câble. Le noyau a confirmé le reset du lien, les deux descripteurs de fichiers HID sont restés ouverts. Les lectures interrompues reprennent après relecture des descripteurs, `SET_CONFIGURATION(1)`, relecture HID et `SET_IDLE` sur IF1 puis IF0. Aucun `SET_PROTOCOL` dans cette capture, aucun `SET_REPORT` entre le reset et la fin des gestes.

| Contacts Tip actifs | 0 | 1 | 2 | 3 | Total |
| --- | ---: | ---: | ---: | ---: | ---: |
| T3 Linux | 8 | 637 | 791 | 741 | 2 177 |
| T5 Mac | 7 | 637 | 439 | 400 | 1 483 |

En T3, les huit séquences terminées par une levée atteignent successivement 1, 1, 2, 3, 3, 3, 3 et 3 doigts. Les 741 rapports à trois doigts représentent 737 jeux de coordonnées distincts. Aucune souris. Les pilotes `usbhid`, `hid-generic` et `hid-multitouch` ont été contrôlés après fermeture. Le reset et la reconfiguration native ont fonctionné **ensemble** : impossible ici de séparer leurs effets ou d’écarter un état laissé par T2.

## T4–T7 : ramener le tactile sur Mac

Le changement décisif a été d’inverser l’ordre des opérations : **s’abonner avant de réinitialiser**. Attendre la publication sur le même port avec une nouvelle identité de registre, prendre l’appareil, configurer ses deux interfaces sans appariement HID, puis lire les deux voies. Les délais de prise indiqués partent du rappel de publication, pas du premier accès physique au périphérique. Ils ne prouvent pas que le pilote Apple n’a jamais touché le pavé.

| Essai | Observation | Conclusion permise |
| --- | --- | --- |
| T4 | Reset en 63,56 ms. Prise en 2,685 ms. Une complétion vide immédiatement resoumise, puis aucune donnée valide ou malformée. | `INCONCLUSIVE_NO_DATA` (2). Sans geste témoin, aucune conclusion sur le mode du pavé. |
| T5 | Reset en 64,337 ms. Prise en 5,513 ms. `READY` à 1 326 ms. Sur 60 s : 1 483 rapports tactiles dont 1 476 actifs, aucune souris, aucun rejet. | Le Mac a bien reçu trois contacts simultanés. La sonde seule ne change pas de bureau. |
| T6 | Prise en 13,894 ms, `READY` à 898 ms. Aucun premier contact pendant les 12 s suivantes. | Fin anticipée `NO_CONTACT` (8) malgré une fenêtre maximale de 60 s. Ce délai ne s’applique pas au service permanent. |
| T7a | Reset réussi, ouverture exclusive refusée avant `READY` (`IOUSBHostErrorDomain`, −536870203). | `INCONCLUSIVE_NOT_READY`. L’identité d’un éventuel autre client reste inconnue. |
| T7b | Prise en 1,207 ms. `READY` à 728 ms. En 60 s : 2 898 rapports tactiles, 2 858 actifs, jusqu’à trois doigts, aucun rejet, aucune ligne perdue. | `STREAM_DONE` et `GESTURES_DONE`. Le testeur confirme que les bureaux ont bougé. |

Les deux pilotes Apple ont été retrouvés après chaque fenêtre. En T7b, le prototype a émis 16 raccourcis : dix `Ctrl + ←`, cinq `Ctrl + →`, un `Ctrl + ↑`. Le compteur de notifications `NSWorkspace` en a confirmé **zéro** dans le contexte de mesure. Le retour visuel du testeur et les envois sont deux observations distinctes : on ne peut pas annoncer 16 changements de bureau. Le prototype avait encore l’ancien sens horizontal.

## Du prototype à l’application

### Une seule action par geste

T5 contient deux séquences atteignant trois doigts (rapports 694–964 et 1 314–1 483). Une première relecture hors ligne, sans envoyer d’événement, produisait 553 déplacements, deux défilements et **trois** raccourcis aux rapports 963, 1 350 et 1 483. Pourquoi trois ? Le deuxième geste descendait de trois doigts à deux, puis à un, avant de remonter à trois sans levée complète.

Le moteur suit maintenant les identifiants communs à deux rapports consécutifs, ignore les sauts individuels au-delà de 15 mm et tolère 24 ms de perte partielle. Il choisit le déplacement net dominant, avec un seuil de 20 mm. Un segment trop court ne consomme pas le geste. Après la première action, tous les contacts Tip doivent disparaître avant la suivante. Une fin de flux au milieu d’un geste ne crée pas de raccourci.

La version 0.2.0 change uniquement l’orientation **horizontale** des raccourcis par rapport au prototype. Sur le binaire décompressé, la relecture privée T5 donne **deux** `Ctrl + →` (rapports 963 et 1 350), 553 déplacements, deux défilements et zéro rejet. En remplaçant seulement chaque X par `1973 − X`, elle donne deux `Ctrl + ←` aux mêmes endroits. Ce test prouve la direction calculée, pas la réaction du Dock. La publication ne contient ni T5 ni son miroir.

### Continuité, arrêt et retour aux pilotes

- **Première intégration.** La sonde autonome s’est armée en 166 ms. Sans toucher le pavé, elle était encore en service après 16,5 s. Un arrêt demandé a rendu les deux interfaces à macOS. Ce test ne prouve pas la reconnaissance d’un geste.
- **Superviseur.** Les essais avec une fausse sonde ont couvert la fermeture du tube parent, `SIGTERM` et le refus d’une deuxième instance (11). Une session réelle a reçu 769 rapports, dont 759 actifs, avec un maximum de quatre contacts. Une autre a reçu 8 474 rapports, dont 8 341 actifs, sans rapport souris ni rejet. Ce sont deux sessions distinctes, pas un débit moyen.
- **Rebranchement manqué.** Après un débranchement (20), une publication est arrivée 2,462 s après la mise en attente. L’inventaire du registre était momentanément illisible. Le pavé est resté ignoré alors que trois relevés ultérieurs étaient valides. Une arrivée avant le démarrage de l’attente pouvait produire le même symptôme. Avec l’option de reprise, un contrôle différé unique après 600 ms vérifie identité, port, unicité et autorisation. Aucune boucle de reset. Les règles sont testées hors ligne ; la reconnexion physique après cette correction reste à confirmer.
- **Menu figé.** La lecture tamponnée attendait la fermeture du tube pour livrer quelques octets. Sur un enfant factice, les états arrivaient vers 2 065 ms. Avec la lecture directe et l’assemblage par ligne, les deux premiers états sont arrivés à 53 et 55 ms, avant la fin vers 2 062 ms. Le test vérifie aussi la sortie d’erreur. Il ne mesure pas la latence du pavé.
- **Arrêt bloqué.** L’ancien menu entrait dans une boucle de terminaison avant de traiter la sortie de l’enfant. Un arrêt dépassait 90 s, moteur déjà sorti. Le menu attend désormais la fin de l’enfant avant de quitter sur signal ou action du menu. Sur la copie locale 0.2.0, les lectures ont été armées à 260 ms, le menu et ses enfants ont disparu avec retour des deux pilotes en 413 ms, puis le service s’est réarmé à 160 ms. Un premier contact réel a ensuite été observé. Les préférences et la configuration de démarrage étaient inchangées.
- **Distribution.** La construction de développement locale et la copie publique n’ont pas la même signature. L’archive publique contient uniquement le menu, les deux exécutables auxiliaires, l’icône, les licences et les fichiers de structure/signature. Extraction, vérification stricte du code et relecture hors ligne réussies sur le Mac de test. Cela ne vaut ni notarisation, ni essai sur un deuxième Mac avec une archive téléchargée par un navigateur.

## Offline reproduction

On the tested Mac toolchain, follow [Build from source](../README.md#build-from-source) or check a locally extracted bundle from the repository root:

```sh
bash bench/verify.sh '/path/to/Gestes Pavé.app'
```

The check never starts a live probe. It verifies the bundle, both Swift suites, four valid decoder examples, thirteen malformed examples, the nine-frame left swipe and its generated right-hand mirror. [PipeTest.swift](PipeTest.swift) starts itself as a fake child, writes a split line and waits two seconds before EOF. [mirror.py](mirror.py) changes only the X coordinates. Individual suites:

```sh
cargo test --locked --offline
APP='target/gestes-pave-kit/Gestes Pavé.app/Contents'
"$APP/MacOS/gestes-pave" --selftest
"$APP/Helpers/apple-gestures-usb-probe" selftest
"$APP/Helpers/amazon-gestures" replay probes/apple-gestures-usb-probe/vectors/amazon-swipe-left.hex
```

The release build passed 212 Rust test executions across targets, with four ignored executions (two unimplemented press-and-hold scenarios compiled twice), 166 USB checks and 91 menu checks. Replay means simulated output, not USB activity. The sample vectors are fixed examples, not copies of the benchmark sessions. Aggregates cannot reconstruct the original traces.

## Essai manuel facultatif

Garder un autre pointeur. Utiliser uniquement le modèle identifié, sans autre compagnon. Vérifier les raccourcis au clavier et créer deux bureaux. Lancer l’app, attendre « Prêt », bouger un doigt, vérifier « Actif », faire défiler à deux doigts, puis balayer à droite et à gauche en levant tous les doigts entre les gestes. Noter les changements **visibles**, séparément des événements émis. Tester Pause, Reprendre et Quitter. En cas d’échec de restitution, quitter et reconnecter physiquement le pavé. Ne jamais publier les diagnostics bruts.

Restent à vérifier sur d’autres installations : reprise après veille, hubs, branchements rapides, politiques de sécurité, versions de macOS, compatibilité applicative des gestes avancés et expérience de première ouverture d’une archive non notariée. Le comportement d’un exemplaire ne suffit pas à garantir celui d’une autre révision.
