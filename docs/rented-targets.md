# Rented targets

A rented target is a host the client rents per hour, for one checkout, and that deletes itself
when it is idle. devbox supports two: a RunPod CPU pod and a Hetzner Cloud server. This
document says how each one is created, reached and deleted, and why a rental never outlives
its use by more than its idle time.

## 1. Rented and deployed

| | Deployed target | RunPod pod | Hetzner server |
|---|---|---|---|
| Lifetime | always on | per checkout, deleted when idle | per worktree, deleted when idle |
| Server half | installed by the operator | none: no Docker, no pool, no server install | the full server half, from a snapshot |
| Reached as | `devbox-gate`, with the gate password | root over ssh, with a key made for this rental | `devbox-gate`, with a password made for this server |
| Workspace | a container on the host | the pod itself | a container on the server |

A rental is used only when a developer names it. `DEVBOX_RENT=runpod`, `hetzner`, or both in
an order, makes rule 4 of selection (`docs/targets.md` section 4) rent one when no deployed
target can take the gate. `--target runpod` and `--target hetzner` use one at once. A rented
target is never recorded for affinity.

The account key of each provider lives only in `.devbox.env`, never in a project's credential
loader or an exported fallback, and it never enters an argument, a log or a workspace. It
reaches curl as a header file.

## 2. The idle clock

Both providers share one rule, in `server/bin/devbox-rented-idle`, which the runtime on the
rented host sources.

- **Activity holds a shared lock.** Every unit of work holds a shared lock on an activity
  file: on a pod, the sync, the provisioning, the tests and the report download; on a Hetzner
  server, every gate verb, which gate-root wraps, and the `lock` verb for the whole run.
- **The watcher deletes only when it can take that lock exclusively** and nothing has run for
  the idle time. The idle time starts after the last activity ends, failed commands included.
- **A running test is protected after the client disconnects.** A hung test is still activity,
  so the idle time is not a maximum test duration.
- **The watcher confirms who it is** before it deletes: it checks its own identity, and on
  Hetzner the server's name and its `devbox=rented` label, through the provider's API.
- **A supervisor restarts a watcher that fails**, so the deletion does not depend on the
  laptop. The host must run and reach its provider's API for self-deletion to complete.

The client deletes too: `devbox runpod down` and `devbox hetzner down`. A client-side delete
checks the recorded owner, sends the delete, and marks the record deleted only after a
not-found read. A rental that the API does not confirm as gone fails the command, and the next
`down` tries again.

## 3. RunPod

```sh
DEVBOX_RENT=runpod
RUNPOD_KEY=
DEVBOX_RUNPOD_IDLE_SECONDS=7200
```

The client rents one CPU pod per checkout. Later runs reuse it, and the next run replaces a pod
that deleted itself. One run holds a per-checkout lock, and a second run is refused. Different
checkouts use distinct rentals and ssh keys, and the laptop's ssh config stays untouched.

**The pod runs the project, not the server half.** The project names a Debian-family image in
`DEVBOX_RUNPOD_IMAGE`, and the provider installs ssh, rsync and jq and creates the `dev` user.
With `postgres` in `DEVBOX_SERVICES`, `client/libexec/devbox-runpod-postgres` gives the pod what
a deployed target gives a workspace: pgvector Postgres 16 on `127.0.0.1:5435`, a role with
`CREATEDB` that owns its database, and the URL under `DATABASE_URL`, or the `postgres=` name of
`DEVBOX_SERVICE_ENV`. Optional
`DEVBOX_PROVISION` then installs other system packages as root, and `DEVBOX_ENVIRONMENT`
configures them as `dev`. `devbox-requires-local` then checks `DEVBOX_REQUIRES` on the pod as
`dev`, and an unmet token exits 6 before setup, as `check-requires` does on a deployed target.
`DEVBOX_SETUP` and the steps run as `dev`.

**The CPU budget** is the smaller of `DEVBOX_WANT_TOKENS` and the pod's vCPUs minus one, or the
vCPUs minus one when the project sets no `DEVBOX_WANT_TOKENS`. A shape below the project's
minimum, 2 when it sets none, is refused.

**The price check runs after allocation.** `DEVBOX_RUNPOD_MAX_HOURLY` (1 USD by default) is
compared with the price the pod got, and an unacceptable price deletes the pod. The first
seconds can still bill.

