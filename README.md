<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/supersocks/dark.svg">
  <img src=".github/supersocks/light.svg" alt="Three fingertips swiping right on a wired trackpad, in ASCII" width="420">
</picture>

# Gestes Pavé · Amazon Basics USB trackpad gestures for macOS

**Scroll with two fingers and switch Mac desktops with three on an Amazon Basics USB trackpad.**

Gestes Pavé is an experimental menu bar app for the wired Telink `248a:8278` revision `0105`. Apple silicon only.

<p>
  <a href="#is-my-touchpad-supported"><img src="https://img.shields.io/badge/macOS-27.0%2B-4268ad?style=flat-square" alt="macOS: 27.0+"></a>
  <a href="#is-my-touchpad-supported"><img src="https://img.shields.io/badge/USB-248a:8278-4e6476?style=flat-square" alt="USB: 248a:8278"></a>
  <a href="https://github.com/iamsupersocks/amazon-basics-trackpad-macos/releases/tag/v0.2.0"><img src="https://img.shields.io/badge/release-0.2.0-00786b?style=flat-square" alt="release: 0.2.0"></a>
</p>

<p><strong><a href="https://github.com/iamsupersocks/amazon-basics-trackpad-macos/releases/download/v0.2.0/Gestes-Pave-0.2.0-macOS-arm64.zip">Download Gestes Pavé for Mac (ZIP) →</a></strong></p>

<p>
  <a href="#is-my-touchpad-supported">Check your model</a> ·
  <a href="#install-and-try-your-first-swipe">Install</a> ·
  <a href="https://github.com/iamsupersocks/amazon-basics-trackpad-macos/releases/tag/v0.2.0">Release notes and checksum</a> ·
  <a href="bench/README.md">USB bench</a> ·
  <a href="README.fr.md">Français</a>
</p>

</div>

