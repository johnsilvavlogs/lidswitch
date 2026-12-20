# Operations

## Normal use

1. Leave the lid open while setting up.
2. Open LidSwitch. If the icon is hidden, launch the app from Finder or Spotlight. To show the icon again, enable LidSwitch in **System Settings → Menu Bar → Allow in the Menu Bar**.
3. Approve helper installation if requested. This authorization persists for the installed helper.
4. Choose **Plugged in**, **On battery**, or both. Battery operation is initially off.
5. Turn on **Resume automatically** to start now and at login, or **Keep Mac awake** for this session only. If the panel shows **Login Items…**, allow LidSwitch there. Wait for **Awake** on first setup.
6. Close the panel to leave LidSwitch running. Turn off **Keep Mac awake** to restore normal sleep, or choose **Quit** to restore and exit. Both actions cancel automatic resume.

Switching between selected power sources keeps protection active. On an excluded source, LidSwitch restores normal sleep and shows **Paused** until you return to a selected source. Changing the selection ends the existing session before applying the new choice.

After an update, **Checking the login item…** may appear while LidSwitch verifies that automatic resume can run. You can close the panel. The current **Awake** session continues during this check. LidSwitch retries setup once if macOS still has an older copy registered. If the login item cannot start, the panel tells you that automatic resume is off.

An app crash or missed deadline ends the old session. With automatic resume on, LidSwitch can open quietly and start again once it verifies restoration. With it off, relaunching retains only the source choice. Setup, repair, updates and removal may require macOS authorization.

## Panel controls

**Keep Mac awake** is the main switch. **Command-K** operates it, including
turning it off while a status refresh is still running. During first setup,
turning the switch off cancels the requested activation. Setup finishes
with Keep Mac awake off. While sleep restoration
is running, wait for its verified result before trying another operation.

Choose **Plugged in**, **On battery** or **Both** directly under the switch.
Turning off **Resume automatically** leaves a running session on. Selecting
a timer also removes automatic resume, including after the timer is canceled.
The deadline still counts down while paused.

An unreadable power, sleep, or installation state offers **Refresh** inline
(**Command-R**) without requesting administrator access or starting a session.
When detached recovery requires **Restore Sleep**, that visible action owns
**Command-K** instead of the disabled master. **Install Helper**, **Update
Helper**, or **Repair Helper** uses **Command-P** when that inline action is
shown. These actions still use the existing controller's safety checks and
authenticated restore or administrator-repair boundary. A public containment
warning alone cannot authorize power changes.

## Inspect live state

```bash
pmset -g batt
pmset -g live
pmset -g custom
launchctl print system/com.johnsilva.lidswitch.helper
/Applications/LidSwitch.app/Contents/MacOS/LidSwitch --print-helper-status
```

`helperReportedState` and `helperReportFresh` describe the helper's last published report. The diagnostic command runs in a separate process. Its `sessionActive` and `sessionPending` fields describe only that process. Use the panel to check whether the running app owns a verified session.

On compatible patches, `systemBuild` shows the running kernel and `activationReference` shows the build the helper uses for setup. For example, `25G429` on macOS `26.7.4` uses the `25G342` reference. An `unsupported` reference keeps activation off. Check the release notes before updating LidSwitch. Reinstalling the same version cannot add another macOS line.

`SleepDisabled=1` alone cannot tell you who set it. LidSwitch also needs a
current session, matching helper status and a zero idle timer for each selected
source before it can say **Awake**. A timer you did not select can stay positive.

## If a sleep setting changes

Suppose your plugged-in timer was 10 minutes. LidSwitch temporarily sets it to
0. If you or another app change it to 7 during a verified session, LidSwitch
ends protection and keeps 7. If you selected both sources, it checks the
battery timer separately. A timer that was already 0 needs no reset.

Keep the lid open while LidSwitch checks. If the override is still on, a
reading is unavailable or a timer changes again during recovery, wait for a
verified result. Use **Refresh** to check again. Choose **Restore Sleep** or
**Repair Helper** when the panel offers it. Repeating a request cannot give
the helper permission to write over a newer setting.

If recovery remains unresolved, keep the app open and save the reported
reason and the current readings for both sources. Leave the helper and its
recovery records in place. Do not unload the helper, reset all power settings
or copy a timer from an old record. Those actions can lose the evidence needed
to establish which settings still belong to LidSwitch.

## Legacy residue

The following old components must remain disabled/unloaded until removed:

```text
~/Library/LaunchAgents/com.johnsilva.LidSwitch.login.plist
/Library/Application Support/LidSwitch/lidswitch-helper
```

Helper preparation removes these older components. Do not re-enable them.

Preparation first creates/verifies only the fixed root lock. It does not treat
that as migration authorization. The administrator transaction must boot out
both historical/current writers and prove them absent before the helper may
classify or change legacy state. A source-only or daemon-startup observation
that reports `legacy-writers-not-quiesced` must not be worked around by editing
authority files or running `pmset` manually.

A successful no-UUID migration reports `migrated-idle`, `session=none`, and a
`legacy-migration` reason (or `legacy-migration-superseded` when a positive
timer owned by another actor was preserved). It does not mean the machine was
pristine. If recovery reports required/exit `75`, leave
`original-ac-sleep`, `original-battery-sleep`, `legacy-recovery-journal`, and
their `.lidswitch-delete` quarantines intact for an exact retry. Never set a
timer to `0` to make migration pass and never clear `SleepDisabled` based only
on an old helper, plist, or status file.
