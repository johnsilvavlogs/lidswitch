# Architecture

LidSwitch `0.8.0` is a SwiftPM menu bar app with four targets:

- `LidSwitch`: UI, inspection, authenticated raw-XPC client, installation, and recovery controls.
- `LidSwitchCore`: shared wire schemas, release identity, bounded file primitives, monotonic clock, boot identity, and compatibility policy.
- `LidSwitchXPCBridge`: the strict C/libxpc request and peer-identity boundary.
- `LidSwitchHelper`: compiled root helper using IOKit power notifications and bounded timers.

## Panel and timed sessions

The status artwork follows the verified display contract. Only a current, active session gets the daylight scene. New helper records must have a complete timestamp and matching boot identifier to count as fresh. The wall clock fallback applies only to older records with neither boot field.

A direct Option-click can turn a verified session off, cancel a paused request, or start on an eligible source. A new timed session or shortcut checks the source again during startup. If power changed to an excluded source, the request ends without arming a later start. Setup and recovery stay in the visible panel. Accessibility presses and app reopen events always show the controls. The panel tracks displayed text, controls, shortcuts, menu contents and accessibility values. A new acknowledgement with identical contents does not redraw the panel. Closing the window releases its subscription.

A timer uses a single cancellable sleep on a continuous clock. It belongs to the current request, including time paused, across source changes. Changing the timer replaces its deadline. Canceling removes the deadline while keeping the request on. Expiry takes priority over a late edit. A background task closes the pending start or stops the current heartbeat. Both the start and renewal paths check the deadline independently, even if the main thread or timer wake is delayed. Ordinary cleanup verifies restoration. The helper still enforces its own short lease and owner checks independently. Timers never authorize setup, revive a failed start or survive quitting the app.

## Automatic resume

Ordinary launches start off. After setup, an explicit **Resume automatically**
request registers one bundled user LaunchAgent with ServiceManagement. Its
label and signed arguments bind the selected power sources. The observer has
no helper client. It observes termination of the installed GUI instance and
checks for a replacement before requesting a quiet launch. Workspace-wide
observation is limited to periods without an owner. Launches require a
matching registration and user record. Logout cancels pending opens.
Short-lived crashes have a bounded retry budget. Healthy operation requires
no polling timer in the observer.

An enabled login item can still fail to launch after an app update. Once
its event handlers are ready, the observer holds a kernel lock for its
source policy and build. The GUI verifies the lock owner's executable and
subscribes to its exit, then rechecks the owner to catch exits during setup.
The lock conveys no power or registration authority.

The GUI allows 20 seconds for startup or for macOS to replace an exited
observer. During a user-requested enrollment or source change, it can
refresh the same enabled job once if the observer never appeared. It
checks the exact saved request and macOS approval again before removal.
Registration remains subject to macOS approval. Off cancels the operation.
A passive launch or an exit after a healthy start cannot register a job.
If startup still fails, LidSwitch stops future starts and leaves a verified
current session alone.

The installed app independently checks the approved source mask, private
`automatic-resume` journal, stored preferences, last helper generation,
selected timer baselines and current power. A detached authenticated
`SNAPSHOT` with a new UUID must show idle and agree with the native readings.
The journal reserves the new UUID before BEGIN and commits it on the first
verified heartbeat. If the process dies mid-handoff, only the predecessor and
that candidate can match. An old projection can identify an interruption.
It cannot prove the helper is idle or replace the live checks.

Explicit Off, Quit, a timer, helper maintenance and Restore withdraw consent.
An ordinary `user-end` does not qualify for automatic restart. Orderly logout
can retain the exact closing UUID. A source edit replaces the registration
only after the old session ends and the new preference is saved. Missing
readings back off and retry without opening an administrator prompt. An
unrelated generation, conflicting registration or changed timer prevents a
new session. The helper never restarts or extends an expired lease.

## Session flow

