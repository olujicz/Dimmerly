# Changelog

All notable changes to this project will be documented in this file.

The format is based on Keep a Changelog, and this project adheres to
Semantic Versioning.

## [Unreleased]

### Fixed
- Dimmerly no longer opens a blanking error alert behind the lock screen, where it could not be closed.
- In the direct download, switching Local Control off and straight back on could leave it off, with Settings reporting that another app was using its port.

## [1.6.0] - 2026-12-16

### Added
- The direct download adds Local Control, an optional way for other apps on your Mac to read and set display brightness. It is off by default. Turn it on in Settings › General › Local Control. The App Store edition doesn't include it.
- Each app has to ask first. Dimmerly shows the name the app gives itself and, when it can identify it, the program behind the request. Nothing is allowed until you choose **Allow**. **Remove** ends an app's access, and turning Local Control off pauses every approved app.
- When an approved app has a developer signature Dimmerly can check, the signature is checked on every request, so a copied key alone doesn't work from another program. Other programs, including general tools such as `curl`, are protected by their key only. The prompt and the list tell you which applies.
- Other user accounts, web pages and other computers are refused. Local Control can't stop software in your account that changes Dimmerly's saved settings or acts through an approved app, or software with administrator rights.
- A burst of connections is much less likely to shut an approved app out of Local Control, and an app whose approval reply was lost can collect its key again for a minute.
- The direct download adds monitor standby for **Turn Displays Off**, so a monitor keeps its signal and wakes on any key or click. It is for Apple Silicon Macs with the Philips PHL 276E8V or the ANMITE monitor, one or two of them. With any other or a built-in display, the whole setup uses normal display sleep. Choose **Test Standby…** in Settings › Displays to turn it on. Until a monitor passes, nothing changes.
- With standby on and every monitor tested, the Idle Timer also locks the Mac and uses standby. With such a setup it can also follow the macOS display sleep timer; this is off by default.
- If a monitor can't be confirmed awake after standby, Dimmerly keeps trying and says so in Settings, with **Wake Monitors Now** and **Stop Waiting**. Until the monitor answers or you confirm that the picture is back, **Turn Displays Off** and the Idle Timer, set to **Sleep & lock**, lock the Mac and then dim the screens. If the Mac can't be locked, the screens stay on.

## [1.5.1] - 2026-11-26

### Added
- The direct download adds HiDPI for external displays below 4K, including 1080p and 1440p monitors. In Settings › Displays › HiDPI, choose **Turn On…**, authorize the change with an administrator password, and restart your Mac. Then choose a HiDPI size to have macOS render at twice the resolution for sharper text.
- To remove the sizes Dimmerly added, choose **Turn Off…**, authorize the change, and restart again. Dimmerly leaves existing display overrides from other apps in place. The shared macOS HiDPI preference stays enabled after you turn HiDPI off for a display.

### Changed
- With **Escape key only** enabled, use the menu to restore a dimmed display while another display is still on. When every display is dimmed, press Esc to wake them. With **Escape key only** disabled, you can click a dimmed display to wake it while another display is on.

