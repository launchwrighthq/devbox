# Rented targets

A rented target is a host the client rents per hour, for one checkout, and that deletes itself
when it is idle. devbox supports three: a RunPod CPU pod, a Hetzner Cloud server and a
DigitalOcean droplet. This document says how each one is created, reached and deleted, and
why a rental never outlives its use by more than its idle time.
`docs/specs/2026-12-11-rented-providers-design.md` holds the decisions behind this design.

## 1. Rented and deployed

| | Deployed target | RunPod pod | Hetzner server | DigitalOcean droplet |
|---|---|---|---|---|
| Run mode | | `pod` | `vm` | `vm` |
| Lifetime | always on | per checkout, deleted when idle | per worktree, deleted when idle | per worktree, deleted when idle |
| Server half | installed by the operator | none: no Docker, no pool, no server install | the full server half, installed at boot from the client's release tag | the same as Hetzner |
| Image | built on the host by `./deploy` | the release image, by digest | the release image, by digest | the release image, by digest |
| Reached as | `devbox-gate`, with the gate password | root over ssh, with a key made for this rental | `devbox-gate`, with a password made for this server | `devbox-gate`, with a password made for this droplet |
| Workspace | a container on the host | the pod itself | a container on the server | a container on the droplet |

**Two run modes.** A `vm` rental runs the server half, and a gate reaches it through the gate
transport, exactly as on a deployed target. A `pod` rental is the workspace itself, and the
client reaches it over root ssh. RunPod's documentation states that a pod cannot run its own
Docker daemon (https://docs.runpod.io/pods/overview), so a pod cannot hold workspace
containers.

A rental is used only when a developer names it. `DEVBOX_RENT=runpod`, `hetzner`,
`digitalocean`, or several in an order, makes rule 4 of selection (`docs/targets.md` section
4) rent one when no deployed target can take the gate. `--target runpod`, `--target hetzner`
and `--target digitalocean` use one at once. A rented target is never recorded for affinity.

The account key of each provider lives only in `.devbox.env`, never in a project's credential
loader or an exported fallback, and it never enters an argument, a log or a workspace. It
reaches curl as a header file.

## 2. The core and its adapters

The lifecycle of a rental is written once, in `client/libexec/devbox-rented`: the record, the
rental name, the create over an ordered type list, the readiness wait, the confirmed delete,
the per-worktree lock, the delete of a rental that never became ready, and
`devbox <provider> up|status|down`. Each provider is an adapter,
`client/libexec/devbox-provider-<name>`, a sourced file whose functions the core calls by
name. A new provider is a new adapter, never a copy of the lifecycle. Before the core existed,
the Hetzner client had 529 lines and its runtime 231. A count found about 384 and 190 of them
provider-neutral, and a DigitalOcean driver written the same way would have repeated them.

| Function | Contract |
|---|---|
| `<p>_mode` | prints `vm` or `pod` |
| `<p>_settings` | checks the token, the type list, the location and the idle time, and sets the core's values; returns 2 on a bad value |
| `<p>_name`, `<p>_owner_name` | the rental name, and the test of this laptop's names |
| `<p>_api METHOD PATH [BODY-FILE]` | one API call through `rented_http`, with the token in a header file |
| `<p>_request_body NAME TYPE USERDATA-FILE` | the create JSON on stdout |
| `<p>_create REQUEST-FILE` | on success `<id> <address or -> <hourly or -> <currency>`; returns 3 when the type has no capacity, 1 otherwise |
| `<p>_get ID` | the rental's JSON, or `null` once the API answers not found |
| `<p>_state JSON` | `running`, `starting` or `other` |
| `<p>_endpoint JSON` | the IPv4 address, or for a pod the ssh host and port |
| `<p>_owned JSON NAME` | 0 when the name and the provider's label or tag mark it as this laptop's rental |
| `<p>_find NAME` | the id of a rental whose create answer was lost, or nothing |
| `<p>_delete ID` | sends the delete; the core confirms it with a not-found read |
| `<p>_type_disk TYPE` | the type's disk in GB, or nothing for no such type |
| `<p>_list_rentals` | the rentals for `devbox status` |
| `<p>_user_data_max` | the provider's user-data limit in bytes; a pod has no user data and no such function |

The three adapters are `devbox-provider-hetzner`, `devbox-provider-digitalocean` and
`devbox-provider-runpod`. `devbox hetzner` and `devbox digitalocean` run the core through
`devbox-verify`, so the rental `up` makes is the one a gate reaches. `devbox-runpod` runs the
pod gate itself, and the core owns the pod's record, name, create and confirmed delete.

On the rental, `server/bin/devbox-vm-runtime` is the runtime of both VM providers, and
`server/bin/devbox-runpod-runtime` is the pod runtime. Each carries three provider functions:
the rental's own id from the metadata service, `rented_identity` and `rented_terminate`.
`server/bin/devbox-rented-idle` holds the idle clock both runtimes share.

**Pin of a rental to its client.** A client reads three files from its own tree: `VERSION`,
`DEVBOX_COMMIT` and `release.image`. `tools/export-client.sh` writes the last two into every
released client. A client without `DEVBOX_COMMIT` refuses every rental with exit 2 and names
the repair, to install a released client. Running from the devbox checkout itself is the
common case: a rental made from it would name a commit that no tag holds, and the VM would
refuse its clone after it had billed for the boot.

## 3. The release image

Every rental runs one prebuilt workspace image, `ghcr.io/launchwrighthq/devbox-workspace`,
pulled by digest, never by tag. A RunPod pod used to run whatever image the project named, and
installed ssh, rsync, jq, the `dev` user and Postgres at every start. Its tools differed from a
deployed workspace's, so a gate that passed on one could fail on the other.

- **Features:** every fragment in `server/workspace/features/`, in the order of
  `server/workspace/release.features`. Rentals serve many projects, and `DEVBOX_REQUIRES`
  (exit 6) names a missing tool, so one large image beats several small ones.
- **Build arguments:** every `ARG` a fragment declares without a default gets its value from
  `server/workspace/release.args`, such as `DEVBOX_FFMPEG_VERSION` and
  `DEVBOX_PROMTOOL_SHA256`. These are public pins.
- **The image key:** the `devbox.dockerfile` label, the sha256 of the rendered Dockerfile and
  its build arguments. `server/workspace/image-key.sh` is its one computation, and `deploy.sh`,
  the workflow and the export check all call it. A copy that drifted by one byte would rebuild
  every deployed host's image on its next deploy, or ship a digest built from other fragments.
- **The build:** `.github/workflows/workspace-image.yml`, on `workflow_dispatch` with the
  version as input. It renders the Dockerfile, builds it with the pins, and pushes it with the
  job's own `GITHUB_TOKEN` under `permissions: packages: write`. It needs no secret, and every
  action is pinned to a SHA. It reads the built image's size on disk with
  `docker image inspect --format '{{.Size}}'`, rounds it up to whole GB of 10^9 bytes, and
  prints `<image>@sha256:<digest> <image key> <GB>`. The release commits that line as
  `server/workspace/release.image`.
- **The export check:** `tools/export-client.sh` refuses with exit 2 a tree with no
  `release.image`, a line that is not those three words with a size of 1 to 9999 GB, and one
  whose image key differs from the key of `release.features` and `release.args` now. A fragment changed after the image was built therefore cannot ship with
  an old digest.
- **No credential:** GHCR serves a public image with no login, and the storage and bandwidth
  of a public package are free. No token of any registry travels to a rental. The operator
  makes the package public once, by hand, and GitHub cannot make it private again.

| What | Value | Date |
|---|---|---|
| Cold build of the image with 15 features, on a 24-core laptop | 1725 s (28 min 45 s) | 2026-12-11 |
| The three slowest steps: the JDK download, ffmpeg's packages, the base packages | 473 s, 381 s, 135 s | 2026-12-11 |
| Image size on the registry (`docker save \| gzip -1`) | 2.20 GB | 2026-12-11 |
| Download speeds during that build | 0.3 to 11.5 MB/s | 2026-12-11 |

Downloads took most of the build, so a cloud runner builds faster. A build at boot is still out
of the question, because a rental would wait the length of a full build before its first gate.
A pull of 2.2 GB takes less than a minute at 50 MB/s.

**The disk check.** The client reads the third word of `release.image`, the image's size on
disk in GB. A VM type is skipped when its disk is smaller than that size plus 40 GB, and a pod
asks for that size plus 20 GB of container disk. The workflow prints the size, and
`tools/export-client.sh` refuses a line without it, so every released client carries one. The
client still reads a line of two words: then a VM type is checked against the 40 GB margin
alone, and a pod asks for the whole disk its vCPU count allows. A disk that cannot hold the
image fails the pull after the rental billed for its boot.

## 4. The idle clock

Every provider shares one rule, in `server/bin/devbox-rented-idle`, which the runtime on the
rented host sources.

- **Activity holds a shared lock.** Every unit of work holds a shared lock on an activity
  file: on a pod, the sync, the provisioning, the tests and the report download; on a VM,
  every gate verb, which gate-root wraps, the `lock` verb for the whole run, and the install
  at boot.
- **The watcher deletes only when it can take that lock exclusively** and nothing has run for
  the idle time. The idle time starts after the last activity ends, failed commands included.
- **A running test is protected after the client disconnects.** A hung test is still activity,
  so the idle time is not a maximum test duration.
- **The watcher confirms who it is** before it deletes: it checks its own identity, and on a
  VM the server's id, its name and its `devbox=rented` label or `devbox:rented` tag, through
  the provider's API.
- **A supervisor restarts a watcher that fails**, so the deletion does not depend on the
  laptop. The host must run and reach its provider's API for self-deletion to complete.
- **The status verb takes no lock.** It rewrote the idle clock once, so a `devbox status
  --watch` left open sent a verb every 3 seconds, the clock never aged, and the server billed
  until the watch closed.

The client deletes too: `devbox runpod down`, `devbox hetzner down` and
`devbox digitalocean down`. A client-side delete checks the recorded owner, sends the delete,
and marks the record deleted only after a not-found read. A rental that the API does not
confirm as gone fails the command, and the next `down` tries again.

## 5. The boot of a rented VM

### 5.1 Creating a VM

1. Read the release from the client's tree (section 2). A client with no release refuses with
   exit 2 before any API call.
2. Read the disk of each type of the list, and skip a type too small for the release image
   (section 3). These reads also prove the token before any create, so a refused token cannot
   leave an uncertain create behind.
3. Make an ed25519 host key and a gate password of 32 or more characters for this VM alone.
4. Create the VM from the provider's plain Debian image with cloud-init user data, one type
   of the list at a time, and wait until it is ready.
5. Probe it like a deployed target, and run the gate there.

**The type list.** Each VM provider's type key holds one or more types, separated by commas,
and the client tries them in order. A type with no capacity in the location passes to the
next type with one line, and any other refusal stops the rental. When every type is refused,
the run fails with each type and its reason: exit 1 when a type had no capacity, exit 2 when
no type of the list can hold the release image. The record and its price name the type that
was created.

**The fleet's gate password never goes to a provider.** A provider stores the user data, and
the VM's metadata service serves it, so the fleet's password there would be one leak from
code execution on every deployed target. So each VM gets its own password, kept in the
worktree's record, and the transport takes a password and a known_hosts file per target. A
`.devbox.env` that uses only rented VMs needs no `DEVBOX_GATE_PASSWORD`.

**The client makes the host key.** It sends the key in the user data, with
`ssh_deletekeys: true` and no `ssh_genkeytypes`, so no other host key answers, and writes the
only known_hosts line ssh accepts. No first contact is trusted. A provider gives a new VM an
address another VM held, and a key recorded on first contact would refuse the next rental at
that address. The key's fingerprint is the rental's pin. The private key reaches `jq` as a
file and curl reads the request from a file, so it enters no argv, and it leaves the laptop
once the create has answered.

### 5.2 The user data

The user data is a cloud-config written as JSON, which YAML reads as it stands, so no value
needs YAML quoting. It holds:

- the host key, the gate password and the provider token;
- the provider word, the owner name and the idle time;
- one line `<tag> <sha> <image@digest>`, the release to install;
- `server/bin/devbox-vm-runtime` and `server/bin/devbox-rented-idle`, gzipped and base64.

The two runtime files measured 35 KB in base64 alone, over the 32 KiB Hetzner accepts, so every
create would have been refused. gzip makes them fit. The client refuses user data over the
provider's limit: 32 KiB at Hetzner and 64 KiB at DigitalOcean.

The runtime files travel in the user data and are not fetched with the clone. A clone that
fails must still leave a watcher that deletes the VM.

### 5.3 The order on the VM

`devbox-vm-runtime boot` runs once, in this order:

1. Read the VM's id from the metadata service, and write the API header file under
   `/var/lib/devbox-rented`. Not `/run`: a reboot would lose the idle clock.
2. Start the idle watcher, `devbox-rented-idle.service`, with `Restart=always`, and enable the
   block unit.
3. Install `iptables` when it is missing, and block the workspace containers from the metadata
   service with `iptables -I DOCKER-USER -d 169.254.169.254/32 -j DROP`.
4. Copy the release line to `/etc/devbox/rented/release`.
5. Remove cloud-init's copies of the user data, and every other file under `/var/lib/cloud`
   and `/run/cloud-init` that holds the token, the password or a line of the private host key.
   The token sits in those files while they exist, so this runs before the long install. A copy
   left there would let a reader answer as this VM with the key the client trusts.
6. `git clone --depth 1 --branch <tag>` from `https://github.com/launchwrighthq/devbox.git`
   into `/opt/devbox`, and refuse when `git rev-parse HEAD` is not `<sha>`. The sha, not the
   tag, is the trust anchor: a tag stays where it is only while a repository ruleset holds, and
   the clone runs as root. This is the check of `infra/template/deploy`.
7. `infra/bootstrap.sh --firewall=1`.
8. Install docker, as `server/install.sh` installs it.
9. `docker pull <image@digest>`, with no login.
10. `server/install.sh --local --workspace-image <image@digest> --features <release.features>`,
    with the pins of `release.args` in its environment.
11. `devbox-image-check --local` on the image.
12. Set the gate password with `chpasswd`, LAST.

Steps 4 to 12 run under the shared activity lock, so the idle watcher cannot delete the VM while
it installs.

**A failed step deletes the VM at once,** through `rented_terminate`, and marks it deleting, so a
broken install does not bill until the idle time ends, up to eight hours. A delete the API does
not accept is left to the watcher, which already runs. The client sees the VM gone before it
was ready and exits 3 (67 under `DEVBOX_STRICT=1`). The message says the install failed on the
VM, which deletes itself, and that `./deploy <target>` of the same tag on a VM the operator
keeps reproduces it with its output.

The client reads an accepted password as "ready". With this order, a password the client sees
accepted means the block and the install are in place. The cloud-config `chpasswd` module would
set the password before any of the steps above.

**The block survives a reboot.** A reboot removes the iptables rule, and dockerd restarts the
`unless-stopped` workspaces while it starts, before the watcher's first pass. Code planted in a
workspace's writable layer then ran first, and one curl read the token, the gate password and
the host key from the user data. So `boot` also installs `devbox-rented-block.service`, a
oneshot with `Before=docker.service` and `RequiredBy=docker.service`, which inserts the rule on
every boot. dockerd keeps the rules already in `DOCKER-USER`, and a block that fails keeps
docker down. Each watch pass also puts the rule back if a firewall reload removed it.

### 5.4 The local mode of the install

- **`server/install.sh --local`** runs every step on this host as root. Its ssh array becomes a
  local shell with the clean environment an ssh session starts with, and every step runs
  unchanged. A host argument beside `--local` is refused with exit 2. Two steps are skipped:
  - the root authorized-keys merge, because a rental has no root key and the gate account needs
    none;
  - the sshd drop-in's rollback timer and its proof login, because ssh from the laptop never
    reaches the rental as root. The gate password login after step 12 is the proof.
- **A digest reference is pulled.** With `--workspace-image <image>@sha256:<digest>`, `--local`
  pulls the image when it is missing, and a failed pull fails the install.
- **`devbox-image-check --local`** runs each probe with a local `docker run`, through the same
  command string the ssh form sends, so a probe that passes here passes over ssh.
- **`deploy.sh` is not on the rental path.**

### 5.5 Readiness, the activity lock and the record

- **Ready** means the VM took its password and its watchdog reports `ok`, within the ready
  time: `DEVBOX_HETZNER_READY_SECONDS`, 660 by default, or `DEVBOX_DIGITALOCEAN_READY_SECONDS`,
  1260 by default. Each is twice the measured boot, rounded up to a minute: a Hetzner `ccx33`
  in `nbg1` was ready 304 s after the create, and a DigitalOcean `c-8` in `lon1` 630 s after
  it, its image check included (measured 2026-12-14, one boot each). The readiness probe runs under the same 25-second answer limit as the probe of a
  deployed target, so a VM whose gate stalls after the login is not called ready.
- **A VM gone before ready ends the wait.** The wait reads the rental from the API on each
  round, and a not-found answer ends it at once, because a VM whose boot failed deleted itself
  and its password was never set.
- **The shared lock is awaited, not tried.** gate-root waits up to 90 seconds for its shared
  lock. The watcher holds the lock exclusively on every pass, and for up to two 30-second API
  calls when the idle time is over, so a verb that gave up at once would fail in that window
  with no deletion. A verb that finds the deletion marker after its wait exits 75, and the
  client waits for the VM to be gone and creates another.
- **The record** is `$(git rev-parse --git-dir)/devbox-<provider>/server.json`, per worktree.
  It holds the VM's password, so the sync never sends it. A creation is serialized per
  worktree with `flock -w 900`. A VM this run created and never saw ready is deleted by the
  run's EXIT trap.
- **A handshake failure on a rental names the repair:** `devbox <provider> down`, and the next
  run creates a VM of this client's release. A VM runs the server half of the client that made
  it, so it never fails its handshake for a stale server half.

Exit codes: 1 an API call failed, 2 a setting, the token or the client's tree is wrong, 3 the
VM did not become ready or was deleted before it did, 4 another run of this worktree held the
creation for `DEVBOX_HETZNER_LOCK_SECONDS` or `DEVBOX_DIGITALOCEAN_LOCK_SECONDS` (900). Under
`DEVBOX_STRICT=1` they are 65, 66, 67 and 68.

## 6. Hetzner

```sh
DEVBOX_RENT=hetzner
HCLOUD_TOKEN=
DEVBOX_HETZNER_SERVER_TYPE=cx43,ccx33,ccx43
DEVBOX_HETZNER_LOCATION=nbg1
DEVBOX_HETZNER_IDLE_SECONDS=7200
```

**Use a Hetzner project for devbox alone.** Hetzner has no token scoped to one server, so each
rented server holds a project token to delete itself. Code that a gate runs can read
everything a workspace can reach, and a project token can delete every server of its project.
In a project that holds only devbox servers, the worst that token can do is delete devbox.

- **The image is `debian-13`.** The server's name, which names the laptop, and the label
  `devbox=rented` mark it as a rental.
- **No capacity** is HTTP 412 with the error code `resource_unavailable`. One measurement found
  `cx43` and `cx53` unavailable while `ccx33` and `ccx43` were available in the same location.
- **The disk** of a type is `disk` from `GET /server_types`.
- **The user data** may hold 32 KiB.
- **The metadata service** serves the server id at `/hetzner/v1/metadata/instance-id`.

The type and location defaults are `cx43,ccx33,ccx43` in `nbg1`. On 2026-12-14 `cx43` had no
capacity in `nbg1` on three creates, and `ccx33` took each of them. Of the two `ccx33` servers
that booted, one was ready in 304 s and one never took its password in the ready time, so the
client deleted it; its cause went with it. Settings apply to new servers.

## 7. DigitalOcean

```sh
DEVBOX_RENT=digitalocean
DIGITALOCEAN_TOKEN=
DEVBOX_DIGITALOCEAN_SIZE=c-8,c-16
DEVBOX_DIGITALOCEAN_REGION=lon1
DEVBOX_DIGITALOCEAN_IDLE_SECONDS=7200
```

- **The token is a custom-scoped token** with `droplet:create`, `droplet:read` and
  `droplet:delete` (https://docs.digitalocean.com/reference/api/scopes/). The real rentals of
  2026-12-14 ran on a full-access token, so they record no other scope the create needs.
- **Use a team for devbox alone.** A token cannot be scoped to one droplet, so the droplet's own
  token can delete every droplet of its team. Hetzner has the same rule, for the same reason.
- **The image is `debian-13-x64`.** The user-data limit is 64 KiB
  (https://docs.digitalocean.com/products/droplets/reference/api/droplets/).
- **Tags replace labels:** `devbox:rented` and `devbox-owner:<owner>`. A DigitalOcean tag holds
  letters, digits, colons, dashes and underscores, and a create whose tag holds anything else is
  refused, so the client writes every other character of the owner as an underscore.
- **The metadata service** is `http://169.254.169.254/metadata/v1/`, with no authentication. It
  serves the user data, so the block of section 5.3 applies unchanged.
- **The create answer holds no address.** DigitalOcean assigns it a few seconds later, so the
  adapter reads the droplet until it has one, within the ready time.
- **A powered-off droplet is still billed.** Only a confirmed delete stops the bill.
- **Defaults:** `c-8` ($0.25 per hour, 8 vCPU, 16 GiB) then `c-16` ($0.50 per hour, 16 vCPU,
  32 GiB), in `lon1`. The sizes API offered both in `blr1`, `lon1`, `nyc1` and `sfo2` alone,
  and a create of either in `fra1` answered 422 "size is not available" (measured 2026-12-14).
- **Measured on 2026-12-14:**
  - a size the region does not offer answers 422 `unprocessable_entity` with a message that
    names the size as not available, and the adapter tries the next size;
  - cloud-init on `debian-13-x64` honours the host key in the user data: ssh accepted the
    pinned key from the first contact;
  - it honours the JSON cloud-config: the runtime ran from it.

  The adapter treats only a 422 `unprocessable_entity` whose message names the size or the
  region as unavailable as "no capacity". DigitalOcean answers a bad image, name or tag with 422 too, and those must stop the
  rental, so the code alone is not enough. Every other refusal stops the rental.

## 8. RunPod

```sh
DEVBOX_RENT=runpod
RUNPOD_KEY=
DEVBOX_RUNPOD_IDLE_SECONDS=7200
```

The client rents one CPU pod per checkout. Later runs reuse it, and the next run replaces a pod
that deleted itself, a pod that stopped, and a pod that runs the image of another release. One
run holds a per-checkout lock, and a second run is refused with exit 4. Different checkouts use
distinct rentals and ssh keys, and the laptop's ssh config stays untouched.

**The pod is the workspace, from the release image.** The client creates the pod from the
release image by digest, with no registry credential. RunPod's create reference does not say
whether it takes a digest reference; a real pod took it and started on 2026-12-14, ready 117 s
after the create. The create request
overrides the start command, so the image's `CMD` and the `docker` feature's `ENTRYPOINT` do not
run. The start command:

1. writes the runtime and the idle clock to `/opt/devbox`;
2. installs `openssh-server`, which the base image removes on purpose, within 600 s, or the
   pod deletes itself;
3. writes the root key;
4. starts sshd and the idle watcher under the runtime's supervision.

The image already holds rsync, curl, jq, procps and the `dev` user with sudo, so the pod no
longer installs them. A pod that is gone before its ssh answers deleted itself, and the run
exits 3. A new pod has 1200 seconds to answer, because it pulls the 2.2 GB image before it
starts. The 600 s of the small project images would give up on a pod in the middle of its
pull, which then bills until its idle time.

**`DEVBOX_RUNPOD_IMAGE` is deprecated.** A config that still sets the key keeps working: the
client ignores the value and prints one line that names the key and devbox 5.0.0, which removes
it. Some projects set the key in their committed `.devbox/config.env`. A refusal would force
them to change their config, and that change belongs in a major.

**The container disk** is at least the release image's size on disk plus 20 GB. RunPod bounds a
CPU pod's container disk by its vCPU count, and the client takes 10 GB per vCPU, a figure no real
pod has measured. A shape whose bound is too small is refused with exit 2, and the message names
the `DEVBOX_RUNPOD_CPUS` that fits. A create whose disk is over the real bound answers 400,
which the flavor loop reads as no capacity, so a wrong figure shows as every flavor refused,
never as a pod with too little disk.

**What the pod still installs.** `client/libexec/devbox-runpod-postgres` stays, because no
feature carries pgvector Postgres 16. With `postgres` in `DEVBOX_SERVICES`, it gives the pod what
a deployed target gives a workspace: pgvector Postgres 16 on `127.0.0.1:5435`, a role with
`CREATEDB` that owns its database, and the URL under `DATABASE_URL`, or the `postgres=` name of
`DEVBOX_SERVICE_ENV`. Optional `DEVBOX_PROVISION` then installs other system packages as root,
and `DEVBOX_ENVIRONMENT` configures them as `dev`. `devbox-requires-local` then checks
`DEVBOX_REQUIRES` on the pod as `dev`, and an unmet token exits 6 before setup, as
`check-requires` does on a deployed target. `DEVBOX_SETUP` and the steps run as `dev`.

**No broker exists on a pod.** A gate whose `DEVBOX_SERVICES` names `rabbitmq` is refused before
the pod is rented, with exit 6 and the reason. That is the exit code of an unmet
`DEVBOX_REQUIRES`, and a pod that cannot take the gate would still bill.

**The CPU budget** is the smaller of `DEVBOX_WANT_TOKENS` and the pod's vCPUs minus one, or the
vCPUs minus one when the project sets no `DEVBOX_WANT_TOKENS`. A shape below the project's
minimum, 2 when it sets none, is refused.

**The CPU flavors.** RunPod's v2 API places one CPU flavor per create and does not fall back, so
the client tries `cpu5g`, `cpu3g`, `cpu5c`, `cpu3c`, `cpu5m` and `cpu3m` in that order. HTTP 400
or 403 creates no pod, and the next flavor is tried.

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
gate that failed. The record is `$(git rev-parse --git-dir)/devbox-runpod/pod.json`, the name
every older client wrote.

Defaults: `DEVBOX_RUNPOD_CPUS=16`, `DEVBOX_RUNPOD_IDLE_SECONDS=7200` (at most 28800). Settings
apply to new rentals. Run `devbox runpod down` to replace a pod with changed settings.

## 9. What this does not change

- **Deployed targets** still build their image on the host with `./deploy`.
- **A gate on a rented VM** keeps every rule of a deployed target: affinity is never recorded,
  `DEVBOX_RENT` order, the per-worktree record and its lock, and exit codes 1 to 4 (65 to 68
  strict).
- **A client of an older minor** still rents a Hetzner server from the snapshot until the
  operator deletes that snapshot. After the deletion, it refuses with exit 2, the "no snapshot"
  refusal of that release. Moving the client pin to this release is the repair.