1. The user prepares helper version `35` in the root-owned `Current` directory. Setup removes legacy login and shell-helper artifacts while protection remains off.
2. **Plugged in**, **On battery** and **Both** each save a complete source policy. A policy change ends the old generation before starting another or waiting for a matching source. The switch, Command-K, a timed start and Option-click all use the same activation path. Only an explicit automatic request can start a new session on relaunch.
3. The app checks the signed bundle, installed helper bytes, enrollment for this app and owner, and launchd state. Independent probes run in parallel between metadata samples. A changed fingerprint invalidates the result.
4. The raw-XPC client and helper authenticate each other. The old user-owned activation lease has no authority. The service uses neither `WatchPaths` nor `StartInterval`.
5. The helper verifies the enrolled caller, process identity, session UUID, power source and settings. It saves both selected timer baselines, including zero, before applying an override.
6. The app saves preferences and negotiates BEGIN off the main thread. Protocol 12 requires every BEGIN to carry a source mask, a monotonic deadline of at most five seconds and the read end of a separate anonymous pipe. The app closes its writer on cancellation, completion, timeout or exit. The helper checks the pipe without reading or waiting. Closure, pending data, an error or expiry can veto activation. A new attempt cannot revive a previous one. An in-flight power change still requires verified rollback. Cancellation waits for the pending exchange before claiming a single cleanup operation. A cancelled start that acquired no authority can confirm idle through an authenticated SNAPSHOT and an independent native read, even when the old status is stale. If the exact END reply is lost after the start worker has finished, a fresh SNAPSHOT can also verify that no session remains. The read runs on a separate connection. The helper holds its authority lock while checking idle, and the app then verifies the selected baselines, live override, source and status independently. A clean preliminary native read allows up to three two-second challenges. A possible power change keeps the full 30-second window. If only the read times out and native power matches, the app keeps the switch locked and checks again after 1, 2, 4, 8 and 15 seconds. While blocked, it continues every 30 seconds using the open panel’s refresh or a single background check. A Quit chosen in the panel stays bound to the same cleanup owner and epoch until verification succeeds or the user chooses Stay Open. A conflicting read cancels the pending Quit and stops the retries. System termination callbacks always finish within the original flow. A later refresh can finish verification for the same owner. No read retries BEGIN or END. The serial heartbeat queue owns power observations and renewal. A fresh, same-boot restart notice for the exact session can prompt a single authenticated reconnect before the next renewal. The client checks the notice again at send time. Early reconnect leaves the original expiry and renewal schedule intact. Reconnecting cannot extend a lease.
7. The app renews every eight seconds with monotonic deadlines. A stable session observes the current status file and native power notifications. It arms the next timer for the earliest renewal, status freshness limit or hard expiry. Loss of the watch or uncertain evidence restores one-second checks. A fresh check gates each write. Stop invalidates pending renewals before beginning cleanup. The helper rechecks its original deadline after native reads, just before the atomic rename of a renewal, and after preparing the reply. The guarded rename commits the renewal. If the helper dies before sending its reply, only a verified live owner on the same boot with matching native power and private state can reconnect up to that committed expiry. Reconnect must also finish within the original grace period. A correction checks the owner and clock again before the suspended power command runs. A missed deadline ends the session and restores its saved settings.
8. The helper parks its one-second timer outside a session. The app refreshes on launch, panel open, wake, source notifications and explicit Refresh. A closed panel stops observing view updates. During a verified session, a renewal reads current power and checks the installation fingerprint without interrupting editing. Expired installation evidence triggers a full inspection in a visible panel. A hidden panel can leave it pending. Missing, invalid or changed evidence returns to ordinary inspection. Opening the panel, requesting Refresh and authorizing a start always use the inspection path. Its periodic presentation timer runs only with the panel open. During recovery a directory notification can request a fresh inspection. The event itself carries no authority.
9. The root-owned private `0600` `terminal-generations` ledger retains the latest 64 terminal session UUIDs. A replay of a listed session cannot reactivate the helper. After verifying metadata and reading the entire file again, the helper reuses only the decoded values of byte-identical applied and ledger records. On startup, unpublished status temporaries can be retired under the exclusive root lock after validating the committed sequence, complete directory inventory, session evidence and native power. Startup then repeats normal recovery checks.
10. Uninstall keeps `recovery-reservations` as a verified empty private ledger so its pair with `terminal-generations` remains structurally complete for reinstall. Builds that previously deleted that inode are repaired only by an explicit install one-shot, only with no runtime or mutable authority present, and only when a canonical terminal `safe-idle` uninstall receipt exactly reconstructs the retained proof and terminal lineage. That receipt is a migration anchor, never session or power-mutation authority.
11. Ordinary Restore and Quit use authenticated XPC. Installation, repair and removal use one staged, verified helper to
    provision the fixed root lock, run one typed recovery intent, require exact
    safe-idle proof, and only then publish or remove generations. The
    administrator shell owns staging/launchd/receipt mechanics only; its mutable
    candidate stage is outside the authority-state directory, and it has no
    power or recovery-state parser.