### Fixed
- A brightness, warmth or contrast change made just before a monitor is unplugged is saved with that monitor and is back when it reconnects, even under a different display ID.
- The moon button beside each display wakes the way Settings says (Esc only, ignore mouse movement), including right after launch. Before, only the main dim action followed those settings.
- The widget button and the Control Center dim toggle report a failure when Dimmerly could not dim anything (no display to cover, or the wake input could not start). Before, they reported success and the toggle looked like nothing had happened. Dimming displays that are already dimmed still counts as success.
- The Sleep Displays shortcut fails with an error when Dimmerly could not dim anything, as the widget and Control Center already did. Before, Shortcuts showed success. Translated in every shipped language.
- VoiceOver names the display on each per-display dim and restore button ("Dim DELL U2720Q"), and the hint says the display turns black instead of promising minimum brightness. Translated in every shipped language.
- Settings says so when Use Current Location fails for a reason other than permission, and offers Try Again or manual entry. Before, an unexpected system error, or a fix that never arrived after repeated "location unknown" errors, left the row silent. A request waits 30 seconds after the first of those errors, or gives up after three. Translated in every shipped language.
- The warmth readout under each display's slider writes the colour temperature the way your language does ("4.500 K" in German, "4 500 K" in French) instead of always "4500K". VoiceOver says "kelvins" with the same number, and still says "automatic" while Auto Warmth is setting it.
- If Location Services is off when you press Use Current Location and you turn it on while Settings is open, the request now starts instead of waiting forever. Clearing the saved location also clears the warning.
- A monitor unplugged in the middle of a preset transition is saved with the values the transition was heading to, not a half-way frame.
- The colour temperatures beside Auto Warmth, in the menu bar panel and in Settings, follow your language's number format, and VoiceOver reads them as kelvins.
- The VoiceOver hint on each display's dim button says how to wake it (Esc, or any key) instead of "press again". Translated in every shipped language.
- Schedules missed while Dimmerly was not running apply when it starts: after a Mac that was off overnight boots, the newest trigger crossed since Dimmerly last ran (up to 24 hours back) takes effect instead of being skipped. Turning a schedule back on also applies its trigger from earlier the same day, as the setting always promised.
- The help for "Ignore mouse movement" now says scrolling still wakes the screen, which it always did; only pointer movement is ignored. Translated in every shipped language.
- A display row you expanded in the menu bar panel stays expanded when you turn Auto Warmth off, and the panel still opens collapsed.
- The idle timer no longer blanks displays while a video, presentation or other app is keeping the display awake. It blanks once that stops, if you are still idle.
- A Day preset applied by a schedule shortly before sunrise is no longer undone a few minutes later when Auto Warmth resumes. The sunrise transition continues from the warmth on screen instead of jumping back to the night tint (and a sunset transition likewise never moves back past it).
- Dimmerly stops reading monitor values over DDC and syncing the built-in backlight while the displays are asleep or dimmed by Dimmerly, so it no longer pokes a sleeping monitor every few seconds. It resumes on the next check after wake.
- Schedules keep their once-a-day bookkeeping straight after you change time zone while Dimmerly is running, instead of using the zone from when it launched. Auto Warmth and sunrise/sunset schedules also stay on the right day when the saved location is far from your time zone's meridian (they used to report night in the afternoon).

## [1.5.0] - 2026-11-14

### Added
- The direct download now updates itself. Choose Check for Updates… in Settings > About or in the menu bar icon's right-click menu, or let Dimmerly check automatically; it asks before it does. A check downloads a small file from GitHub and sends no system profile. If you're on 1.4.2 or earlier, download this version once by hand. The App Store edition still updates through the App Store.

### Changed
- Settings explains why your current location isn't available: Location Services is off, or Dimmerly's access is denied or restricted. It links to System Settings > Privacy & Security > Location Services instead of opening System Settings without saying why.
- The menu bar panel is easier to read with Increase Contrast or Reduce Transparency, with stronger separators, slider ticks and badges. Small status text is a little larger. The hardware brightness warning in Settings is a plain line with a warning icon instead of a tinted box.
- The Blank and Mute buttons next to each display are easier to click.
- The preset the panel was opened for has an outline as well as a fill, and VoiceOver reads it as selected.
- VoiceOver reads Auto Warmth once, says "automatic" on the warmth slider while Auto Warmth is on, and announces a shortcut conflict when you record one.
- Settings reopens on the pane you last used.
- On macOS 15 through 25 the menu bar panel uses the standard system background.

### Fixed
- A brightness, warmth or contrast change made just before quitting, logging out or updating is saved instead of lost.
- Presets and schedules that can't be read are always kept aside. Before, once one unreadable copy had been set aside, later unreadable data wasn't kept, and the next save lost it.
- Opening Dimmerly from Finder or Spotlight while its menu bar icon is hidden, or behind the camera housing, opens Settings. Before, nothing happened. The widget, Open Brightness Preset and `dimmerly://open` do the same when the icon can't be reached.
- On macOS 27, the menu bar icon is highlighted while a panel opened from Spotlight, Shortcuts or the widget is showing. Closing the panel from inside no longer clicks the menu bar icon.
- A widget button whose request Dimmerly can't read reports the failure right away instead of after five seconds.
- Stored timing and color temperature settings are kept within their allowed range. A polling interval of 0 can no longer keep Dimmerly busy polling monitors.
- In Serbian, the idle timer description uses the right plural form for every number of minutes.

## [1.4.2] - 2026-11-05

### Fixed
- The menu bar panel grows with its content. Turning on Auto Warmth while the panel is open no longer pushes Settings… and Quit Dimmerly out of view.

## [1.4.1] - 2026-10-31

