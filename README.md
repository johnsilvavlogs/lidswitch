# LidSwitch

LidSwitch is a native macOS menu bar app that keeps your Mac awake while its lid is closed. Turn on **Keep Mac awake** and choose whether it works **Plugged in**, **On battery**, or both.

LidSwitch `0.8.0` (build `35`) is a candidate for macOS `26.7.3` (`25G342`), macOS `27.2` (`26B123`) and compatible later patches in those two lines. A patch such as `26.7.4` (`25G429`) can use the same helper after fresh checks. Earlier versions still require the exact macOS builds listed in their [release notes](https://github.com/johnsilvavlogs/lidswitch/releases).

LidSwitch dims the **Built-in display** to 0% when you close the lid while **Awake** and brings it to 100% when you reopen it. External displays keep their brightness.

- **Follow lid angle** is the default. The screen fades as the lid moves through the last 75° of travel. Pause partway and the screen holds its level. Reverse direction before closing and the screen returns to your original brightness. If you use the brightness keys or slider, your setting takes priority until you close the lid or start a new tilt from fully open.
- **On close and open** switches directly between 0% and 100%. LidSwitch also uses this behavior if the angle sensor is unavailable.
- **Off** leaves brightness to you. The brightness choice is independent of the keep-awake switch. **Options** shows the latest time LidSwitch confirmed 0% with the lid closed.

**Mute on lid close** is on by default. While **Awake**, closing the lid mutes the current sound output. Reopening restores sound if LidSwitch muted it. An output you already muted stays muted. You can change mute yourself while the lid is closed or turn this option off independently of brightness. Volume levels and the microphone stay unchanged.

Turn on **Resume automatically** once to start now, at login and after an interruption. LidSwitch checks that the login item starts, even after an update. When it reopens quietly, it verifies the helper and your sleep settings before starting a new session.

- **First setup.** Wait for **Awake** before closing the lid. **Paused** tells you when the session will resume. **Off** leaves sleep to macOS.
- **Choose when it runs.** Select **Plugged in**, **On battery** or **Both** in one click. LidSwitch saves the choice.
- **Leave it running.** Close the panel. LidSwitch continues in the menu bar. Turning off **Resume automatically** keeps a running session until it ends. Turning off **Keep Mac awake**, choosing **Quit** or setting a timer also cancels future starts.
- **Set a timer.** After setup, choose **15 min**, **1 hr** or **2 hr** to start a timed session on a selected source. The **•••** menu has durations from 1 minute to 4 hours. While a session is on, choose a duration to set its end time. The timer continues while paused. If the power source changes before setup finishes and ends the awake session, **Keep Mac awake** turns off. Choose a timer again on a selected source. **Change** resets it from now. The × cancels the timer and leaves the switch on.
- **Switch quickly.** Option-click the menu bar icon to start or stop. If a direct switch is unavailable, the panel opens. In the panel, click anywhere on the **Keep Mac awake** row or press Command-K. Escape closes the panel.

You can turn the switch off or quit while the helper is still answering. A delayed request cannot start protection once it expires or the helper sees that you cancelled it. If the reply gets lost, LidSwitch checks with the helper and verifies your Mac’s sleep settings. If you see **Waiting for helper**, LidSwitch checks again automatically. If you chose **Quit**, the app closes once it verifies that sleep is restored. Choose **Stay Open** to cancel the quit while the checks continue. If the helper restarts while writing a status update, it checks the saved session and your Mac’s power settings before reconnecting or restoring sleep.

With the panel closed, the app listens for power and status changes. It checks more often if the status becomes uncertain. Opening the panel, waking your Mac or changing power sources refreshes the app. Every new session starts with a fresh check.

If you see **Session ended**, keep the lid open. LidSwitch checks the previous session and your sleep settings automatically, even with the panel closed. **Restore Sleep** is available in the panel or in Options during this check. With automatic resume on, a verified expiry can start a fresh session. If your settings changed elsewhere, LidSwitch leaves them alone and stops automatic resume.

Opening LidSwitch from Finder or Spotlight brings up the controls, even when the menu bar icon is hidden. Closing the window leaves the app running. Click the icon in the menu bar or in Thaw to reopen it. You can show the icon again in **System Settings → Menu Bar → Allow in the Menu Bar**.

## Safety model

- Protection starts off by default. Battery operation and automatic resume each require an explicit choice. The login item runs only for your account and the selected sources. If macOS asks, allow LidSwitch under **System Settings → General → Login Items & Extensions**.
- First setup installs helper version `35` into the root-owned `Current` release directory and removes old startup artifacts. macOS may ask for administrator approval during setup, updates, repairs or removal. Ordinary switching and quitting use the installed helper.
- **Keep Mac awake** starts protection on a selected, known power source after live state and bundle checks pass.
- The app begins one authenticated process-bound raw-XPC session. The helper chooses its same-boot monotonic deadline, capped at 30 seconds, and the app renews every 8 seconds.
- The compiled helper validates the enrolled caller identity, exact live process tuple, session UUID, private recovery authority, power source, build, and native power-preference state.
- The helper applies power changes only on state transitions. It has no `StartInterval` loop.
- Moving between selected power sources keeps the session active. Moving to an unselected source restores normal sleep. A paused request resumes on a selected source. An ordinary session ends when the app exits.
- Quitting, app death or lease expiry ends the session and restores the settings LidSwitch changed. The helper can correct a lost override once for a verified session. A failed verification keeps new sessions off. An unknown power source cannot extend a lease.
- A bounded owner-only local history records normalized start, acknowledgement, renewal, and end reasons without telemetry or secrets.
- LidSwitch saves the original timers for the selected power sources, including zero. If a timer changes from 10 to 0 during the session and someone later sets it to 7, LidSwitch keeps 7. It can still turn off its override and restore the other timer when it can verify ownership.
- If a reading is missing or contradictory, keep the lid open. **Recovery required** means the helper has saved the evidence and cannot yet confirm safe restoration. Check again with **Restore Sleep**.

Upgrading from an earlier LidSwitch version requires one helper update. After that, the app and helper independently check the current macOS version and build. A later patch must have the same major and minor version, a higher patch number, and a higher numeric build in the same build series. The helper checks power, sleep settings and recovery records before changing anything. A different macOS line needs its own reference build. Unsupported versions keep protection off and still allow authenticated sleep restoration. Compiling the Swift package requires macOS 14 or later.

## Repository

- GitHub: <https://github.com/johnsilvavlogs/lidswitch>
- Releases: <https://github.com/johnsilvavlogs/lidswitch/releases/latest>
- App target: `Sources/LidSwitch`
- Shared wire/recovery model: `Sources/LidSwitchCore`
- Native helper target: `Sources/LidSwitchHelper`

## Build and test without launching

Portable source, release-identity, and website checks are ordinary repository
commands:

```bash
npm run release:identity:check
npm run release:identity:test
npm run scan:secrets:test
npm run validate:site
```

Swift compilation and XCTest use the descriptor-held launcher described in
`docs/VALIDATION.md`. The two Swift wrapper pathnames reject direct execution;
the retired legacy bundle builders also fail closed. A release build uses only
the installed Apple Command Line Tools. Local XCTest uses the installed free
Xcode runtime because Command Line Tools do not ship XCTest. Neither lane uses
`xcodebuild`, an Apple account, a paid license, or a paid service, and neither
launches the app or changes live power state.

The session suite covers selected-source transitions, battery renewal, original timer restoration, persistent preference migration, stable boot-session identity, current acknowledgement, heartbeat starvation, commit-boundary races, expiry, reboot mismatch, terminal-generation replay, app-death rollback, override drift, abnormal helper recovery, malformed and symlinked state, unknown power, restore failure, bounded diagnostics, zero baselines, and event-driven launchd configuration.

## Package without launching

```bash
# First: after the manager-owned held `release-candidate` build has sealed its
# source manifest and toolchain, create its immutable envelope receipt. Then
# package from that one retained release-output directory without rebuilding:
RELEASE_OUTPUT=/private/tmp/lidswitch-swift.RETAINED/release-output
PACKAGE_PARENT="$(/usr/bin/mktemp -d /private/tmp/lidswitch-package.XXXXXX)"
/usr/bin/python3 -I -S -B script/capture_immutable_build_envelope.py \
  --source-commit "$(/usr/bin/git rev-parse HEAD)" \
  --source-manifest script/source_snapshot_manifest.jsonl \
  --held-build-wrapper script/run_swift_build_safely.sh \
  --swift /Library/Developer/CommandLineTools/usr/bin/swift \
  --release-output "$RELEASE_OUTPUT" \
  --output "$PACKAGE_PARENT/build-envelope.json"
/usr/bin/python3 -I -S -B script/assemble_manual_adhoc_candidate.py \
  --envelope-receipt "$PACKAGE_PARENT/build-envelope.json" \
  --release-output "$RELEASE_OUTPUT" \
  --output-root "$PACKAGE_PARENT/candidate"
```

This is a zero-cost local path: it uses only macOS `codesign` with identity
`-`, `hdiutil`, `ditto`, and `shasum`. It does not use Xcode, an Apple account,
Developer ID, Team ID, notarization, a paid CI provider, or any network service.
The assembler copies the two already-built bytes once into a fresh private
candidate root, signs them ad hoc, creates one compressed DMG, extracts it,
and publishes/validates the immutable app and package manifests. It prints the
candidate manifest and DMG paths on success. The retired `build_dmg.sh` and
`validate_dmg.sh` scripts continue to fail closed and are not release commands.

This project does not currently have a Developer ID identity. The DMG is not notarized; first launch requires the documented manual **Open Anyway** approval. Do not describe it as App Store distributed or notarized.

## Controlled live canary

Automatic CI and the `full-release` gate never launch LidSwitch or enable `SleepDisabled`. A live canary is a separate, explicit profile after all simulations pass.

The manual canary interrupts protection. It requires an installed, verified candidate, **Resume automatically** off and an explicitly started session. It checks the live state, simulates a crash and verifies restoration with no automatic restart. Test automatic restart separately. Follow the full prerequisites and bound invocation in [Validation](docs/VALIDATION.md) and [Operations](docs/OPERATIONS.md).

## Installed files

```text
/Applications/LidSwitch.app
/Library/LaunchDaemons/com.johnsilva.lidswitch.helper.plist
/Library/Application Support/LidSwitch/Current/LidSwitchHelper
/Library/Application Support/LidSwitch/Current/helper-version
/Library/Application Support/LidSwitch/Current/enrollment-policy
/Library/Application Support/LidSwitch/applied-state
/Library/Application Support/LidSwitch/helper-status
/Library/Application Support/LidSwitch/terminal-generations
/Library/Application Support/LidSwitch/recovery-reservations
/Library/Application Support/LidSwitch/recovery-proof
/Library/Application Support/LidSwitch/session-authorization.lock
/Library/Application Support/LidSwitch/administrator-transaction-{uuid}.receipt
~/Library/Application Support/LidSwitch/activation-lease
~/Library/Application Support/LidSwitch/session-history.json
~/Library/Application Support/LidSwitch/automatic-resume
```

Recovery records are private `0600` files. The app checks their metadata and reads the public status and enrollment policy. Only the helper interprets private recovery records. The user activation-lease file is migration/diagnostic residue and cannot authorize the helper. The old `~/Library/LaunchAgents/com.johnsilva.LidSwitch.login.plist` and root `lidswitch-helper` shell script are legacy residue and must be disabled, unloaded, and removed before activation.

## Privacy

The Mac app has no telemetry and sends no passwords, tokens, account identifiers, or power data. The public website uses Vercel Web Analytics for aggregate traffic; GitHub records release downloads. See `docs/PRIVACY.md`.

## License

MIT. See `LICENSE`.