Helper preparation first provisions or verifies only the fixed lock. After the
administrator proves old writers stopped, native recovery descriptor-migrates
private root-owned `0600` ledgers and recovery proof. It never replaces
malformed or ambiguous history with an empty ledger. The ordinary-user app
treats those files as opaque and consumes the public bounded helper-status
projection plus native power state for readiness.

The legacy no-session migration is a separate state machine. A held
root-directory capability and the same fixed `RootStateLock` first classify a
bounded, stable inventory. Recognized v0.1 history produces a private
`legacy-recovery-journal`, never pristine proof or a guessed UUID. Journal
phases are `prepared`, `native-safe`, and `proof-published`; each transition is
full-synced, atomically published, directory-synced, reopened, parsed, and
identity-verified. Re-entry derives the next action from the journal plus fresh
native reads. Setter-throw-after-mutation, proof publication, quarantine rename,
and final cleanup are therefore idempotent and never reapply `0` or rearm an
override.
The journal parser rejects impossible phase/disposition cross-products. Once a
sessionless migrated proof exists, its bytes are immutable; replay accepts only
an exact native-safe/proof-published journal reason and exact fresh native
values, then advances only the journal/cleanup boundary.
Applied authority has an explicit provenance boundary: only canonical private
process-bound state can authorize a reconnect. New records use schema 4. Schema 2 and historical
four/six-key state are restore-only at every mode and ownership combination;
chmod cannot promote them. Quiesced recovery rejects incompatible completed
proof before any authority mutation, and authorized legacy recovery strips
owner and lease fields before publication. Terminal safe-idle proof, cleanup,
and successful recovery additionally require a fresh global
`SleepDisabled=false`, including no-op or AC-only records.

## End and recovery

A disallowed source, Quit, app death, lease expiry, lost acknowledgement or an invalid session ends protection. A single owned loss of `SleepDisabled` can be repaired while the live peer, allowed power source, private applied state and unexpired generation agree. The helper reserves the recovery budget before changing power and marks it spent after success. A restart cannot replenish that budget. If a bound RENEW sees the first isolated override loss before the safety timer, it returns `override-check-pending` with the existing expiry. This response writes no status, spends no budget and advances no lease. The app refreshes its native display and retries after one second. Only the connected safety timer can recheck ownership, power and expiry and perform the correction. A second loss, changed timer, excluded source or expired lease still ends protection.

An older session’s spent budget can survive a completed rollback. The helper may retire that file only at verified idle, with the latest terminal proof intact, the older session in both private histories, and no applied state, command receipt or migration journal. The two histories remain intact. A reservation, an unknown session or conflicting evidence still blocks a new start.

Only the privileged helper runs bounded `pmset` mutations. It restores the sleep override and source timers it owns and verifies native readback. Unrecognized settings stay untouched. An uncertain setter result blocks another setter. Bounded retries may verify that the command has exited and that settings match, or retry work known to have stopped before any power mutation.

