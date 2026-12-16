# Dimmerly

Native macOS menu bar control for external-monitor brightness, warmth, contrast,
volume, input source, presets, and schedules—with DDC/CI hardware control and
software fallback.

Dimmerly brings controls that are usually buried in the monitor OSD or split
across System Settings into one native menu bar app. The source and the direct
download are free under the MIT License; the Mac App Store edition is paid.

[![macOS 15.0+](https://img.shields.io/badge/macOS-15.0%2B-blue)](#requirements)
[![Latest release](https://img.shields.io/github/v/release/olujicz/Dimmerly?display_name=tag&sort=semver)](https://github.com/olujicz/Dimmerly/releases/latest)
[![CI](https://github.com/olujicz/Dimmerly/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/olujicz/Dimmerly/actions/workflows/ci.yml)
[![Homebrew](https://img.shields.io/badge/Homebrew-cask-FBB040?logo=homebrew&logoColor=black)](#homebrew)
[![License: MIT](https://img.shields.io/badge/License-MIT-green)](LICENSE)

**[Download latest release](https://github.com/olujicz/Dimmerly/releases/latest)**
· **[Install with Homebrew](#homebrew)**
· **[View screenshots](#screenshots)**
· **[Changelog](CHANGELOG.md)**

```bash
brew tap olujicz/dimmerly
brew install --cask dimmerly
```

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="images/demo/dimmerly-demo-dark.webp">
  <img src="images/demo/dimmerly-demo-light.webp" width="480" alt="Dimmerly's menu bar panel dimming the external display, warming both screens and applying a preset, on illustrated displays">
</picture>

![Dimmerly menu bar panel on macOS](images/image1.png)

## New in 1.6.0

- Local Control in the direct download: apps you approve can read and set display brightness on your Mac. It is off by default; see [Features](#features)
- Monitor standby for Turn Displays Off in the direct download, for Apple Silicon Macs with the Philips PHL 276E8V or the ANMITE monitor. Choose Test Standby… in Settings > Displays to start; until a monitor passes, nothing changes
- The Idle Timer can use standby too, and can follow the macOS display sleep timer (off by default)

See [the changelog](CHANGELOG.md#160---2026-12-16) for the full release notes.

## Why Dimmerly?

- Control multiple displays from a single menu bar panel
- Use real DDC/CI hardware controls where the monitor and connection support them
- Keep settings private and local, with no analytics or tracking

## Features

- Per-display brightness, warmth, contrast, and blanking controls
- Built-in display support where macOS exposes the needed controls
- Experimental native brightness for some external displays in the direct-download build (opt-in, off by default)
- Local Control in the direct-download build (Settings > General, off by default): apps in your user account can read and set display brightness at 127.0.0.1:47321 once you approve them. Other user accounts, web pages and other computers are refused. If the approved app is signed by an identified developer and has the hardened runtime, a copied key alone doesn't work from another program; for unsigned programs and general tools such as `curl` it does, and Dimmerly says so when it asks. Not stopped: software in your account that changes Dimmerly's saved settings or gets an approved app to act for it, and software with administrator rights. Turning Local Control off pauses approved apps; removing an app in Settings ends its access. The API is described in [LocalControlServer.swift](Dimmerly/Services/LocalControlServer.swift)
- Presets for saving and restoring complete display setups
- Global keyboard shortcuts for dimming and presets
- Schedules based on a fixed time, sunrise, or sunset
- Desktop widgets and Shortcuts actions
- Control Center and menu bar controls for dimming, Auto Warmth, and applying a chosen preset on macOS 26 and later
- Optional automatic color temperature changes
- Optional auto-dim after inactivity, or monitor standby on supported monitors in the direct-download build
- VoiceOver labels and Reduce Motion support

## Requirements

- macOS 15 Sequoia or later
- Optional Accessibility permission for global shortcuts in the direct-download build; App Store shortcuts need no permission
- Optional Location permission for sunrise and sunset schedules
- Optional DDC/CI-capable external monitor for hardware controls

## Install

### Homebrew

```bash
brew tap olujicz/dimmerly
brew install --cask dimmerly
```

The Homebrew cask installs the signed and notarized direct-download build with
the full feature set.

### Direct download

Download the latest signed and notarized DMG from
[GitHub Releases](https://github.com/olujicz/Dimmerly/releases/latest).

This is the recommended build when you want DDC/CI hardware controls and display
sleep.

### Updating

The direct-download build updates itself: choose Check for Updates… in
Settings > About or in the menu bar icon's right-click menu, or let it check
automatically. Homebrew installs can use the same in-app updater or a
plain `brew upgrade`. Homebrew compares the version of the installed app, so it
leaves an app that already updated itself alone. Don't use
`brew upgrade --greedy` for Dimmerly. It ignores the installed app's version and
can put back an older release when the Homebrew tap hasn't caught up yet.

### App Store build

Dimmerly is also sold on the
[Mac App Store](https://apps.apple.com/app/dimmerly/id6759058022). Buying it
supports development and the App Store keeps it updated. It is a separate,
sandboxed edition, and its version can trail the direct download. See
[Build Differences](#build-differences) for its capabilities.

### Build from source

See [BUILDING.md](BUILDING.md) for Xcode requirements, build configurations,
test commands, and architecture notes.

## Build differences

| Capability | Direct download | App Store build |
| --- | --- | --- |
| Per-display brightness, warmth, and contrast | Yes | Yes |
| Presets, schedules, widgets, Shortcuts | Yes | Yes |
| Display sleep using macOS system tools | Yes | No |
| DDC/CI hardware monitor control | Yes | No |
| Monitor input switching | Yes | No |
| Monitor standby for Turn Displays Off (Philips PHL 276E8V and ANMITE, Apple Silicon) | Yes | No |
| Local Control for approved apps | Yes, off by default | No |
| Hardware monitor volume and mute | Yes | No |
| App Sandbox | No | Yes |

Use the direct-download build if you want the hardware monitor controls. Use
the sandboxed build when App Store distribution or sandboxing matters more.

## Screenshots

![Dimmerly display settings window](images/image2.png)

![Dimmerly right-click quick actions menu](images/image4.png)

## Usage

### Menu bar controls

Open Dimmerly from the menu bar to adjust each display. The main slider controls
brightness. Expand a display row for warmth, contrast, and, when available,
DDC/CI controls such as volume or input source.

The experimental native-brightness option is off by default. When enabled, Dimmerly
uses native macOS brightness on displays that respond to its native backlight probe;
if a native write fails, software brightness takes over. Other displays keep using
DDC/CI where supported, with software brightness as the fallback. Existing DDC/CI
controls and their setting are unchanged, and non-brightness controls can remain
available when a monitor does not support DDC brightness.

This experiment has not yet been verified across monitor models. If you try it,
you can optionally [report your monitor and connection](https://github.com/olujicz/Dimmerly/issues/new?template=monitor_compatibility.yml).
Dimmerly does not collect compatibility or usage data automatically.

### Presets and schedules

Presets save the current display setup: brightness, warmth, and contrast for
each display. They can be applied from the menu bar, widgets, Shortcuts,
schedules, Control Center, or per-preset keyboard shortcuts.

Schedules can run at a fixed time, at sunrise, at sunset, or with an offset
from sunrise or sunset. Sunrise and sunset schedules can use your current
location or manually entered coordinates.

### Dimming and wake behavior

The direct-download build can put displays to sleep. Dim-only mode keeps the
session visible but darkened, which is useful when you want quick wake behavior
without display sleep.

Wake behavior can be configured for:

- keyboard, click, scroll, or mouse movement
- keyboard, click, or scroll when mouse movement is ignored
- Escape only for stricter dismissal (direct download only)

In the App Store edition, any key or click wakes dimmed displays while
Dimmerly has the keyboard. If another app or macOS takes over (Command-Tab, for
example), the dimming ends on its own rather than leaving a black screen. If a
system overview takes the keyboard and the displays stay dark, click an exposed
Dimmerly overlay to wake them. With only some displays dimmed, click a dimmed
display to wake it. If you had chosen Escape only there, Dimmerly switches to "Ignore mouse
movement" once.

Animated transitions respect the macOS Reduce Motion setting.

### Automation

Dimmerly includes Shortcuts actions for setting brightness, warmth, and contrast,
sleeping or blanking displays depending on the build, toggling dimming, and
applying presets.

It also includes small and medium desktop widgets for quick dimming and preset
access. On macOS 26 and later, you can add Dimmerly controls to Control Center
or the menu bar: **Dim Displays**, **Display Dimming**, **Auto Warmth**, and
**Apply Preset**. Choose a saved preset when configuring Apply Preset.

Display Dimming stays on while Dimmerly is blanking any display. Switching it
off clears that blanking. In the direct-download build's Sleep & Lock mode,
macOS handles display sleep and wake; the toggle returns to off because there
is no Dimmerly blanking session to clear.

Starting with Dimmerly 1.2.0, saved presets can be found by name in Spotlight.
The **Open Brightness Preset** Shortcuts action opens a preset in the menu bar
panel. Use **Apply Brightness Preset** to apply its saved display settings.
Individual menu bar display controls can also be targeted from Shortcuts and
Spotlight on macOS 15.4 and later.

## Known limitations

- DDC/CI monitor controls require a DDC/CI-capable display and connection.
  Some hubs, docks, KVMs, HDMI adapters, DisplayLink adapters, and built-in HDMI
  ports can block DDC/CI commands even when the monitor supports them.
- Experimental native brightness is a separate, opt-in path in the direct-download
  build and is off by default. No external monitor models have been verified for it.
- Monitor support varies by manufacturer and model. Some displays expose only
  brightness, while others also expose contrast, volume, mute, or input
  switching.
- Global keyboard shortcuts in the App Store build need no permission. The
  direct-download build requires Accessibility permission from macOS.
- Sunrise and sunset schedules need Location permission unless you enter a
  manual coordinate.
- Dimmerly stores settings locally and does not sync presets or schedules
  between Macs.

## Privacy

Dimmerly does not collect analytics, usage data, crash reports, or personal data.

The direct-download build can check GitHub for updates. It asks before checking
automatically, and you can turn checks off in Settings > About. A check
downloads a small file from GitHub and sends no system profile. The App Store
build is updated by the App Store.

Local Control, if you turn it on, listens on 127.0.0.1 only and sends nothing
over the internet.

Settings are stored locally with UserDefaults. If you use current location for
sunrise and sunset schedules, macOS Location Services provides the coordinate
used for the calculation. Dimmerly does not send that coordinate to a
developer-owned service.

Read the full [Privacy Policy](https://dimmerly.olujic.in.rs/privacy-policy.html).

## Troubleshooting

### Brightness does not change the monitor backlight

If a display does not show the hardware indicator, Dimmerly is using software
dimming for that display. Software dimming changes perceived brightness, not the
monitor backlight.

Common reasons DDC/CI is unavailable:

- the monitor does not support DDC/CI
- DDC/CI is disabled in the monitor's on-screen menu
- a USB-C hub, dock, KVM, HDMI adapter, or DisplayLink adapter blocks DDC commands
- the display is connected through built-in HDMI on some Apple Silicon Macs

Try connecting the monitor directly over USB-C or DisplayPort and check the
monitor's settings for DDC/CI support. The
[DDC/CI troubleshooting guide](https://dimmerly.olujic.in.rs/ddc-ci-not-working.html)
walks through each check and explains the status Settings shows for each monitor.

### A monitor that supports DDC/CI stops responding

A monitor's DDC/CI controller can lock up and stay silent through cable swaps,
input changes, and an on-screen-menu reset, while the picture keeps working.
Unplug the monitor from mains power for one to two minutes, then reconnect it.
Dimmerly re-probes the display automatically and shows the hardware indicator
again once the monitor answers. A standby power-button press is not enough,
because the controller keeps running in standby.

Run only one DDC/CI tool at a time. Two apps talking to the same monitor
interleave each other's replies and can make a working monitor look broken.

Many USB-C to HDMI cables and adapters have a built-in converter chip that
passes the picture but drops DDC/CI entirely. If hardware controls never appear
through one, use a USB-C to DisplayPort cable or the Mac's HDMI port instead.

### Keyboard shortcuts do not work

In the App Store build, shortcuts need no Accessibility permission. Choose a
shortcut with at least two modifiers, including Control or Command. If a
shortcut is unavailable, choose another combination.

In the direct-download build, global shortcuts require Accessibility permission:

```text
System Settings -> Privacy & Security -> Accessibility
```

Shortcuts start working as soon as access is granted, without a restart. If
the shortcut still does not work, choose a shortcut that is not already
reserved by macOS or another app.

### Displays wake too easily

Open Settings and adjust the dimming wake behavior. Enable "Ignore mouse
movement" if small pointer movement wakes the displays. The direct-download
build can also wake on Escape only.

### Get help

- [Ask a question or share how your monitor works](https://github.com/olujicz/Dimmerly/discussions)
- [Report a bug](https://github.com/olujicz/Dimmerly/issues/new?template=bug_report.yml)
- [Report a monitor compatibility issue](https://github.com/olujicz/Dimmerly/issues/new?template=monitor_compatibility.yml)
- [Review recent changes](CHANGELOG.md)

## Development

Dimmerly is a Swift 6 macOS project with a single third-party runtime
dependency: [MenuBarExtraAccess](https://github.com/orchetect/MenuBarExtraAccess)
(MIT). See [NOTICES.md](NOTICES.md) for its license text.

Useful commands:

```bash
just setup
just format-check
just lint
just test
just build-release
```

Project documentation:

- [BUILDING.md](BUILDING.md) - local build, test, and architecture notes
- [documentation/RELEASE.md](documentation/RELEASE.md) - release process for signed and notarized builds
- [documentation/REPOSITORY_SETTINGS.md](documentation/REPOSITORY_SETTINGS.md) - required GitHub repository settings
- [SECURITY.md](SECURITY.md) - supported versions and vulnerability reporting

## Contributing

Bug reports, focused fixes, and well-scoped feature proposals are welcome.

Before opening a pull request:

1. Run `just setup` once to enable the local pre-commit hooks.
2. Keep changes focused.
3. Add or update tests for behavior changes.
4. Run `just format-check`, `just lint`, and `just test`.
5. Update `CHANGELOG.md` when the change affects users.

Read [CONTRIBUTING.md](CONTRIBUTING.md) and [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)
before participating.

Security vulnerabilities should not be reported in public issues. Follow
[SECURITY.md](SECURITY.md).

## License

Dimmerly is released under the MIT License. See [LICENSE](LICENSE).
Third-party software notices are listed in [NOTICES.md](NOTICES.md).