### Changed
- Settings now tells apart a monitor that blocks hardware control from one that was reached but never answered. The second case shows a hint to unplug the monitor from power for a minute, which is what revives a locked-up DDC/CI controller.
- The widgets and the Control Center button say "Dim Displays" or "Turn Displays Off" to match what the button is set to do in Settings. The Display Dimming toggle in Control Center always dims, so it shows the real state instead of switching back off after the displays sleep.
- The menu bar panel asks before it deletes a preset, replaces a preset's saved settings, or switches a monitor to another input. The input menu marks the active input with a checkmark that VoiceOver reads.
- Preset shortcuts in Settings have a visible clear button and a VoiceOver label that names the preset. Renaming a preset focuses the name field, Escape cancels, and clicking away saves.
- Action names are the same everywhere: the Shortcuts tab, panel and menus all say "Turn Displays Off" or "Dim Displays", and the panel footer reads "Settings…" and "Quit Dimmerly". Settings checkboxes and options use sentence-style capitalization.
- Settings panes have a fixed width and fit their content. Percentages, coordinates and schedule summaries follow your language's formatting.
- Keyboard shortcut hints and the rename and delete buttons in Settings are easier to see, and controls for a turned-off display are dimmed once instead of twice.

### Fixed
- A DDC/CI monitor keeps the brightness it has when Dimmerly starts, hardware control is turned on, or the monitor is plugged in, including a level set with the monitor's own buttons while Dimmerly wasn't running. Dimmerly no longer pushes its saved level or 100% over it. Brightness set below 10% on the monitor itself is no longer raised to 10%.
- One preset or schedule that can't be read no longer erases the rest. Entries a version of Dimmerly couldn't read are kept aside and come back once a version that understands them runs again.
- Turning off automatic color temperature after a relaunch restores your earlier warmth instead of the night tint.
- Keyboard shortcuts start working as soon as Accessibility access is granted, without opening Settings or relaunching, and stop if access is removed.
- Recording a shortcut ends when you click elsewhere, so global shortcuts no longer stay paused.
- The shortcut recorders in Settings catch every key combination, including the default ⌥⇧⌘D. Giving a preset the main shortcut now shows the conflict instead of leaving the recorder waiting for a key.
- Pressing Return while naming a new preset saves it instead of turning the displays off.
- Monitors that support volume but not mute show a plain speaker icon instead of a mute button that does nothing.
- A schedule no longer applies again when Dimmerly relaunches shortly after it ran.
- Each monitor is probed once when Dimmerly starts or a monitor is plugged in, so slider changes to other monitors aren't held up.
- Plugging in a display while the displays are turned off covers it too, instead of waking everything with an unrelated error.
- A widget or Control Center button for a deleted preset reports that the preset is missing instead of silently doing nothing.
- On macOS 27, tapping the widget or running Open Brightness Preset opens one Dimmerly panel instead of two.

## [1.4.0] - 2026-10-29

### Added
- Added an opt-in experimental native-brightness setting for external displays in the direct-download build. It is off by default and falls back to software brightness if a native write fails; monitor-model compatibility is still unverified. Existing DDC/CI controls are unchanged.

### Changed
- The download disk image now opens to an installer window that shows where to drag Dimmerly, has a Dimmerly volume icon, and is a little smaller.

### Fixed
- Animated presets preserve display settings they do not specify, including low native brightness and brightness changes reported during warmth transitions. Hardware brightness writes apply only to displays with an explicit brightness target, even when a transition is interrupted.
- Disconnecting one monitor during hardware discovery no longer discards results for other connected monitors. Changing brightness control ownership also preserves unrelated volume, contrast, mute, and input-source reads.
- Reject ambiguous Apple Silicon monitor matches to avoid sending hardware controls to another identical display.
- Detect supported monitor controls independently when a display does not answer brightness reads.
- A slow or unresponsive monitor no longer delays slider and preset changes. Dimmerly now waits for each monitor to answer before reading it again.
- Dragging a slider in the menu bar panel redraws only the display rows, not the whole panel.
- Manual location accepts coordinates written with your region's decimal separator, such as 48,85.
- The right-click menu, monitor feature list, input source labels, location VoiceOver label, and several Settings help texts now appear in your language.
- Recording a preset shortcut no longer reports a conflict with a preset that has since given up that shortcut.
- Clicking the widget outside its buttons opens the Dimmerly panel.
- When blanking requires Esc to wake, the wake hint is easier to read, comes back when you press another key or move the pointer, and VoiceOver announces it.
- Settings shows when Launch at Login is waiting for your approval and offers a button that opens Login Items in System Settings.
- A slider no longer jumps under the pointer when a preset or a monitor reading changes its value mid-drag.
- Shortcuts actions and their prompts, menu bar icon style names, and the remaining English-only Settings texts are now translated into every supported language.
- Renamed or deleted presets no longer reappear in Spotlight or Shortcuts when Spotlight rebuilds its index while presets are changing.