A crash may leave a terminal session with a private applied record even when the Mac has already restored every saved setting. For detached cleanup across boots, the helper requires current-format authority, the expected owner, valid boot identities, the latest terminal UUID, a verified extinct command, valid ledgers and exact native timer readback with `SleepDisabled=0`. It can then finish the terminal record and remove the applied state under the same lock. Unpublished claim files can be retired only after independent proof and descriptor checks. A prior boot cannot reconnect or enable protection.

The app accepts an authenticated terminal reply for its own generation only when the power values match. Otherwise it checks the live state and fresh status within a deadline. When no generation is ending, Quit inspects once before requesting a restore. A repair warning clears only after verified recovery. Closing the panel leaves the session running.

### When a timer changes elsewhere

The session's source selection comes from BEGIN. **Awake** requires a current
claim to that exact session, an allowed source, an active override and a known
zero for every selected timer. A missing or conflicting timer with a current
claim keeps Stop available. The panel cannot authorize a repair.

The on-disk plan precedes every setter. It cannot prove that a write happened.
Only the helper that saw activation succeed and read back the full result can
preserve a newer positive timer while separately restoring another setting.
That observation follows verified lease renewals and expires with the session.
Restart, migration and an ambiguous activation do not acquire it.

The helper records the terminal generation first. It checks the override and
each selected timer separately. For example, a plugged-in timer that went from
10 to 0 to 7 stays at 7. A battery timer still at LidSwitch's 0 can return to
its own saved value. A positive reading relinquishes that timer. Another 0
cannot authorize a new write. A final check while the command is suspended
narrows the race with other writers. macOS can still change between this
check and execution. The helper verifies the resulting values again, without
retrying an uncertain command.

A terminal receipt identifies which timers were left alone, without recording
their values in public status. The app verifies the exact session, known power,
override off and every selected value independently. A missing reply requires
a matching terminal record. If those checks fail, LidSwitch retains cleanup
responsibility and the next check can verify completion without rewriting
settings.

## Contained command cleanup and status projection

The launchd job uses `ProcessType=Interactive`. Lease expiry, power changes and recovery after a dead peer have deadlines even with no live XPC transaction. Background I/O throttling can stall the durable writes those paths require. The idle reconciliation timer remains parked. The job retains crash-only restart and the existing launch throttle.

The helper dates each cleanup claim after acquiring the root lock and reading the receipt. A bounded rollback tick can revisit a confirmed exited child of the same daemon. A second locked check must match the private session, latest terminal entry and exact receipt. Cleanup then rechecks membership, persists the attempt, reaps only an exact exited child and requires fresh proof that the group is empty. It cannot signal a process or repeat an uncertain power change. Startup still observes extinction without reaping.

After an unexpected session end the app waits up to 30 seconds for proof of the same generation. If the helper is still finishing, a read-only check runs every five seconds for up to ten minutes, including when the panel is closed. An intervening session, operation or newer inspection invalidates stale results. Only matching terminal and power evidence clears the warning. Expiry never starts another session.

Every bounded `pmset`/`launchctl` command is direct-exec only. Darwin
`posix_spawn` starts the child suspended; the runner obtains a bounded
`kern.procargs2` argv observation, PID birth tuple, PGID/SID, executable path,
and complete argv fingerprint before persisting a root-private
`contained-process-receipt` in the current authority transaction. Only then is
that exact PID resumed. If receipt persistence fails, the still-suspended exact
PID is killed and synchronously reaped before the runner returns. A normal
exact reap removes the same receipt; timeout and I/O paths refresh that receipt
under a bounded total lifetime rather than create a second handoff.