**Pod names identify the laptop without naming it:**
`devbox-cpu-<hostname>-<machine-hash>-<random>`, with eight characters of the sanitized
hostname, ten hex characters of a sha256 of the machine id, and 32 random hex characters. Two
laptops with the same hostname get different names. A create that was interrupted is
recovered by its unique name, and an ambiguous match is refused.

**The pod manages itself with a pod-scoped key.** RunPod injects a key scoped to the pod. The
runtime, `server/bin/devbox-runpod-runtime`, saves it in a root-only header file and removes it
from the environment before it starts ssh and the tests. RunPod's v2 API accepts that key for
the pod's own `GET` and `DELETE /v2/pods/<id>`, so the runtime reads and deletes its own pod
there. REST v1 refused the key, so the runtime used GraphQL, until RunPod removed v1 and
deprecated GraphQL.

Reports a gate writes to `$DEVBOX_RESULTS` are downloaded even after the gate fails. Output,
the rental record, the source diff and the exit code are saved under `.build/devbox/runpod/`.
A failed download or an unconfirmed deletion fails an otherwise green run, and never hides a
gate that failed.

Defaults: `DEVBOX_RUNPOD_CPUS=16`, `DEVBOX_RUNPOD_IDLE_SECONDS=7200` (at most 28800). Settings
apply to new rentals. Run `devbox runpod down` to replace a pod with changed settings.

## 4. Hetzner

```sh
DEVBOX_RENT=hetzner
HCLOUD_TOKEN=
DEVBOX_HETZNER_SERVER_TYPE=cx43,ccx33,ccx43
DEVBOX_HETZNER_LOCATION=nbg1
DEVBOX_HETZNER_IDLE_SECONDS=7200
```

The client creates a Hetzner Cloud server from a snapshot of a deployed devbox. The server runs
the same gate account, pool, watchdog and workspace image as a deployed target, and a gate runs
there exactly as on one. Only the lifecycle differs.

**Use a Hetzner project for devbox alone.** Hetzner has no token scoped to one server, so each
rented server holds a project token to delete itself. Code that a gate runs can read
everything a workspace can reach, and a project token can delete every server of its project.
In a project that holds only devbox servers and snapshots, the worst that token can do is
delete devbox.

### 4.1 Creating a server

1. Read the newest snapshot labelled `devbox=workspace` in the token's project. A project with
   none is refused with exit 2.
2. Make an ed25519 host key and a gate password of 32 or more characters for this server alone.
3. Create the server with cloud-init user data, and wait until it is ready.
4. Probe it like a deployed target, and run the gate there.

**The server type is a list.** `DEVBOX_HETZNER_SERVER_TYPE` holds one or more types, separated
by commas, and the client tries them in order. Hetzner answers a create with HTTP 412 and the
error code `resource_unavailable` when a type has no capacity in the location. One such
measurement found `cx43` and `cx53` unavailable while `ccx33` and `ccx43` were available in
the same location. On that answer, the client prints one line and creates the next type.
Any other refusal stops the rental. Before it sends a create, the client compares the type's
disk (`disk` from `GET /server_types`) with the snapshot's `disk_size`, and skips a type whose
disk is smaller, because a server cannot boot a snapshot larger than its disk. When every type
is refused, the run fails with each type and its reason: exit 1 when a type had no capacity,
exit 2 when no type of the list can hold the snapshot. The record and its price name the type
that was created.

**The fleet's gate password never goes to Hetzner.** Hetzner stores the user data, and the
server's metadata service serves it, so the fleet's password there would be one leak from code
execution on every deployed target. So each server gets its own password, kept in the
worktree's record, and the transport takes a password and a known_hosts file per target. A
`.devbox.env` that uses only Hetzner needs no `DEVBOX_GATE_PASSWORD`.

**The client makes the host key.** It sends the key in the user data, with
`ssh_deletekeys: true` and no `ssh_genkeytypes`, so no other host key answers, and writes the
only known_hosts line ssh accepts. No first contact is trusted. Hetzner gives a new server an
address another server held, and a key recorded on first contact would refuse the next rental
at that address. The key's fingerprint is the rental's pin. The private key reaches `jq` as a
file and curl reads the request from a file, so it enters no argv, and it leaves the laptop
once the create has answered.

**The user data** is a cloud-config written as JSON, which YAML reads as it stands, so no value
needs YAML quoting. It holds the host key, the token, the password, the owner name, the idle
time, and the two runtime files, `server/bin/devbox-hetzner-runtime` and
`server/bin/devbox-rented-idle`. The client refuses user data over the 32 KiB Hetzner accepts.

