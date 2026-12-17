# Install

## Requirements

- Apple Silicon Mac
- macOS `26.7.3` build `25G342` or macOS `27.2` build `26B123` for activation
- Administrator access to install, update, repair or remove the helper

## Install the manual build

1. Run `sw_vers -buildVersion` and choose a GitHub release that lists your exact build before downloading `LidSwitch.dmg`. Build `25G342` requires LidSwitch `0.7.1` or a later release that lists it.
2. Run `shasum -a 256 LidSwitch.dmg` and compare it with the checksum published beside that release.
3. Open the DMG and copy `LidSwitch.app` to `/Applications`.
4. This build is ad-hoc signed and not notarized. If Gatekeeper blocks it, use **Open Anyway** in System Settings > Privacy & Security.
5. Open LidSwitch. Protection is off.
6. Choose **Install Helper**, **Update Helper**, or **Repair Helper** when offered, then approve the administrator prompt.
7. Choose **Plugged in**, **On battery** or **Both**. For a single session, turn on **Keep Mac awake**. To start now and resume at login or after interruptions, turn on **Resume automatically**. If prompted, allow LidSwitch in Login Items.
8. Wait for **Awake** before closing the lid. You can close the panel. To end protection and future starts, turn **Keep Mac awake** off or choose **Quit**.

The helper records the macOS build at setup. If you switch between supported builds, choose **Repair Helper** when prompted.

Automatic resume starts off. It works with the installed app in `/Applications` after helper setup. Choosing a timer cancels automatic resume. A paused session resumes when you return to a selected power source.

## Remove

Choose **Remove Helper** and confirm. LidSwitch revokes the session, verifies restoration, disables and unloads the daemon, and removes current and legacy helper files. Delete `/Applications/LidSwitch.app` afterward if desired.

If authorization ends before the root transaction publishes its running
receipt, the UI reports that authorization did not start and nothing was
enabled. If the wait times out after a running receipt exists, the UI reports
completion as indeterminate and asks for a status refresh; it never claims that
the still-running root transaction was cancelled.
