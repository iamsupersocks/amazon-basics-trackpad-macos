# Gestes Pavé — menu, engine and USB probe

[Installation](../../README.md) · [Français](../../README.fr.md) · [Test record](../../bench/README.md) · [Probe details](../../probes/apple-gestures-usb-probe/README.md)

The app runs in the logged-in user's session. It does not need a privileged helper, an installer package or a network service. Quitting is intentional: it must **not** be relaunched by a keep-alive policy. Login is optional. Only one copy should be installed.

## Processes and states

| Component | Responsibility | Does not do |
| --- | --- | --- |
| `gestes-pave` (Swift/AppKit) | Menu, local preferences, event-access preflight, lifecycle and status | Open the USB device or synthesize input |
| `amazon-gestures` (Rust) | Validate reports, recognize gestures, post input through CoreGraphics, watch for stalls | Install a driver or change keyboard shortcuts |
| `apple-gestures-usb-probe` (Swift/IOUSBHost) | Check identity, reset or wait, read both interfaces, restore matching on exit | Post keyboard events or save traces in the menu's streaming mode |

The menu starts only the helpers in its bundle. No shell is used. It checks Accessibility before launch; the engine checks again before live use. No permission means no device access by the app. A per-user lock prevents parallel sessions. The probe streams ID 4 frames to the engine through a pipe, never through the menu.

- **Waiting** means no compatible connection yet. **Ready** means two reads are armed. Only a valid Tip contact makes the state **Active**.
- **Pause** requests a clean stop. **Resume** or **Retry** starts a fresh session on the present device. Speed presets are applied from the menu, not macOS defaults.
- **Quit** drains the engine before the normal application exit. The supervisor also handles termination signals. Its engine receives EOF when the menu disappears; the probe sees a closed output pipe when the engine disappears. A failed cleanup still warrants a cable reconnect.

The private process protocol uses French keywords regardless of UI language. The engine writes `etat attente`, `etat reinitialisation`, `etat arme`, `etat actif`, `etat restitution`, `etat permission` and `fin VERDICT CODE` as applicable. The menu can send `curseur NUMBER` on the engine's stdin. Separate readers drain status and diagnostics. Partial UTF-8 lines are assembled before parsing. A generation counter discards stale callbacks.

## Connection and recovery

1. On launch or explicit Retry/Resume, `--service reset --wait-seconds 18` subscribes before attempting **one** software reset of a single, strictly identified device. Only the matching device on the same USB location with a **new** registry identity may return. A reset is not a firmware update.
2. No device (3) or unplug (20) may start `--service wait` with the probe's `--wait-forever --recover-present`. A clean new publication takes the fast path. A pad already present or a missing/empty registry snapshot triggers one delayed check after 600 ms. It rechecks the original service, location and unique inventory before a single bounded reset. An untrustworthy snapshot cannot authorize a recovery. No periodic re-enumeration loop runs while the pad is absent.
3. Three consecutive automatic restarts without reaching Active exhaust the retry budget. Deliberate stops, missing permission, competing instances, unconfirmed restoration and terminal reset errors never trigger a retry. The reconnection rules have offline tests; physical reconnect timing is still experimental.

The engine closes stale touches after 2 seconds without input. A stalled producer is detected after 15 seconds before arming or 3 seconds after arming; heartbeats distinguish silence from a dead producer. A mouse-only stream is returned to macOS rather than kept indefinitely. The one-finger pointer and two-finger scroll use the existing gesture engine. Three or more active contacts use the [separate swipe recognizer](../../src/amazon.rs) rather than the synthetic DockSwipe backend.

## Local data

| Location | Content |
| --- | --- |
| `~/Library/Application Support/Gestes Pavé/config.toml` | Menu-managed cursor and scroll sensitivity (default 25 and 20). Saving replaces this file. |
| `~/Library/Logs/Gestes Pavé/gestes-pave.log` | Local diagnostics, status, timestamps and counts. Rotates once at 1,000,000 bytes. Treat both files as private. |
| `~/Library/Caches/gestes-pave` | Per-user menu lock. |

For a complete reset, quit first, remove any login entry, move the app to Trash, revoke Accessibility and move these three directories to Trash. Do not remove locks while a companion is running. The app does not upload data. Standalone USB diagnostics can print raw contacts; keep their output private.

## Source kit

`bash apps/gestes-pave/kit/build.sh` compiles from the repository root with the locked Rust dependencies, runs both Swift self-tests and Cargo tests, and builds `target/gestes-pave-kit/Gestes Pavé.app`. `IDENTITE=- bash apps/gestes-pave/kit/sign.sh` signs from the inside out with an ad hoc identity. It does not notarize or install. Keep any personal signing identity outside public builds.

`bash bench/verify.sh` checks the resulting bundle with no USB access. For a first installation, drag the app in Finder or use `bash apps/gestes-pave/kit/install.sh` (`--user` selects the current user's Applications folder). This script does not use sudo, replace an existing install, start the app or create a login item. For updates, quit first and keep a backup outside Applications. Revert by quitting and putting the previous copy back in the same location.

For maintainers, `python3 apps/gestes-pave/kit/package.py` produces a ZIP and `SHA256SUMS` from a cleanly built ad hoc bundle. It checks the signature, architecture, expected file list and selected metadata. Review the archive separately before distribution. The icon in `kit/Trackpad.png` is rendered from `kit/Trackpad.svg`. The build sets stable archive permissions and remaps build paths; identical compiler output across Xcode versions is not assumed.