## [1.3.0] - 2026-10-04

### Added
- On macOS 26 and later, Control Center and the menu bar offer three more Dimmerly controls: a Display Dimming toggle that stays on while Dimmerly is blanking a display and wakes it when switched off, an Auto Warmth toggle, and an Apply Preset button that applies a preset you choose.
- VoiceOver now reports whether Dimmerly is currently adjusting your displays when it reads the menu bar icon.
- Applying a preset from the menu bar panel briefly shows a checkmark next to it, and the panel's dim icons switch between sun and moon with a short animation. Both stay still when Reduce Motion is on.

### Changed
- On macOS 26 and later, the menu bar panel now uses the system's Liquid Glass background instead of a custom material. Earlier macOS versions keep the existing look.
- Polished the menu bar panel and Settings to match macOS conventions: keyboard shortcuts for the main, Settings, and Quit buttons now appear in their tooltips instead of on the buttons, the "HW" badge is now a small connector icon, the Auto Warmth switch is larger, and Settings labels no longer end in colons.
- The custom menu bar icons are now drawn as symbols, so they stay sharp at every size and match the weight of the system's menu bar icons. The Classic icon loses its faint glow ring.
- The app icon now has its own dark and tinted versions on macOS 26 and later: in dark mode the sun's rays stay white on a deeper blue instead of turning bright blue, and the tinted and clear styles keep the sun easier to see.
- The desktop widget's buttons now follow the system's tinted and clear widget styles instead of always showing blue and orange fills.

### Fixed
- Widget and Control Center actions now open Dimmerly when needed and wait for acknowledgement instead of silently losing taps during startup. Expired requests no longer run on a later launch.
- App Store global shortcuts now work without Accessibility permission. Main and preset shortcuts require at least two modifiers, including Control or Command, to avoid taking over common shortcuts in other apps. Previously saved shortcuts that do not meet this rule must be reassigned in Settings.
- Shortcut conflict messages stay visible after recording ends. App Store shortcuts are temporarily released during recording and restored afterwards, so an existing binding can be recorded again.
- Hardware control status, DDC/CI error messages, the warmth slider labels, and several VoiceOver labels and hints now appear in every supported language instead of always in English.

## [1.2.0] - 2026-09-29

### Added
- Added snap markers to display sliders for selecting common brightness, warmth, contrast, and volume values.
- Added a "Sun (Split)" menu bar icon style, a sun whose disc is half solid and half hollow, echoing the app icon's bright-to-dim mark (seven styles total).
- The default menu bar icon now shows when Dimmerly is adjusting your displays: the sun's rays pull in close to its centre while Dimmerly is dimming, warming, or shifting contrast, and stretch back out once it stops. Changing your laptop's backlight, or a monitor's own hardware brightness, leaves the icon alone, since that setting belongs to the display and outlives Dimmerly.
- Saved presets now appear in Spotlight, so a preset can be found and opened straight from search.
- Added an "Open Brightness Preset" action to Shortcuts, which opens a saved preset in the menu bar panel.
- Menu bar display controls can now be targeted individually from Shortcuts and Spotlight on macOS 15.4 and later.

### Changed
- Per-display Shortcuts now use stable monitor identities instead of numeric display IDs. Existing Shortcuts saved with a display selected must have that display reselected once after upgrading.
- The app icon is now authored in Icon Composer, so on macOS 26 and later it picks up the system's layered mask, shadow, and specular treatment. Older versions fall back to a flattened icon that matches the previous artwork's sizes.
- On macOS 27, Shortcuts actions now run inside Dimmerly rather than in a separate helper process, so they act on the app's current display state.

