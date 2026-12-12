# App improvement plan (December 2026)

Status: living plan. Items marked done are merged on `main` with every CI check green; none of them is
released yet, and none has been tried on a phone, a radio or a real desktop window unless it says so.

The plan came from an audit of the Flutter app in `app/` (performance, storage safety, desktop and
release packaging, backup, diagnostics). Work lands in batches of three or four pull requests that touch
separate files, each merged only after its checks pass.

## Done

| PR | What changed |
| --- | --- |
| #330 | Clearing node PINs no longer deletes the other keys in secure storage (SARNEG words). |
| #331 | Chat drafts save after a pause in typing (1.5 s) instead of on every key, and at once when leaving the chat or the app. |
| #332 | Long chat histories are encrypted on a background isolate, so saving does not stall the screen. |
| #333 | History save safety: a file that cannot be read is no longer renamed aside, an interrupted restore finishes on the next start, and the app says when new messages are not being saved. |
| #334 | In the background, after 5 minutes without the radio, reconnect tries are a minute apart instead of 20 s (battery). |
| #335 | Desktop windows stop at 400 x 600; the Mac window reopens where it was left. |
| #336 | The shell, Map and SOS tabs rebuild only when what they show changes; Ctrl/Cmd+1..5 switch tabs. |
| #337 | The drafts restart test waits for the history load instead of a fixed number of event-loop turns (was flaky on CI). |
| #338 | Universal (Intel and Apple Silicon) Mac disk image in CI; `scripts/app-macos-notarize.sh` for a Developer ID build. |
| #339 | Windows installer (per-user, upgrades in place), Visual C++ runtime bundled, "GhostWave" in the exe's details. |
| #340 | Google Play app bundle (every ABI) with debug symbols; signed with a Play upload key once one exists. |
| #341 | `app/README.md`: the packages and what signing each needs. |

| #342 | Map tiles name the real app version to tile servers. |
| #343 | An error log kept on the device (Settings, Error log). |
| #344 | The backup also carries the trip plan, look, alerts, SARNEG words, field tests and coverage walks. |
| #345 | This plan. |
| #346 | Release script: counts on from the GitLab-only releases; ships the installer and disk image. Released as app 0.1.0-dev.47. |
| #347 | Coverage walks, trip trails and waypoints export as GPX and KML (Google Earth). |
| #348 | Mesh health screen (Status, heart button): a verdict in words, nodes heard, delivery rate, signal of direct neighbours. |
| #349 | Daylight theme: dark text on white, high contrast, always a solid page. |
| #350 | Coverage squares: every walk binned into a fixed grid of about 150 m on the map, best result per square. |
| #351 | Relay count on received direct messages (firmware and protocol 1.17). Needs a firmware release to reach boards. |
| this PR | Tools screen (Me, Tools) with every tool in one list and a Get started checklist; progress bars give screen readers a number. |

## Looked at and not done

- **Lazy long lists.** The long lists already use Flutter's lazily built list view; rewriting them would
  gain almost nothing.
- **Releasing the Android wake lock between reconnect tries.** Without it the retry timers stall while
  the phone sleeps. #334 makes the tries rarer instead.

## Next, in order

1. **Node pictures in the backup.** Photos are left out today (a backup is meant to stay small).
   Optional, if a size cap and a clear setting are acceptable.
2. **Obfuscated Play builds.** `--obfuscate` on the app bundle, after a full test pass on an
   obfuscated build (anything that relies on type names would break).

Done since the last update: firmware 0.1.0-dev.18 with the relay count (#353), and the USB cable
link: the node serves the app on its console port next to Bluetooth, and the app connects over USB
on macOS, Windows, Linux and Android (`docs/CLIENT_PROTOCOL.md` §10). It needs firmware dev.19.

## Needs the owner

- **Signing.** Mac: paid Apple Developer account and a Developer ID Application certificate (then run
  the notarize script). Windows: a code-signing certificate. Google Play: an upload key added as the
  `ANDROID_UPLOAD_KEYSTORE_*` secrets, and the Play Console listing (Data safety form, screenshots).
- **Hands-on checks** (nothing above has been verified this way yet):
  - Android phone: update to a build with these changes; type in a chat, leave, come back (draft kept);
    turn the radio off for 10 minutes with the app in the background, then on (reconnects within a
    minute); make a backup and restore it on a second phone (trip plan, theme, field tests, walks and
    SARNEG words come back).
  - Mac: open the disk image, drag the app to Applications, start it (right-click, Open while unsigned);
    drag the window small; quit and reopen (same place).
  - USB: plug a board into the Mac and into an Android phone (OTG cable), connect, chat, unplug
    and plug in again (it reconnects).
  - Radios: a message across one or more relays shows the right count; a coverage walk, then the
    squares and the KML file in Google Earth; Mesh health on a live mesh; the Daylight theme outdoors.
  - Windows: run the installer on a PC without the Visual C++ redistributable; start, upgrade over the
    previous version, uninstall (data kept).