Every receipt member carries its own PID birth tuple, executable path, and
complete argv fingerprint; a descendant is never assigned the leader binding.
A later unrecorded descendant forces an ambiguity fence without signaling it.
Cleanup claims or retries at an expired foreign owner deadline under the root
lock, then performs at most one signal/reap action outside that lock. Before a
signal it rechecks each recorded PID's birth tuple, executable, complete argv
fingerprint, PGID, and SID. Extinction requires repeated identical empty process-group inventory;
early reap, PID reuse, a new member, PGID/SID mismatch, unreadable inventory,
bounded EINTR exhaustion, ECHILD, or an owner deadline retain the receipt/mutation fence and project
typed `containment-extinction-unproven` state. TERM intent/issued and KILL
intent/issued are separately persisted, so restart takeover never rewinds KILL
or emits a second signal. Each owner-bound nonblocking reap observation is
persisted before `waitpid`. A brief Darwin exit race can hide a direct child's executable or group lookup. The runner rechecks the birth tuple, parent and exit status without consuming the child, then verifies group extinction after reaping. A mismatched executable, identity or inventory keeps the fence in place.

An ambiguous record can only progress through exact reaping or verified extinction. A terminal record left during removal is parsed again, including its exact quarantine when the public name is absent. After a fresh extinction check the helper verifies the same token under lock before finishing removal. A status publication failure cannot erase a durable terminal proof.

If the helper stops between renaming and unlinking a synchronous command receipt, its sole quarantined file may still say `pending`. Recovery verifies the private session, ledger history, original timers and live override, then releases the lock to check every recorded process identity and the complete group. Only verified extinction and unchanged evidence under the lock allow removal. This check never sends a signal, reaps a child or runs a power command.

Public `helper-status` is deliberately not authority. Each authoritative
`HelperControlService`/`RecoveryCoordinator` status change writes a strict root-private
`status-projection-task` in the same root transaction before it is considered
converged. A task contains a token/CAS generation, authority snapshot digest,
session, reason digest, boot identity, immutable public payload times, attempt,
deadline, and next attempt. A single status-only dispatcher hydrates the task
after the recovery transaction, coalesces an identical target, gives a changed target
a newer generation, resets monotonic retry timing safely on boot change, and
performs bounded backoff outside root-state transactions and the containment
queue. A separate root-private monotonic generation watermark survives task
removal and restart, so a later authority never reuses an old generation.
Public writes carry the generation/authority and are serialized by a dedicated
descriptor-held projection lock in the verified support directory. The writer
uses bounded no-follow leaf reads, exact owner/GID/type/link/mode/size checks,
descriptor-relative exclusive temps, `fsync`/`F_FULLFSYNC` data barriers,
directory-entry synchronization, exclusive install or verified swap, and final
reopen/byte/identity proof. It never renames over or unlinks an unverified
same-UID leaf, so an older retry cannot overwrite a later authority snapshot.
Projection directory-entry commits briefly share the authority lock. Payload
writes, flushes and diagnostic waits stay outside it. Inventory accepts changing
payload metadata only for the canonical diagnostic temp, preserving its inode,
ownership, mode, single-link and size checks. Restoration can therefore finish
while a diagnostic writer is paused.
Unsafe, I/O, indeterminate, stale, and equal-generation-conflict
writer outcomes remain typed dirty-task evidence rather than collapsing to
absence or success. The task clears only after an exact public-file write, directory
durability, and reopen proof; retry exhaustion stays as explicit durable work
with no reschedule. The dispatcher owns no setter, lease, authority/session
creation, XPC, or timer work. A failed or ambiguous projection stays dirty and
never causes a power mutation or an authority retry.
The projection lock and its one fixed `helper-status.projection-temp` recovery
leaf are the only recognized projection transaction artifacts. Both are
descriptor-bound, no-follow, mode/owner/GID/link/size checked; a complete
canonical, zero-byte, or partial crash temp is retired only after repeated
descriptor/basename identity checks and a directory durability barrier; a
swapped, linked, wrong-metadata, or oversized artifact is typed unsafe or
indeterminate and is never broadly cleaned up. Retired temp bytes are not
public status or authority; the retained private projection task republishes
the current target. A successful persistent lock does
not block a fresh authority inventory. If a task observes a genuinely newer public generation, the dispatcher receives
that generation from the same locked writer result rather than reopening the
public leaf, then mints a strictly newer private successor.
The retained compiler-excluded legacy runtime status seam is a no-op; it cannot
write `helper-status` or bypass the projection generation fence.