### Fixed
- Fixed public website deployment after the app icon moved to Icon Composer.
- Preserved saved brightness, warmth, contrast, and per-display presets for monitors that do not report a serial or unit number when upgrading.
- Fixed capability re-probes canceling pending volume, mute, or input-source changes on a connected monitor.
- Fixed delayed slider snapping overwriting a newer preset, schedule, or hardware brightness value.
- Fixed individual display controls exposing an identifier that Shortcuts and Spotlight could not resolve.
- Fixed the Settings and Quit buttons in the menu bar panel not highlighting when the pointer moved over them.
- Fixed full-screen and per-display blanking being able to run at the same time, and displays sometimes staying stuck blanked after a per-display recovery.
- Fixed manual warmth overrides not clearing at the next day/night boundary when set while location was temporarily unavailable.
- Fixed hardware display reads with a legitimate zero maximum (input source, mute, power mode) being rejected as invalid.
- Fixed schedule catch-up replaying every missed trigger after the app was asleep or closed, instead of applying only the most recent one.
- Fixed the Set Contrast and Set Warmth Shortcuts actions accepting out-of-range values instead of reporting an error.
- Fixed inconsistent brightness clamping across preset, hardware-sync, and direct-set code paths so brightness can no longer be set above 100%.

## [1.1.4] - 2026-08-23

### Changed
- Refreshed the public website with a custom domain, consistent navigation and styling, expanded monitor guides, support content, metadata, and a branded 404 page.
- Added privacy-safe Cloudflare Web Analytics to the public website while keeping the analytics token out of the repository.

### Fixed
- Fixed Apple Silicon DDC/CI reads by using the correct read offset and reply length for the display transport.
- Fixed saved brightness, warmth, and contrast being overwritten when a display temporarily disconnects during hot-plug or sleep/wake.
- Fixed stale DDC/CI values from an in-flight read being restored after a display was removed or reconnected under a reused identifier.

## [1.1.3] - 2026-08-03

### Fixed
- Fixed hardware control not becoming available after connecting a display, which previously needed the Hardware Control setting toggled off and on before the display was recognized.
- Fixed hardware display controls staying unavailable after a temporary DDC/CI failure instead of recovering on their own once the failure cleared.
- Fixed built-in display brightness jumping to a stale or default value when a brightness reading failed while displays were being reconfigured.
- Fixed brightness, warmth, and dimming not being restored when only the displays woke rather than the whole Mac.
- Fixed automatic color temperature keeping the warmth from before the screen went dark instead of recalculating for the current time after the display wakes.
- Fixed a queued idle, schedule, or color-temperature check occasionally running just after its feature had been turned off.
- Fixed saved brightness, warmth, and contrast being lost when macOS reconnects a display under a new identifier after waking or being replugged. Values are now stored against the monitor itself, so they are restored instead of snapping back to defaults. Contrast was affected worst, because nothing restored it afterwards.
- Fixed presets saved with per-display values silently skipping a display after macOS reconnected it under a new identifier, so the preset appeared to do nothing for that monitor. Presets that apply one value to all displays were never affected.
- Fixed a display being left completely unadjusted after waking, with brightness, warmth, and contrast staying off until Dimmerly was restarted. macOS clears display adjustments part-way through waking, after Dimmerly had already restored them, and Dimmerly then believed they were still applied. Adjustments are now re-applied once the display has finished waking, and re-asserted periodically so they recover on their own if anything clears them again.

## [1.1.2] - 2026-07-23

### Changed
- Rebuilt the direct-download release with the macOS 26 and Xcode 26.6 toolchain.

## [1.1.1] - 2026-07-21

### Changed
- Simplified display control to Software and Hardware modes. Hardware mode now uses DDC/CI where supported and automatically falls back to software brightness for unsupported displays while preserving software warmth and contrast adjustments.
- Clarified Hardware Control settings and availability messages so unsupported displays and software fallback behavior are easier to understand.
- Improved the contrast of the automatic color-temperature badge across warm and cool display temperatures.

### Fixed
- Fixed the Settings window appearing behind the active application the first time it was opened.
- Fixed display blanking so wake input is captured reliably, does not leak through to the foreground application, and remains recoverable if input monitoring becomes unavailable.
- Fixed App Store builds sometimes removing the black display overlay when the menu-bar panel closed, leaving input capture inactive or inconsistent.
- Fixed queued DDC/CI work and stale polling results continuing after Hardware Control was disabled.
- Fixed display automations targeting disconnected displays instead of reporting that the display is unavailable.
- Fixed duplicate keyboard shortcuts being assigned to multiple presets.
- Tightened DDC/CI packet validation so malformed or mismatched monitor replies are rejected safely.

## [1.1.0] - 2026-07-12

### Added
- Added a right-click quick actions menu on the menu bar icon (Turn Displays Off / Dim Displays, Settings, Quit) for one-step access without opening the full panel.
- Added an Acknowledgements section to Settings > About crediting third-party open-source software used by Dimmerly.
- Added a "Classic" menu bar icon style that keeps the previous monitor glyph, so the earlier look stays available alongside the new default (six styles total).

