# Gestes Pavé : utiliser le trackpad USB Amazon Basics sur Mac

**Le curseur bouge, mais impossible de défiler à deux doigts ou de changer de bureau à trois doigts ?** C’est ce qui nous a poussés à regarder ce que le pavé envoyait vraiment sur le câble USB. Avec Gestes Pavé, le Mac peut exploiter les positions des doigts au lieu de recevoir seulement les mouvements d’une souris.

**[Télécharger Gestes Pavé 0.2.0 pour Mac](https://github.com/iamsupersocks/amazon-basics-trackpad-macos/releases/download/v0.2.0/Gestes-Pave-0.2.0-macOS-arm64.zip)** · [Empreinte SHA-256](https://github.com/iamsupersocks/amazon-basics-trackpad-macos/releases/download/v0.2.0/SHA256SUMS) · [Résultats du banc d’essai](bench/README.md) · [English](README.md)

## Vérifie ton modèle avant de commencer

Il faut un **Mac Apple Silicon sous macOS 27.0 au minimum**. L’essai porte sur un seul Mac et un seul pavé filaire. Dans Informations système → USB, cherche `Telink`, `amazonbasics_touchpad`, identifiants `248a:8278`, révision `0105`. [Commande de vérification et valeurs décimales](README.md#is-my-touchpad-supported). Le nom Amazon Basics ne garantit pas que l’électronique soit la même. Les autres révisions, le Bluetooth et les Mac Intel ne sont pas pris en charge par cette version.

L’app est expérimentale. Elle prend le contrôle exclusif du pavé USB pendant son fonctionnement. **Garde une autre souris ou le trackpad intégré à portée de main.**

## Installation

1. Télécharge le ZIP et `SHA256SUMS` dans le même dossier. Dans ce dossier, lance `shasum -a 256 -c SHA256SUMS`. Attends `OK`. Cette vérification porte sur le fichier, pas sur l’identité du développeur.
2. Décompresse l’archive. Glisse **Gestes Pavé.app** dans **Applications**, puis ouvre-la. La signature publique est locale (*ad hoc*), sans certificat Developer ID ni notarisation Apple. Si macOS bloque l’app, ne désactive pas ses protections. Tu peux [compiler toi-même la version publiée](README.md#build-from-source).
3. Clique sur la **main ✋ dans la barre des menus**. Il n’y a pas de fenêtre principale dans le Dock. Ouvre les réglages d’Accessibilité. Si tu fais confiance à l’app, ajoute cette copie dans **Confidentialité et sécurité → Accessibilité**, puis clique sur **Réessayer**. L’app utilise ce droit pour produire les mouvements, les clics et les raccourcis clavier.
4. Ouvre Mission Control et crée un deuxième bureau. Depuis le premier, vérifie que `Ctrl + →` fonctionne au clavier. Pose ensuite trois doigts, glisse d’environ 3 cm vers la droite et lève tous les doigts. Pour revenir, glisse à gauche.

Pour lancer l’app à chaque connexion, ajoute-la aux éléments d’ouverture dans **Réglages Système → Général**. Ce choix reste facultatif.

## Les gestes

| Geste | Résultat attendu |
| --- | --- |
| Un doigt | Déplacer le pointeur. Appuyer physiquement pour cliquer ou faire glisser. |
| Deux doigts | Faire défiler la page. |
| Trois doigts à droite | Bureau suivant, `Ctrl + →`. |
| Trois doigts à gauche | Bureau précédent, `Ctrl + ←`. |
| Trois doigts vers le haut | Mission Control, `Ctrl + ↑`. |
| Trois doigts vers le bas | Fenêtres de l’application active, `Ctrl + ↓`. |

Un balayage déclenche un raccourci à la fin du geste. L’animation ne suit pas les doigts comme sur un Magic Trackpad. Pour enchaîner deux bureaux, lève **tous** les doigts entre les deux mouvements. Si le clavier ne change pas non plus de bureau, vérifie les raccourcis Mission Control dans les réglages du clavier. L’app ne change aucun de ces réglages.

La sensibilité du pointeur change immédiatement. Pour appliquer celle du défilement, passe par **Mettre en pause → Reprendre**. Si le pavé ne répond plus, quitte l’app avec l’autre pointeur, puis débranche et rebranche le pavé. En cas d’échec après une reconnexion, clique sur **Réessayer**.

## Retrait et confidentialité

Quitte Gestes Pavé, retire-la des éléments d’ouverture si tu l’avais ajoutée, révoque son accès dans Accessibilité et mets l’app à la corbeille. [Emplacement des fichiers locaux](apps/gestes-pave/README.md#local-data). Aucun envoi de données, aucune extension noyau, aucun micrologiciel à installer. Les captures USB et les journaux de développement ne sont pas publiés. [Comment signaler un problème](SECURITY.md).

Ce projet indépendant s’appuie sur le [travail de Scott Lamb](https://github.com/scottlamb/macos-trackpad-companion/tree/519edcd56295d1b037afd0c1bef3a39482660866). Licences [MIT](LICENSE-MIT) ou [Apache-2.0](LICENSE-APACHE). Il n’est affilié ni à Amazon, ni à Telink, ni à Apple.