> **Before installing** — Apple silicon, macOS 27.0 minimum. Tested on one wired unit and one Mac. The public ZIP is **ad hoc signed, not notarized**. It has no verified developer identity. Gatekeeper may block it. You can [build from source](#build-from-source) instead. Keep a second pointing device available during setup: the app takes exclusive control of this USB pad while running.

## Is my touchpad supported?

The label on the box isn't enough. Check **System Information → USB**, or run this read-only check in Terminal:

```sh
ioreg -r -n amazonbasics_touchpad -l -w0 | grep -E '"(USB Product Name|USB Vendor Name|idVendor|idProduct|bcdDevice)" = '
```

| USB field | Required value | Decimal, if shown |
| --- | --- | ---: |
| Vendor / product name | `Telink` / `amazonbasics_touchpad` | — |
| Vendor ID | `0x248a` | 9354 |
| Product ID | `0x8278` | 33400 |
| Device release | `0x0105` | 261 |

Connect just **one** matching pad. This is not a universal Windows Precision Touchpad driver, a Bluetooth utility, or a replacement for Apple's built-in trackpad support. Other revisions, Intel Macs and earlier macOS versions are not validated. Do not edit the identifiers to force a match.

## Install and try your first swipe

1. Download the [ZIP](https://github.com/iamsupersocks/amazon-basics-trackpad-macos/releases/download/v0.2.0/Gestes-Pave-0.2.0-macOS-arm64.zip) and [SHA256SUMS](https://github.com/iamsupersocks/amazon-basics-trackpad-macos/releases/download/v0.2.0/SHA256SUMS) into the same folder. In that folder run `shasum -a 256 -c SHA256SUMS`. Expect `OK`. This checks the file against the release, not the publisher's identity.
2. Expand the ZIP and move **Gestes Pavé.app** to **Applications** before opening it. Quit other trackpad bridges. If macOS blocks launch, do not disable its protections. Use the source build below or review [Apple's app safety guidance](https://support.apple.com/en-us/102445).
3. Open the app and look for **✋ in the menu bar**, not a Dock window. Select **Open Accessibility Settings…**. Only if you trust this software, add that copy of Gestes Pavé in **Privacy & Security → Accessibility**, then choose **Retry**. It needs this permission to post pointer, scroll and keyboard events. It does not ask for a password, install a kernel extension or require `sudo`.
4. Create two desktops in Mission Control. From the first, try **Control + Right Arrow** on the keyboard. If that works, move three fingers together about 3 cm to the right, then lift **all** fingers. Swipe left to return. You can add the app to **General → Login Items** if you want it to start at login.

The menu is in French when French is the preferred language and in English otherwise. In French, **Réessayer** means Retry and **Mettre en pause** means Pause.

## Gestures and shortcuts

| On the USB trackpad | What the app sends |
| --- | --- |
| Move one finger; physical press with one finger | Pointer movement; press, drag and release |
| Slide two fingers | Scrolling, with inertia |
| Three fingers **right** / **left** | `Control + →` next desktop / `Control + ←` previous desktop |
| Three fingers **up** / **down** | `Control + ↑` Mission Control / `Control + ↓` App Exposé |

**Spaces are desktops, not tabs or the Command-Tab app switcher.** These are discrete keyboard shortcuts at the end of a swipe, not an interactive animation that follows your fingers. The app does not change macOS settings. A four-finger swipe can also meet the same threshold. Pinch, rotation and tap handling come from the upstream engine; behavior varies by application and has not been validated everywhere.

**Pointer speed** changes live. **Scroll speed** takes effect after Pause → Resume. A physical click suppresses a duplicate tap. A physical press starting with multiple contacts is withheld until the button comes up.

## Troubleshooting

| Symptom | First check |
| --- | --- |
| The pointer moves but gestures do nothing | Look at the ✋ status. Mouse reports alone do not prove multitouch. Check the exact revision and Accessibility permission. |
| Keyboard shortcuts do nothing either | Check Keyboard → Keyboard Shortcuts → Mission Control. Enable the corresponding actions. Make sure a desktop actually exists in that direction. |
| A second swipe does nothing | Lift all fingers between swipes. The app deliberately ignores a second motion during one continuous touch. |
| Trackpad stays in mouse mode after reconnect | Close other bridges, unplug and reconnect this pad, then use Retry if offered. If stuck waiting, Pause → Resume runs a fresh check. |
| Pad stops responding | Use the built-in pointer, select Pause or Quit. If release is unconfirmed or the app crashed, quit the app and reconnect the USB cable. |
| Accessibility stopped working after an update | Check the installed copy in Accessibility. An ad hoc build may need fresh approval. Do not grant unrelated apps access. |

**Remove it:** Quit Gestes Pavé, remove it from Login Items if added, revoke Accessibility and move the app to Trash. [Local settings, logs and manual cleanup](apps/gestes-pave/README.md#local-data).

## Build from source

Use an Apple silicon Mac with Xcode and Rust installed. Tested with macOS 27.0, Xcode 27.0, Swift 6.4 and Rust tooling 1.93.1. Start from the release tag so code, lockfile and dependency notices match.

```sh
git clone --branch v0.2.0 --depth 1 https://github.com/iamsupersocks/amazon-basics-trackpad-macos.git
cd amazon-basics-trackpad-macos
bash apps/gestes-pave/kit/build.sh
IDENTITE=- bash apps/gestes-pave/kit/sign.sh
bash bench/verify.sh
open target/gestes-pave-kit
```

Move the resulting `.app` to Applications as above. Building and testing do not take control of a USB device. Cargo may fetch pinned crates on the first build. Use `OFFLINE=1` with a populated cache. Use these commands rather than bare `cargo run`: the repository also retains the upstream generic companion, which is not the Amazon-specific app.

## Why does this work?

The device advertises two boot-mouse interfaces. In a controlled Linux test, one `SET_PROTOCOL(1)` on interface 0 changed the stream from **237 touch reports and no mouse reports** to **590 mouse reports and no touch reports**. A software USB reset followed by native reconfiguration restored touch. On Mac, subscribing *before* one targeted reset let the probe capture a fresh device service and read 2,898 touch reports in a 60-second run. This does not prove which requests macOS actually sent.

Read the [full bench notebook](bench/README.md), [USB protocol and failure cases](probes/apple-gestures-usb-probe/README.md) and [app architecture](apps/gestes-pave/README.md). Offline tests use fixed examples; the original captures remain private. The app does not upload data or check for updates. Please [report problems](SECURITY.md) without raw input or system dumps.

## Credits and licensing

Derived from [Scott Lamb's macos-trackpad-companion](https://github.com/scottlamb/macos-trackpad-companion/tree/519edcd56295d1b037afd0c1bef3a39482660866). This independent distribution adds the Amazon-specific USB probe, Rust bridge, replay and swipe logic, menu bar app, build kit and bench documentation. It does not redistribute Apple drivers or device firmware.

[MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE), at your option. [Third-party notices](THIRD-PARTY-NOTICES.txt). Not affiliated with or endorsed by Amazon, Telink or Apple.