### Changed
- Redesigned the app icon and the default menu bar icon around a clearer brightness mark.
- Refined Hardware Control settings so unavailable hardware control modes are disabled with clearer fallback guidance.
- Clarified per-display DDC/CI support status and tightened the advanced polling and write-delay controls.
- Control-click on the menu bar icon now also opens the quick actions menu, matching right-click.
- The "Apply Brightness Preset" Shortcuts action now uses a preset picker instead of a typed preset name, so it keeps working after a preset is renamed.

### Fixed
- Fixed the menu bar icon staying visually highlighted after using "Turn Displays Off" to close the panel.
- Fixed hardware brightness control fallback so DDC/CI control is only used when hardware control is enabled and available.
- Fixed display schedules so missed events between app checks are applied in chronological order.
- Fixed keyboard shortcut recording so the recorder reliably receives focus before capturing keys.
- Fixed auto-dim after inactivity so it correctly measures real user inactivity instead of triggering almost immediately.
- Fixed hardware (DDC/CI) brightness control so newly connected or hot-plugged displays are detected without needing a relaunch or a Settings toggle.
- Fixed preset transitions so hardware-controlled displays (built-in backlight, DDC/CI) no longer flash dark partway through applying a preset.
- Fixed the menu bar panel so per-display dim/blank state stays in sync when dismissed by keyboard or mouse input, instead of showing stale state.
- Fixed hardware control so an unreliable volume or input-source control no longer disables hardware brightness for the whole display.
- Fixed a rare case where a display that doesn't support DDC/CI could delay brightness updates on other connected displays.
- Fixed the dim/blank fade so it starts from the display's actual current brightness and warmth instead of flashing to the wrong value.
- Fixed sunrise/sunset schedules and automatic color temperature so times are correct on daylight saving time transition days.
- Fixed built-in display brightness so it no longer jumps up unexpectedly after waking or connecting an external display.
- Fixed error alerts so they no longer pause schedules, auto-dim, or color temperature transitions while shown.
- Fixed preset keyboard shortcuts so they're checked against reserved system shortcuts, and matched shortcuts no longer also type into a focused field.
- Fixed the right-click quick actions menu so it keeps working reliably if the menu bar icon is recreated.
- Reduced unnecessary background work while dragging brightness sliders in the menu bar panel.
- Fixed the "Save Current" preset field so it's focused and ready to type into immediately, and fixed the launch-at-login alert so its message no longer flashes empty while dismissing.

## [1.0.2] - 2026-07-01

### Fixed
- Polished the menu bar panel glass styling so it more closely matches macOS menu surfaces while keeping the window-style panel behavior.
- Restored subtle overlay scrollbars in the menu bar panel and kept scrollbar behavior aligned with the user's macOS appearance settings.

## [1.0.1] - 2026-06-29

### Added
- Added structured GitHub issue templates for bug reports, feature requests, and monitor compatibility reports, making it easier to collect the display details needed to diagnose hardware-specific issues.
- Added Homebrew installation guidance and release-maintenance documentation for direct-download distribution.
- Added GitHub Pages deployment for the public privacy policy and support pages.

### Changed
- Updated release, CI, and documentation workflows so release candidates, App Store smoke builds, public Pages assets, and repository settings are checked more consistently.
- Moved public release documentation into `documentation/`.
- App Store builds now avoid direct IOKit display-name fallbacks while preserving deeper display-name resolution in direct-download builds.
- The menu bar panel now respects the user's macOS scrollbar visibility setting instead of forcing overlay scrollbars.
- Build documentation now includes the App Store scheme build and the aggregate `just check` validation command.

### Fixed
- Fixed widget "Turn Displays Off" handling so duplicate, stale, or unrelated notifications do not dim or sleep displays unless a pending widget command exists.
- Fixed DDC/CI settings so saved control mode, polling interval, and write delay are applied immediately when hardware control is enabled after launch.
- Fixed preset, widget preset, and schedule persistence diagnostics so encode/decode failures are logged instead of failing silently.

## [1.0.0] - 2026-06-22

