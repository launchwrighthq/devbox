# A waiting run joins the targets it skipped once they answer, and an old client says so

Date: 2026-11-15
Status: draft
Subject: a run that waits with no grant probes again, every 30 s, each listed target it skipped
at selection, and joins one that has become eligible; and `devbox verify` names a client older
than the version its checkout pins

This spec continues `docs/targets.md` section 4 and
`docs/specs/2026-11-13-late-binding-queue-design.md`. The late-binding queue joins every
eligible target at selection, and never looks again at a target it skipped.

## 1. Why

MEASURED 2026-11-15, from samples every 30 s on the hosts of one deployment: for minutes a run
queued on one host whose cores were mostly busy, while other hosts stood nearly idle with no
queue. That run never joined the idle hosts.

The grant lines the client prints, read from agent transcripts, give three
shapes of a run that waited on one target alone:

| Line | Cause |
|---|---|
| `queuing on <t> (--target <t>)`, granted after minutes | the caller pinned the target. Intended, and out of scope |
| `queuing on <t> (the last run of this worktree was here): no usable queue estimate`, granted after a minute with no `also queued on` | the other targets were not joined at all |
| a run queued on one host for minutes while others idled | not attributed: no transcript line names it |

Selection runs once. `devbox_select` reads the probes and prints one `skip` line per target that
is not eligible. A target can be skipped for a reason that lasts seconds: a probe that missed
its 3-second connect or its answer budget on a loaded host, a health record a few seconds past
its age limit, or the unreachable cache, which keeps a failed probe's verdict for
`DEVBOX_UNREACHABLE_SECONDS` (60 s) and so skips that target for every run that starts in the
next minute. A run that skipped a target then waits on the others until one grants, however
long that takes, while the skipped target stands idle.

The same transcripts show the clients in use. On the laptops of one deployment, many worktrees
ran a client several releases older than the one their project pinned, out of their own
`node_modules/`. A worktree keeps the client it installed until its dependencies are installed
again, and nothing tells the developer or the agent that it is old.

## 2. The decision

- **D1. A waiting run probes its skipped targets again.** While no join has a grant, the client
  probes, every `DEVBOX_REJOIN_SECONDS` (default 30, a key of `.devbox.env`, 0 turns it off),
  each target of `DEVBOX_TARGETS` that it neither joined nor refused for good. The probe is the
  one selection uses, and the unreachable cache is not read for it.
- **D2. An eligible target is joined at once.** A target that the new probe finds eligible, by
  the rules of `docs/targets.md` section 4, is joined like any other: its lane lock, then its
  queue in hold mode. The first grant still wins, and every other join ends as today. The client
  prints `==> devbox: <t> answered again, so this run joins it too`.
- **D3. Some skips are final.** A target skipped for the gate password, its pinned host key,
  another protocol, its image not satisfying `DEVBOX_REQUIRES`, or a `never` verdict is not
  probed again: none of those changes within a run. `--target` joins nothing else, as today.
  Since 4.3.0 a forced target whose estimate is not `now` costs one probe of the other deployed
  targets, for the one hint line of `docs/targets.md`; the run still joins the forced target
  alone. A forced target that fits now probes nothing else.
- **D4. The grace and the ceiling keep their rules.** During the affinity grace nothing is
  probed again; the first pass comes after the grace. `DEVBOX_MAX_QUEUE_WAIT` still counts from
  the first join, so a late join never extends the wait.
- **D5. A client older than its pin says so.** `devbox verify` and `devbox run` read the client
  version the checkout pins: the `@launchwrighthq/devbox-client` entry of the root
  `package.json` (a tag `#vX.Y.Z`, a `refs/tags/vX.Y.Z` URL or a plain version), or the
  `devbox-client` requirement of `pyproject.toml`. When the running client's `VERSION` is lower,
  they print one line before selection and go on:
  `==> devbox: this worktree runs devbox-client 3.0.0, and the checkout pins 3.3.1; install the dependencies again`.
  A pin they cannot read prints nothing. It is a warning, never a refusal.
- **D6. No protocol change.** Both parts are client-only. The release is a minor.

## 3. What this does not do

- It does not move a run that is already granted.
- It does not join a target that `--target` excluded.
- It does not update a worktree's dependencies. D5 names the gap; the developer or the agent
  installs again.

## 4. Done means

| ID | Requirement, in one plain sentence | How to check it | Level |
|---|---|---|---|
| D1 | a run with no grant probes each skipped, non-final target again every `DEVBOX_REJOIN_SECONDS`, without the unreachable cache | a test with a fake target that fails its first probe and answers its second finds a second probe within one interval | merged |
| D2 | a target found eligible on a later probe is joined, and the first grant still wins | the same test finds the late target granted, its line printed, and the first target's join ended | merged |
| D3 | a target skipped for the password, the host key, the protocol, the image or `never` is never probed again, and `--target` joins nothing else, probing the others once only when it queues | a test per reason finds one probe only | merged |
| D4 | nothing is probed again during the affinity grace, and the ceiling still counts from the first join | a test with a grace and a ceiling | merged |
| D5 | verify and run print one line when the client is older than the checkout's pin, and nothing when the pin is absent, unreadable or not newer | a test per pin shape: the package.json tag, the tag URL, a plain version, the pyproject requirement, and none | merged |
| D6 | `DEVBOX_PROTOCOL_VERSION` is unchanged | `tests/test-version-agreement.sh` | merged |
| R1 | `README.md`, `packaging/client/README.md` and `docs/targets.md` section 4 describe the probe while waiting, `DEVBOX_REJOIN_SECONDS` and the version line | a reviewer reads them | merged |
| R2 | `DEVBOX_REJOIN_SECONDS` is a key `devbox-config` reads and checks, refused with exit 2 when it is not a whole number | a config test | merged |
