# Privacy

## Mac app

LidSwitch has no app telemetry and sends no passwords, API keys, tokens, account identifiers, power state, or session data.

Alongside the preferences and automatic resume data below, LidSwitch keeps an inert migration record and a bounded, owner-only session history. Root-owned state records the helper version, current acknowledgement, settings needed for restoration and private `0600` ledgers limited to the newest 64 session UUIDs to prevent replay. The menu bar app reads only metadata and the public status. Root-owned `0644` administrator receipts contain a random transaction UUID, operation, state, outcome, reason and an optional session UUID. These receipts contain no account, device, command or power history.

The helper reads local power state through IOKit and macOS's local power-preference domain. It uses `pmset` only for privileged setting mutations and does not contact a network service.

The menu bar app uses the lid switch and, in Follow lid angle mode, local hinge readings. It keeps the display preference, a pending brightness level for recovery and the most recent confirmed zero-brightness time in your local preferences. It does not store a history of angles.

The app saves your **Mute on lid close** choice locally. While the lid is closed, it checks the default sound output and tracks which devices it muted in memory. It never records audio, accesses the microphone or saves audio device identifiers.

## Power sources and recovery

LidSwitch remembers which power sources you selected. Battery protection and
automatic resume start off. If you enable **Resume automatically**, macOS
registers a login item for your account. It watches for the installed app to
exit and can reopen it quietly. The app keeps the chosen sources, boot and
session identifiers and selected sleep timer values in a private local file.
The app and login item use empty, private lock files to identify running
instances. No process IDs are saved in those files.
Turning off **Keep Mac awake**, choosing **Quit** or setting a timer cancels
automatic resume and removes the login item.

The helper saves the original idle timer for each selected source in its
private recovery record. If a newer timer is kept, the public status reason
can identify the affected source or both sources. It does not include the old
or new number of minutes. The app can read the current timers locally to
check the result.

## Website and GitHub

The public website uses Vercel Web Analytics for aggregate traffic and download intent. GitHub records release download counts. Those public services are separate from the Mac app.
