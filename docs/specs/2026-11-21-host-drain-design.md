# Drain a host, and restart it

Date: 2026-11-21
Status: implemented on the branch feat/host-drain, uncommitted, with both Definition-of-done commands green; R1 to R3 wait for the release, P1 for a deploy and a real restart.
Subject: the operator takes one devbox host out of service, lets its running gates finish, restarts it and puts it back

Status note: built with no protocol change. `DEVBOX_PROTOCOL_VERSION` and every line format
stay as they are, so this ships as a minor release. The client is unchanged: it already skips a
degraded host and prints the reason, and `devbox status` and `devbox doctor` already show it.
No gate verb was added, and `server/install.sh` needs no change, because it never touches
`/etc/devbox/drain`.

## 1. Why

MEASURED: an operator had to restart shared hosts. No setting stopped new gates on a host, so
the operator waited for an idle moment and raced the next grant. A restart that lost the race
would kill a running gate, and the developer behind it would read a failure that no test caused.

The pool, the watchdog and the client already hold every part a drain needs:

- the pool decides each grant under its lock, on every pass of a queued run;
- the watchdog writes `<epoch> degraded <reason>` to `/run/devbox/health`, with free text
  in the reason;
- every client skips a degraded host with `skipped: degraded (<reason>)`
  (`client/libexec/devbox-targets`, `devbox_select`), waits for an unhealthy target to clear
  (`health_wait` in `devbox-verify`), and `devbox status` and `devbox doctor` print the reason.

## 2. Decisions

- **D1. One root-owned file, `/etc/devbox/drain`.** One line, `<epoch> [<reason words>]`,
  written by rename. It is under `/etc`, never `/run`, so a reboot keeps it: a host that a
  reboot put back into service would take gates before the operator had checked it. Only an
  explicit undrain removes it. A file that does not parse still drains.
- **D2. The library reads it.** `devbox_drain_reason_ok`, `devbox_drain_read` and
  `devbox_drain_text` in `lib/devbox-lib.sh`, so the pool, the runner and `infra/deploy` apply
  one rule. New functions keep the protocol.
- **D3. The reason is safe words.** Letters, digits and `. _ : / + -`, one space between two
  words, at most 100 characters, no comma. The health line joins its reasons with `, `, and the
  runner finds the drain's part by that separator. No quote, glob character or `$`, because
  `infra/deploy` sends the reason over ssh.
- **D4. No protocol change.** The drain reaches every client as a degraded health line whose
  reason is `drained by the operator since <UTC time>: <reason>`.
- **D5. Not a gate verb.** `devbox-runner drain` runs as root on the host, by hand or over the
  operator's root ssh. A client never drains a host, and the gate password, which every
  developer holds, cannot take one out of service.

## 3. The health line

The watchdog reads the drain file after its other checks, which may take 10 seconds each, so a
drain set during a pass is in the line that pass writes.

- A drained host with no fault is `degraded`, with the drain's words as the reason.
- A drained host with a fault keeps the more severe state, and the reason names both, the
  drain first: `degraded drained by the operator since ...: kernel update, disk 97%`, or
  `down drained by the operator since ...: kernel update, docker not answering`.
- The health alert fires on the change from `ok` to `degraded`, as for any fault, so the alert
  channel learns that a host was drained.

**The prompt rewrite.** `drain on` and `drain off` rewrite the line at once. Without it a client
would read `ok` for up to one 30-second pass after `drain on` and send its gate to queue on a
host that grants nothing, and read `degraded` for up to a pass after `drain off`. The rewrite:

- keeps the watchdog's epoch, so the age a client reads is the age of the last real check, and
  a rewrite never makes a stopped watchdog look alive;
- changes only the drain's words, which come first, and the state that follows from them: `ok`
  to `degraded` on `on`, `degraded` with no other reason to `ok` on `off`, `down` stays `down`;
- writes by rename from `.health.drain.tmp`, a temporary file the watchdog does not use;
- writes nothing when no health line exists: only the watchdog starts one.

A pass that read the drain file before the change renames its own line over the rewrite, so the
drain's words are at most one pass late. The pool refuses on the file itself (section 4), so a
client that reads the old line in that window queues on the host and is granted nothing.

## 4. The pool

While the drain file exists:

- **No grant, under either rule.** The check sits under the pool lock, after the head-of-queue
  check, before both rules. It refuses rule 1 of the pressure rule on an empty host too, and
  the token rule's min-wait path: an empty host that granted would be the race the drain ends.
- **Running grants go on.** Nothing reads the drain on a grant that exists.
- **Tickets stay queued.** A run that waits in several queues is granted on another target. A
  run that waits only here keeps its place, and is granted at the undrain, within its own
  ceiling and `DEVBOX_POOL_DEADLINE`. A queued run prints one stderr line that names the drain.