### Added
- Built-in display support: brightness, warmth, and contrast controls now available for the laptop screen (always shown alongside external displays)
- Hardware backlight control for built-in display (direct distribution only): brightness slider drives the actual backlight via DisplayServices, syncing bidirectionally with Control Center and keyboard brightness keys (~1s polling). Warmth and contrast continue to use gamma tables.
- Per-display adjustment disclosure: each display has its own expand/collapse chevron for warmth and contrast sliders
- Per-display brightness, warmth (color temperature), and contrast control
- Automatic color temperature adjustment based on time of day (Helland blackbody algorithm, ~1900K–6500K)
- Brightness presets with save, rename, and keyboard shortcut assignment (up to 10)
- Smooth animated transitions (~300ms) when switching presets
- Global keyboard shortcuts for dimming and per-preset activation
- Scheduled presets with fixed time, sunrise, and sunset triggers
- Solar calculator (NOAA algorithm) for offline sunrise/sunset times
- Location services integration (automatic or manual coordinates)
- Auto-dim after configurable idle period (1–60 minutes)
- Per-display blanking via moon toggle
- Fade-to-black transition option
- Ignore mouse movement option (wake only on keyboard or click)
- Desktop widgets (small and medium) for quick access
- Control Center integration (macOS 26+)
- Shortcuts app support with 6 actions (set brightness, warmth, contrast, sleep displays, toggle dim, apply preset)
- Five menu bar icon styles
- Launch at login
- Light and dark mode support
- Localized in 11 languages (English, German, Spanish, French, Italian, Japanese, Korean, Dutch, Portuguese (BR), Serbian, Chinese (Simplified))
- Comprehensive accessibility: VoiceOver labels, Reduce Motion support, semantic grouping on all controls
- SwiftLint and SwiftFormat configuration
- Pre-commit hooks for format, lint, and secrets detection (`just setup`)
- GitHub Actions CI with lint and test jobs
- Justfile with build, test, lint, format, and setup commands
- Comprehensive unit tests with injectable mocks
- **DDC/CI hardware display control** (direct distribution only):
  - Real hardware brightness, contrast, and volume control via DDC/CI protocol
  - Audio mute toggle for monitors with built-in speakers
  - Input source switching (HDMI, DisplayPort, USB-C, etc.)
  - Input source picker in menu bar panel (compact dropdown in Display Adjustments section)
  - Apple Silicon support via IOAVService (ARM64) with multi-transport fallback
  - M4 Apple Silicon support via DCPAVServiceProxy for DCP display pipeline
  - Intel Mac support via IOI2CRequest/IOFramebuffer (x86_64)
  - Three I2C transport paths on Apple Silicon, tried in priority order:
    1. IOAVService (standard path, works for USB-C/DP on all Apple Silicon)
    2. IOAVDevice (alternative DCP firmware path, may help for HDMI)
    3. Direct IOConnectCallMethod (last resort, tries raw IOConnect selectors)
  - Retry logic with multiple write cycles per attempt for reliable I2C communication
  - Auto-downgrade to software-only control after 3 consecutive DDC write failures
  - Three control modes: Software Only, Hardware Only, Combined
  - Background polling to detect OSD-initiated changes
  - Debounced writes (100ms) and rate limiting (50ms min interval) to protect monitor MCU
  - Per-display DDC capability probing with cached results
  - "HW" indicator with cable icon on capable displays in the menu bar panel
  - Hardware Control settings section with per-display status
  - Configurable polling interval and write delay
  - Unit tests with injectable DDC mocks (no hardware required)

  **DDC/CI Known Limitations:**
  - Not available in App Store builds (DDC requires IOKit access incompatible with App Sandbox)
  - Built-in HDMI on M1/entry M2 Macs does not support DDC (USB-C/DisplayPort works)
  - DisplayLink USB display adapters do not support DDC on macOS
  - Some EIZO monitors use a proprietary USB protocol instead of DDC/CI
  - Most TVs do not implement DDC/CI (they use HDMI-CEC instead)
  - DDC transactions are slow (~50ms per read/write) — requires debouncing and rate-limiting
  - Some monitors only implement a subset of MCCS commands; unsupported codes are silently ignored
  - Monitors may silently clamp or ignore out-of-range VCP values
  - DDC/CI has no authentication — any process on the system can control the display
  - Monitor OSD changes may take up to one polling interval to reflect in Dimmerly
  - Switching input source away from the Mac's active input will cause "No Signal" until switched back via the monitor's OSD or physical buttons
  - Most monitors only respond to input sources they physically have; unavailable sources are silently ignored

