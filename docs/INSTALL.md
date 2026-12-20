# Install

## Requirements

- Apple Silicon Mac
- For the `0.7.3` candidate, macOS `26.7.3` (`25G342`) or `27.2` (`26B123`), or a compatible later patch within `26.7.x` or `27.2.x`
- Administrator access to install, update, repair or remove the helper

## Install the manual build

1. Run `sw_vers` and check the release notes for your version and build. Versions through `0.7.2` require an exact build match. A release that supports later patches still checks the build series and live power settings on your Mac.
2. Run `shasum -a 256 LidSwitch.dmg` and compare it with the checksum published beside that release.
3. Open the DMG and copy `LidSwitch.app` to `/Applications`.
4. This build is ad-hoc signed and not notarized. If Gatekeeper blocks it, use **Open Anyway** in System Settings > Privacy & Security.
5. Open LidSwitch. Protection is off.
6. Choose **Install Helper**, **Update Helper**, or **Repair Helper** when offered, then approve the administrator prompt.
7. Choose **Plugged in**, **On battery** or **Both**. For a single session, turn on **Keep Mac awake**. To start now and resume at login or after interruptions, turn on **Resume automatically**. If prompted, allow LidSwitch in Login Items.
8. Wait for **Awake** before closing the lid. You can close the panel. To end protection and future starts, turn **Keep Mac awake** off or choose **Quit**.

When upgrading LidSwitch, approve **Update Helper** once if prompted. Compatible macOS patches within the same line can then reuse that helper. Moving between supported macOS lines may require **Repair Helper**. If you see **Compatibility not confirmed**, keep the lid open and check for a release that supports your version.

Automatic resume starts off. It works with the installed app in `/Applications` after helper setup. Choosing a timer cancels automatic resume. A paused session resumes when you return to a selected power source.

## Remove

Choose **Remove Helper** and confirm. LidSwitch revokes the session, verifies restoration, disables and unloads the daemon, and removes current and legacy helper files. Delete `/Applications/LidSwitch.app` afterward if desired.

If authorization ends before the root transaction publishes its running
receipt, the UI reports that authorization did not start and nothing was
enabled. If the wait times out after a running receipt exists, the UI reports
completion as indeterminate and asks for a status refresh; it never claims that
the still-running root transaction was cancelled.