- **`queue-estimate` answers `unknown`.** It keeps the line's format:
  `unknown - 0 <held>/<total> <jobs>/<max> <queued>`, then the admission record, then a detail
  line with the drain's words. `wait` needs a number, and nothing can project when the operator
  lifts the drain. `never` is the certainty that the min exceeds the total: a client turns it
  into exit 8 and names `DEVBOX_MIN_TOKENS` as the fix, which is wrong for a state that ends
  at the undrain. `unknown` is the verdict the pool gives when it will not put a number on a
  wait, and a client ranks it after every number. The `never` check still comes first, because
  it stays true after the undrain.
- **`snapshot` puts no start on a ticket**, so `devbox status` never shows "starts now" for a
  ticket the pool refuses on every pass.
- **`status` and `admission` name the drain.** The status's admission line carries the drain's
  words instead of a rule's verdict. The doctor's admission line is
  `skipped <drain words>, so the pool grants nothing until devbox-runner drain off`: no rule
  runs, and `failed` would name a config key to fix.

## 5. `devbox-runner drain`

```
devbox-runner drain on [<reason words>] | off | status | wait [<seconds>]
```

- `on` refuses a reason that breaks D3 with exit 2, keeps the first drain's time and reason when
  the host is already drained, and exits 1 when it cannot write the file.
- `off` removes the file, and says so when there was none.
- `status` prints, in this order: `drained by the operator since ...` or `not drained: ...` as
  its first line, which a program reads by its first word; the health line; the running grants;
  the queued tickets. The grants and tickets come from `devbox-pool snapshot`, the source
  `devbox-runner status` reads. It exits 1 when the pool gives no snapshot.
- `wait` blocks until no grant runs, or its seconds pass. Idle is two reads of the snapshot,
  `DEVBOX_DRAIN_POLL_SECONDS` (5) apart, that both show no grant: the pool decides a grant
  under its lock and writes it under a second take of the lock, so one read can fall between
  the two. It prints a progress line when the count changes and at least every minute.

| `wait` exit | Meaning |
|---|---|
| 0 | no gate runs on the host |
| 1 | the drain was lifted during the wait, or the pool gave no snapshot 12 times in a row |
| 2 | a usage error, or a host that is not drained |
| 75 | a gate still runs after the seconds; the host stays drained. EX_TEMPFAIL, the code `devbox-pool` gives when it gives up a wait |

## 6. `infra/deploy`

`drain <target> [--reason <text>]`, `undrain <target>`, `drain-status <target>` and
`restart <target> [--timeout <s>] [--yes]`. Each reads the target file through `infra/read.sh`
and reaches `DEVBOX_DEPLOY_HOST` over the operator's root ssh. Every remote command is a
constant from a quoted heredoc. The reason and the seconds cross on stdin, and `bash -c` on the
host reads them with `read`, so the remote shell expands no value. `drain`, `undrain`,
`drain-status` and `restart` join the words no target may take.

**`restart` without `--yes`** reads `drain-status`, prints the plan, changes nothing and exits 4,
the code of a deploy that needs `--yes`.

**`restart --yes`**, and every step that fails leaves the host drained:

1. Drain, with the reason `restart by infra/deploy`, unless the host is drained already.
2. `devbox-runner drain wait` with the time left of `--timeout`, 8100 s by default: the default
   `DEVBOX_GATE_MAX_SECONDS` of 7200 plus the default `DEVBOX_HOLD_PREP_SECONDS` of 900, so a
   gate that started just before the drain ends, or the watchdog stops it, inside the wait.
   ssh keepalives end a dead connection in 60 s, and the wait goes on over a new one.
3. Read `/proc/sys/kernel/random/boot_id`, then `systemctl reboot`. ssh's 255 is the closed
   connection.
4. Wait up to 900 s for ssh to answer with a new boot id. A host whose firmware tests its
   memory and disk controller takes minutes before its kernel starts.
5. Wait up to 300 s for a health line no older than 90 s by the host's clock, the age past
   which a client reads the watchdog as stopped.
6. Undrain, and wait up to 300 s for the health line to read `ok`. A host drained before step 1
   keeps its drain, and the last line says how to lift it.

| Exit | Meaning |
|---|---|
| 0 | done |
| 1 | a step failed on the host: the reboot command, no fresh health line, or no `ok` after the undrain |
| 2 | a refusal |
| 3 | the host did not answer ssh, before the restart or with a new boot id after it |
| 4 | `restart` needs `--yes` |
| 5 | the host did not go idle within `--timeout`, and it stays drained |

