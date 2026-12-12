# Operations

## Normal use

1. Leave the lid open while setting up.
2. Open LidSwitch. If the icon is hidden, launch the app from Finder or Spotlight. To show the icon again, enable LidSwitch in **System Settings → Menu Bar → Allow in the Menu Bar**.
3. Approve helper installation if requested. This authorization persists for the installed helper.
4. Choose **Plugged in**, **On battery**, or both. Battery operation is initially off.
5. Turn on **Keep Mac awake** and wait for **Awake** with the current power source shown below it before closing the lid.
6. Turn the switch off to restore normal sleep, or choose **Quit** to restore and exit.

Switching between selected power sources keeps protection active. An unselected source restores normal sleep while the switch waits; a selected source resumes protection only while this app remains open with the switch on. Changing source choices safely ends the existing generation before applying a new policy. Both choices off turns the master off.

Quitting, restarting, or losing the heartbeat ends the session. Launching the app again keeps the saved source choices and leaves protection off. Ordinary switching and quitting do not ask for confirmation; setup, repair, updates, or removal may require macOS authorization.

## Panel controls

**Keep Mac awake** is the main switch. **Command-K** operates it, including
turning it off while a status refresh is still running. During first setup,
turning the switch off cancels the requested activation, not the administrator
transaction: setup finishes with Keep Mac awake off. While sleep restoration
is running, wait for its verified result before trying another operation.

**Power sources** stays collapsed until you open it, unless neither source is
selected. Turning the master on or off does not expand or collapse those
choices, so it does not hide a focused source control. Expand the section to
edit the two independent preferences. They persist; activation never does.

An unreadable power, sleep, or installation state offers **Refresh** inline
(**Command-R**) without requesting administrator access or starting a session.
When detached recovery requires **Restore Sleep**, that visible action owns
**Command-K** instead of the disabled master. **Install Helper**, **Update
Helper**, or **Repair Helper** uses **Command-P** when that inline action is
shown. These actions still use the existing controller's safety checks and
authenticated restore or administrator-repair boundary; a public containment
warning alone does not bypass ordinary RESTORE.

## Inspect live state

```bash
pmset -g batt
pmset -g live
pmset -g custom
launchctl print system/com.johnsilva.lidswitch.helper
/Applications/LidSwitch.app/Contents/MacOS/LidSwitch --print-helper-status
```

`helperReportedState` and `helperReportFresh` describe the helper's last published report. The diagnostic command runs in a separate process. Its `sessionActive` and `sessionPending` fields describe only that process. Use the panel to check whether the running app owns a verified session.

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