### 4.2 The order on the server

`devbox-hetzner-runtime boot` runs once, in this order:

1. Read the server id from the metadata service, and write the API header file under
   `/var/lib/devbox-rented`. Not `/run`: a reboot would lose the idle clock.
2. Start the idle watcher, `devbox-hetzner-idle.service`, with `Restart=always`.
3. Block the workspace containers from the metadata service with
   `iptables -I DOCKER-USER -d 169.254.169.254/32 -j DROP`.
4. Remove cloud-init's copies of the user data, and every other file under `/var/lib/cloud`
   and `/run/cloud-init` that holds the token, the password or a line of the private host key.
   A copy left there would let a reader answer as this server with the key the client trusts.
5. Set the gate password with `chpasswd`, LAST.

The client reads an accepted password as "ready". With this order, a password the client sees
accepted means the block is in place. The cloud-config `chpasswd` module would set the password
before any of the steps above.

**The block survives a reboot.** A reboot removes the iptables rule, and dockerd restarts the
`unless-stopped` workspaces while it starts, before the watcher's first pass. So `boot` also
installs `devbox-hetzner-block.service`, a oneshot with `Before=docker.service` and
`RequiredBy=docker.service`, which inserts the rule on every boot. dockerd keeps the rules
already in `DOCKER-USER`, and a block that fails keeps docker down. Each watch pass also puts
the rule back if a firewall reload removed it.

### 4.3 Readiness, the activity lock and the record

- **Ready** means the server took its password and its watchdog reports `ok`, within
  `DEVBOX_HETZNER_READY_SECONDS` (600). The readiness probe runs under the same 25-second answer
  limit as the probe of a deployed target, so a server whose gate stalls after the login is not
  called ready.
- **The shared lock is awaited, not tried.** gate-root waits up to 90 seconds for its shared
  lock. The watcher holds the lock exclusively on every pass, and for up to two 30-second API
  calls when the idle time is over, so a verb that gave up at once would fail in that window
  with no deletion. A verb that finds the deletion marker after its wait exits 75, and the
  client waits for the server to be gone and creates another.
- **The record** is `$(git rev-parse --git-dir)/devbox-hetzner/`, per worktree. It holds the
  server's password, so the sync never sends it. A creation is serialized per worktree with
  `flock -w 900`. A server this run created and never saw ready is deleted by the run's EXIT
  trap.
- **A handshake failure on a rental names the repair:** rebuild the snapshot, then
  `devbox hetzner down`.

Exit codes: 1 an API call failed, 2 a setting or the project is wrong, 3 the server did not
become ready, 4 another run of this worktree held the creation for
`DEVBOX_HETZNER_LOCK_SECONDS` (900). Under `DEVBOX_STRICT=1` they are 65, 66, 67 and 68.

The type and location defaults, `cx43,ccx33,ccx43` in `nbg1`, are not measured against a real
gate yet.
Settings apply to new servers.

### 4.4 The snapshot

`./deploy hetzner-snapshot [--dry-run]`, run in a deployment directory, builds the snapshot
every rented server starts from. It reads `HCLOUD_TOKEN` from `.env.production` and the build
settings from `hetzner/snapshot.env`.

1. Register an ssh key made for this build, and create a throwaway `debian-13` server with a
   host key in its user data.
2. Run `bootstrap.sh` and `deploy.sh --yes` on it, through ssh and scp wrappers with a private
   config file.
3. Lock `devbox-gate`, remove root's authorized keys, the cloud-init state and the machine id,
   and shut the server down.
4. Create the snapshot labelled `devbox=workspace`, delete the server and the key, then delete
   every older `devbox=workspace` snapshot, each delete confirmed by a not-found read.

The snapshot id is printed, not written to a file, because a client always takes the newest
snapshot with the label. A failed build deletes its server and key and keeps the older
snapshots. The snapshot config sets no `DEVBOX_TOTAL_TOKENS`, so each server's pool counts its
own cores.

**A refresh is a manual step.** A build rents a server for most of an hour, and a deploy that
changed only a pool value needs none. So the last line of every real target deploy names
`./deploy hetzner-snapshot`, and a deploy that moves the protocol does not leave new rentals
on the old snapshot with no message. A rental on an old snapshot still fails its handshake with
the repair named.