**A hypervisor restart** is the operator's own step: `drain`, `devbox-runner drain wait` on the
host or `drain-status` until no grant runs, the stop and start in the provider's console,
`drain-status` until the health line is fresh, then `undrain`. `infra/README.md` holds it.

## 7. What stays as it was

- Reconcile, gc, `gc-rescue`, the collectors and every other watchdog rule run on a drained
  host. None of them reads the drain.
- The probe line, the status reply, the admission record and every gate verb keep their format.
- `server/install.sh` keeps the drain across a deploy, because it never writes the file. Its
  report prints the health line, which names the drain.

## 8. Done means

| ID | Requirement, in one plain sentence | How to check it | Level |
|---|---|---|---|
| D1 | `devbox-runner drain on` writes `/etc/devbox/drain` by rename as `<epoch> [<reason>]`, keeps an existing drain, and refuses a reason with a comma, a quote, a glob or over 100 characters | `tests/test-host-drain.sh` "drain on, off and the file" | built |
| D2 | `drain status` prints the drain, the health line, the grants and the tickets, and exits 1 when the pool gives no snapshot | `tests/test-host-drain.sh` "drain status" | built |
| D3 | the watchdog writes `degraded drained by the operator since <UTC time>: <reason>` for a drained host, keeps `down` and names both reasons beside another fault, and drains on a file that does not parse | `tests/test-host-drain.sh` "the watchdog's health line while drained" | built |
| D4 | the client skips a drained host with the drain's words through the probe line, with no protocol change | the same section feeds the line through `devbox_probe_line` and `devbox_select` | built |
| D5 | `drain on` and `drain off` rewrite the health line at once, keep the watchdog's epoch, and leave a fault and a `down` state as they are | `tests/test-host-drain.sh` "the prompt rewrite" | built |
| D6 | the pool grants nothing on a drained host under pressure and under tokens, on an empty host too, while a running grant and its gate go on, and a queued run is granted after the undrain | `tests/test-pool-drain.sh` sections one to three | built |
| D7 | `queue-estimate` on a drained host answers `unknown - 0 ...` with the drain's words, never `now`, and keeps `never` for a min above the total | `tests/test-pool-drain.sh` "the queue estimate never says now" | built |
| D8 | `devbox-pool admission` is `skipped` with the drain's words, the status's admission line names the drain, and `snapshot` puts no start on a ticket | `tests/test-pool-drain.sh` | built |
| D9 | `drain wait` returns 0 after two idle reads in a row, restarts the count when a grant shows between them, exits 75 past its seconds, 1 when the drain is lifted and 2 on a host that is not drained | `tests/test-host-drain.sh` "drain wait" | built |
| D10 | no gate verb reaches `drain` | `tests/test-host-drain.sh` greps `devbox-gate` and `gate-root` | built |
| D11 | `infra/deploy drain`, `undrain` and `drain-status` send the reason on stdin to a constant remote command, refuse a bad reason, target or option before ssh, and exit 3 for a host that does not answer | `tests/test-infra-drain.sh` "drain, undrain, drain-status" | built |
| D12 | `restart` without `--yes` reads the status, prints the plan and exits 4; with `--yes` it drains, waits, reboots, waits for a new boot id and a fresh health line, undrains and confirms `ok`, in that order | `tests/test-infra-drain.sh` "restart" | built |
| D13 | `restart` exits 5 with no reboot when the host is not idle in time, reconnects a dropped wait, keeps an earlier drain, and leaves the host drained when it does not come back or writes no health line | `tests/test-infra-drain.sh` "restart --yes" | built |
| D14 | `drain`, `undrain`, `drain-status` and `restart` are refused as target names | `tests/test-infra-drain.sh` refuses `targets/restart.env` | built |
| G1 | `DEVBOX_PROTOCOL_VERSION`, the probe line, the status reply and every gate verb are unchanged | `git diff` of `lib/devbox-lib.sh` adds functions only; `tests/test-version-agreement.sh` passes | built |
| G2 | both Definition-of-done commands pass | `bash tests/run-tests.sh` and the shellcheck line of `AGENTS.md` | built |
| R1 | README documents the drain, `drain wait` and `restart` exit codes, and the reserved target names | README "Draining a host" and "`devbox-runner drain wait` and `./deploy restart`" | released |
| R2 | `infra/README.md` documents the restart sequence and the hypervisor path | "Take a host out of service" | released |
| R3 | `docs/pool.md` and `docs/targets.md` describe the drain in admission, the estimate and the health line | `docs/pool.md` section 3.7, `docs/targets.md` section 8.3 | released |
| P1 | a real host drains, finishes a running gate, restarts and comes back in service through `./deploy restart --yes` | a restart of a deployed host, with a gate running at its start | proven |