These are source-level invariants. The remaining proof is runtime-only: an
isolated helper/XPC canary must inject inventory races, PID reuse, process
members, failed status writes, and restart timing before any release-readiness
claim is made.

## Local session history

The first heartbeat can read the previous session’s status before the helper publishes the new file. After an authenticated start, the event-driven observer allows one normal polling interval for that first publication before recording a missing status. A fresh match ends that allowance immediately. Power, termination, lease expiry and renewal checks run from the first observation.

The app groups routine renewals into five-minute summaries. At the entry limit, start, failure and stop events take priority over summaries. When the existing history is private and a new summary would be discarded immediately, the writer leaves the file alone. Permission repairs and interrupted writes still pass through the full write and verification sequence. Failed saves share one scheduled retry with exponential backoff. A successful explicit flush cancels that retry.

## Compatibility and packaging

Release identity schema 3 pairs each reference build with a macOS version in `patchBaselines`. The release renderer checks for unique build series and version lines, then generates the app, helper and held build inputs. The installer uses this reference in both the root enrollment policy and launch daemon arguments. The app and helper independently read `kern.osversion` and `kern.osproductversion`. The current build remains the identity for diagnostics, legacy leases and live test receipts.

An exact reference keeps its existing behavior. For any other build, the three-character build prefix and the macOS major and minor versions must match the same reference. Both the build revision and the patch number must increase. Numeric fields must be canonical ASCII. For example, `26.7.4` (`25G429`) resolves to `25G342`, and `27.2.1` with a later matching 26B build resolves to `26B123`. A missing or malformed patch version, a suffixed build or a different version line grants no new activation. A valid reference alone can only support recovery on an unknown OS.

The app verifies the exact enrolled owner, app and helper identities. The helper independently checks the same reference in its launch arguments and enrollment policy before allowing activation. A patch never relaxes the live boot, caller, session, power or rollback checks. Both processes require a readable AC sleep timer in the range the helper can restore, plus the battery timer when selected. The packaged app uses `CFBundleShortVersionString=0.8.0`, `CFBundleVersion=35` and helper version `35`. The helper retains the authenticated raw-XPC Mach service. A `WatchPaths` trigger cannot start a lease.

Automatic gates build, test, sign, mount, and inspect artifacts without launching the app or changing power state. The live canary is separate.

## Built-in display

The GUI observes verified active sessions. An IOPMrootDomain clamshell notification triggers a fresh switch read. A matching Apple hinge sensor supplies optional movement reports. During motion the app briefly samples the current angle and eases brightness toward the latest target. The closed switch takes priority, cancels any fade and sets zero immediately. A slow check while closed corrects drift. A fresh angle reading after a pause preserves the intermediate level. An unavailable angle falls back to the lid switch. Opening reaches full brightness at 75°. If the session ends while closed, the app still handles the pending restore on reopen.

The controller compares panel brightness with its last applied level before each fade frame, on the next sensor update, before a retry and on exit. An external change cancels the fade and its saved restore. A real close or a new tilt from fully open starts a new cycle. A three-degree threshold filters idle hinge jitter while preserving slow motion.

The app resolves DisplayServices dynamically and checks for a built-in online panel at each access. This private API can change with macOS. Missing support never redirects writes to an external monitor. Brightness has no helper, login-item or sleep-setting authority.

## Mute on lid close

The GUI uses the same clamshell switch and verified session as the display. An angle reading alone cannot mute sound. The output preference defaults to on and works independently of the display mode. A session ending with the lid closed defers restoration until the next confirmed open. Turning off the preference or quitting normally releases the app’s mutes.

Core Audio observes the default output while closed. Each newly selected device with a writable main mute control can be muted once per close. The controller verifies the device ID and UID, serializes delayed writes, and yields to manual changes. It never changes volume levels or input devices. Only this process tracks its outstanding changes. After a crash, an existing mute is left alone.