### Changed
- Migrated from ObservableObject/Combine to Swift Observation framework (`@Observable`)
- Adopted macOS Tahoe design patterns across all views
- Improved VoiceOver accessibility across the Settings window
- Improved HIG compliance across Settings and menu bar panel
- Menu bar panel uses compact slider control size (`.controlSize(.small)`)
- Menu bar panel uses overlay scroller style for a cleaner appearance
- Scroll bounce only activates when content overflows (`.scrollBounceBehavior(.basedOnSize)`)
- Removed "No External Displays" empty state — built-in display is always available
- Narrowed SwiftLint scope to shipping code by excluding the local `tools/` research folder
- Extracted gamma math (Helland blackbody, contrast curve, 256-entry LUT builder) from `BrightnessManager` into a new `GammaMath` enum
- Extracted display-name resolution (NSScreen → Apple override plist → EDID/IOKit) from `BrightnessManager` into a new `DisplayNameResolver` enum
- Consolidated three near-duplicate preset/warmth transition methods in `BrightnessManager` onto a single `runTransition(targets:)` helper with per-axis start/end values, cutting ~60 lines of copy-paste
- Replaced `UserDefaults.didChangeNotification` fan-out in `IdleTimerManager`, `ScheduleManager`, `ColorTemperatureManager`, and `PresetShortcutManager` with explicit `.onChange(of: settings.X)` modifiers on the `MenuBarExtra` label plus a one-time `syncManagerStateFromSettings()` at launch; each manager now exposes a single `apply(enabled:…)` entry point and no longer reacts to unrelated UserDefaults writes
- Unified the four per-intent `IntentError.invalidDisplay` declarations into a single `DisplayIntentError` type shared across `SetDisplayBrightnessIntent`, `SetDisplayContrastIntent`, `SetDisplayWarmthIntent`, and `ToggleDimIntent`
- `BrightnessManager` now cancels any running preset/warmth transition when a direct `setBrightness` / `setWarmth` / `setContrast` call arrives, so slider drags during an animated preset apply win cleanly instead of fighting the animation loop
- `ScreenBlanker` dismiss-monitor callbacks now invoke their action inline via `MainActor.assumeIsolated` instead of hopping through `Task { @MainActor in … }`, preserving the grace-period timing guarantee

### Fixed
- Serialized DDC/CI probe, read, and write operations to prevent overlapping hardware transactions on the monitor control bus
- Enforced the DDC/CI write delay between actual queued hardware writes, even after slow reads or probes have backed up the control bus
- Ignored stale DDC/CI poll results when a newer local hardware control change is already pending or visible in the UI
- Fixed menu bar sliders sending redundant brightness, warmth, contrast, and DDC volume writes when syncing from presets, polling, or model updates
- Fixed DDC volume sliders initially showing a default midpoint before the current hardware volume was applied
- Fixed remaining menu bar panel hover and disclosure animations so they fully respect Reduce Motion
- Fixed DDC/CI display matching on M4 Macs: EDID reads now use `IOAVServiceCopyEDID` (DCP firmware path) instead of raw I2C, which is more reliable on M4+ where the DCP display pipeline handles I2C differently
- Fixed DDC/CI response parser accepting bus noise as valid data by adding checksum validation (using host write address 0x50 as seed per DDC/CI spec)
- Fixed DDC/CI hardware brightness control not working on Apple Silicon Macs:
  - Fixed response parser swapping opcode and result code bytes, which caused all valid DDC replies to be rejected
  - Added EDID-based display matching via I2C (address 0x50) for Apple Silicon Macs where the IOKit registry lacks vendor/model properties in the DCPAVServiceProxy parent chain
  - Fixed BrightnessManager not refreshing display DDC flags after async capability probing completed
- Fixed NotificationCenter observer tokens not being stored in BrightnessManager and DimmerlyApp (widget notifications, wake observer)
- Added missing translations for location privacy descriptions (NSLocationUsageDescription) in all 11 languages
- Fixed untranslated temperature format string ("%@K · %@") across all localizations
- Fixed locale-locked time formatting and duplicate localization keys
- Reduced blank-dismiss flash artifacts in dimming/blanking flow
- Disabled full-screen dimming immediately on system wake to prevent screens staying dimmed after unlock
- Launch at Login settings now surface a user-facing error alert instead of silently reverting on failure
- Clarified the location permission prompt to cover both schedules and automatic color temperature
- Moved `CLLocationManager.locationServicesEnabled()` off the main thread (Apple-recommended; the class method can block briefly)

### Changed
- DDC/CI hardware control is now enabled by default in direct distribution builds; automatically falls back to software gamma control for displays that don't support DDC
- Refined DDC indicator in menu bar panel to a subtle HW label with cable icon, replacing the bold blue capsule badge
