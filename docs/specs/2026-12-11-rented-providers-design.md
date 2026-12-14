# One rented-target core for RunPod, Hetzner and DigitalOcean

Date: 2026-12-11
Status: in-progress - open: a release that carries the rental fixes (A1); the DigitalOcean token scopes (R8) deferred by the operator on 2026-12-14
Subject: every rental runs the release's prebuilt workspace image; a rented VM installs the server half itself from the public release tag; DigitalOcean joins as a second VM provider

`docs/rented-targets.md` is the current design: a RunPod pod that runs a project's own image
with no server half, and a Hetzner server that boots from a snapshot the operator builds with
`infra/deploy hetzner-snapshot`. Since 2026-12-10 the server half and the client are public,
so a rented server can fetch the server half itself. This spec replaces the snapshot with that
fetch, gives all three providers one core, and adds DigitalOcean.

## 1. The problem

1. **The snapshot goes stale.** A release that moves the protocol makes every new Hetzner
   rental fail its handshake until the operator runs `./deploy hetzner-snapshot` again. That
   build rents a server for most of an hour, and it is a manual step.
2. **The snapshot is private to one provider project.** Every developer needs the operator's
   project token, and a second provider needs a second snapshot builder.
3. **A new provider is a copy today.** `client/libexec/devbox-hetzner` has 529 lines and
   `server/bin/devbox-hetzner-runtime` has 231. A count on 2026-12-11 found about 384 and
   190 of them provider-neutral. A DigitalOcean driver written the same way repeats them.
4. **A RunPod pod runs whatever image the project names**, and installs ssh, rsync, jq, the
   `dev` user and Postgres at every start. Its tools differ from a deployed workspace's, so a
   gate that passes on one can fail on the other.

### 1.1 Measurements

| What | Value | Date |
|---|---|---|
| Cold build of the workspace image with 15 features, on a 24-core laptop | 1725 s (28 min 45 s) | 2026-12-11 |
| The three slowest build steps: the JDK download, ffmpeg's packages, the base packages | 473 s, 381 s, 135 s | 2026-12-11 |
| Image size on the registry (`docker save \| gzip -1`) | 2.20 GB | 2026-12-11 |
| Download speeds observed during that build | 0.3 to 11.5 MB/s | 2026-12-11 |

Downloads took most of the build time, so a cloud server builds faster. A build at boot is
still out of the question, because a rental would wait the length of a full build before its
first gate. Pulling 2.2 GB takes less than a minute at 50 MB/s.

## 2. Decisions

- **D1. One core, one adapter per provider.** The lifecycle is provider-neutral: the record,
  the rental name, the create with a type list, the readiness wait, the confirmed delete, the
  idle clock and `devbox <provider> up|status|down`. A provider adapter implements about
  thirteen functions (section 4). Hetzner, DigitalOcean and RunPod are the three adapters.
- **D2. Two run modes.** An adapter declares `vm` or `pod`.
  - `vm` (Hetzner, DigitalOcean): the server half runs on the rental, and a gate reaches it as
    `devbox-gate` through the gate transport, exactly as on a deployed target.
  - `pod` (RunPod): RunPod's documentation states that a pod cannot run its own Docker daemon
    (https://docs.runpod.io/pods/overview). The pod cannot hold workspace containers, so the
    pod itself is the workspace. The client reaches it over root ssh, as today.
- **D3. Every rental runs the release's workspace image.** Each release publishes one
  workspace image to `ghcr.io/launchwrighthq/devbox-workspace`, built with every feature in
  `server/workspace/features/`. A rental pulls it by digest. GHCR serves a public image with
  no login, and storage and bandwidth of public packages are free
  (https://docs.github.com/en/packages/working-with-a-github-packages-registry/working-with-the-container-registry,
  https://docs.github.com/en/billing/managing-billing-for-your-products/managing-billing-for-github-packages/about-billing-for-github-packages).
  No token travels to a rental for the pull.
- **D4. A rented VM installs the server half itself.** The client puts the release tag and
  its devbox commit sha into the user data. At boot the server clones that tag over anonymous
  https, refuses any other sha, and runs `infra/bootstrap.sh` and `server/install.sh` in a new
  local mode on itself (section 5). No ssh from the laptop reaches the rental for the install.
- **D5. The snapshot is removed.** `infra/deploy hetzner-snapshot`, its template file
  `hetzner/snapshot.env`, its reader in `infra/read.sh`, its test and the refresh message at
  the end of a target deploy all go. The client no longer reads a snapshot.
- **D6. The server half on a rental equals the client's release by construction.** Both come
  from one tag, so a rental never fails its handshake for a stale server half.
- **D7. No protocol change.** The user data is a contract between the client and the runtime
  files of one release. No output of `lib/devbox-lib.sh`, no gate verb and no answer format
  changes. `DEVBOX_PROTOCOL_VERSION` stays 4. The release is a minor.
- **D8. `DEVBOX_RUNPOD_IMAGE` is deprecated.** A pod runs the release image. A config that
  still sets the key keeps working: the client ignores the value and prints one line that
  names the key and the release that removes it. Some projects set the key in their committed
  `.devbox/config.env`. A refusal would force them to change their config, and that change
  belongs in a major.

## 3. The release image

### 3.1 What is published

- **Name:** `ghcr.io/launchwrighthq/devbox-workspace:<version>`. A rental always pulls the
  digest, never the tag.
- **Features:** every fragment in `server/workspace/features/`, in the order of a new
  committed file `server/workspace/release.features`. Rentals serve many projects, and
  `DEVBOX_REQUIRES` (exit 6) names a missing tool, so one large image beats several small ones.
- **Build arguments:** every `ARG` a fragment declares without a default gets its value from
  the new committed file `server/workspace/release.args`. Examples are `DEVBOX_FFMPEG_VERSION`
  and `DEVBOX_PROMTOOL_SHA256`. These are public pins.
- **The image key:** the `devbox.dockerfile` label, computed as `deploy.sh` computes it from
  the rendered Dockerfile and its arguments.

### 3.2 How a release builds it

1. A new workflow, `.github/workflows/workspace-image.yml`, runs on `workflow_dispatch` with
   the version as input. It renders the Dockerfile with `server/workspace/render.sh`, builds
   it with the arguments of `release.args`, and pushes with `GITHUB_TOKEN` under
   `permissions: packages: write`. It needs no secret. Every action is pinned to a SHA, as in
   `verify.yml`.
2. The workflow prints `<image>@sha256:<digest> <image key>`.
3. The release commit records that line in a new file, `server/workspace/release.image`.
4. `tools/export-client.sh` refuses (exit 2) a tree where:
   - `release.image` is missing;
   - its image key differs from the key that `release.features` and `release.args` give now.

   A fragment changed after the image was built therefore cannot ship with an old digest.
5. `tools/export-client.sh` writes two files into the client tree: `DEVBOX_COMMIT`, the
   devbox commit sha, and `release.image`.
6. The operator makes the GHCR package public once, by hand. GitHub states that a public
   package cannot be made private again.

`.claude/skills/release/SKILL.md` gains the workflow run and the `release.image` commit
before step 3 ("Gate and land").

### 3.3 Where the client reads the pin

A client reads `DEVBOX_COMMIT`, `VERSION` and `release.image` from its own tree. A client
with no `DEVBOX_COMMIT` refuses every rental with exit 2 and names the repair. Running from
the devbox checkout itself is the common case. The repair is to install a released client.

## 4. The adapter

Each adapter is a sourced file, `client/libexec/devbox-provider-<name>`. The core,
`client/libexec/devbox-rented`, calls it by name.

| Function | Contract |
|---|---|
| `<p>_mode` | prints `vm` or `pod` |
| `<p>_settings` | checks the token, the type list, the location and the idle time; returns 2 on a bad value |
| `<p>_name`, `<p>_owner_name` | the rental name and the pattern that matches this laptop's rentals |
| `<p>_api METHOD PATH [BODY-FILE]` | one API call through `rented_http`, with the token in a header file |
| `<p>_request_body NAME TYPE USERDATA-FILE` | the create JSON on stdout |
| `<p>_create REQUEST-FILE` | on success: id, address and hourly price; returns 3 when the type has no capacity, 1 otherwise |
| `<p>_get ID` | the rental's JSON, or `null` once the API answers not found |
| `<p>_state JSON` | `running`, `starting` or `other` |
| `<p>_endpoint JSON` | the IPv4 address, or for a pod the ssh host and port |
| `<p>_owned JSON NAME` | 0 when the name and the provider's label or tag mark it as this laptop's rental |
| `<p>_find NAME` | the id of a rental whose create answer was lost, or nothing |
| `<p>_delete ID` | sends the delete; the core confirms it with a not-found read |
| `<p>_list_rentals` | the rentals for `devbox status` |
| `<p>_user_data_max` | the provider's user-data limit in bytes |

On the rental, `server/bin/devbox-vm-runtime` replaces `server/bin/devbox-hetzner-runtime`,
and `server/bin/devbox-runpod-runtime` stays the pod runtime. Each carries three provider
functions: the rental's own id from the metadata service, `rented_identity` and
`rented_terminate`. `server/bin/devbox-rented-idle` is unchanged.

### 4.1 Hetzner

The current behaviour, less the snapshot:
- the image is `debian-13`;
- each type is still checked against the disk the release image needs (section 5.3);
- the type list, the 412 `resource_unavailable` fallback, the labels and the 32 KiB
  user-data limit stay as they are.

### 4.2 DigitalOcean

```sh
DEVBOX_RENT=digitalocean
DIGITALOCEAN_TOKEN=
DEVBOX_DIGITALOCEAN_SIZE=c-8,c-16
DEVBOX_DIGITALOCEAN_REGION=lon1
DEVBOX_DIGITALOCEAN_IDLE_SECONDS=7200
```

- **The token is a custom-scoped token** with `droplet:create`, `droplet:read` and
  `droplet:delete` (https://docs.digitalocean.com/reference/api/scopes/). The real rentals of
  2026-12-14 ran on a full-access token, so the scopes a create needs are not measured yet.
  The operator deferred that measurement of R8 on 2026-12-14, in the word "defer".
- **Use a team for devbox alone.** A token cannot be scoped to one droplet, so the droplet's
  own token can delete every droplet of its team. Hetzner has the same rule, for the same
  reason.
- **The image is `debian-13-x64`.** The user-data limit is 64 KiB
  (https://docs.digitalocean.com/products/droplets/reference/api/droplets/).
- **Tags replace labels:** `devbox:rented` and `devbox-owner:<owner>`. DigitalOcean tags hold
  letters, digits, colons, dashes and underscores.
- **The metadata service** is `http://169.254.169.254/metadata/v1/`, with no authentication.
  It serves the user data, so the workspace block of section 5.2 applies unchanged.
- **A powered-off droplet is still billed.** Only a confirmed delete stops the bill.
- **Defaults:** `c-8` ($0.25 per hour, 8 vCPU, 16 GiB) then `c-16` ($0.50 per hour, 16 vCPU,
  32 GiB), in `lon1`. The first draft named `fra1`. On 2026-12-14 the sizes API offered both
  sizes in `blr1`, `lon1`, `nyc1` and `sfo2` alone, and a create of either in `fra1` was
  refused, so `fra1` rented nothing. A `c-8` in `lon1` ran a green gate.
- **Measured on 2026-12-14 (R8):**
  - a size the region does not offer answers 422 `unprocessable_entity`, with a message that
    names the size as not available; the adapter reads it as "no capacity" (return 3) and
    tries the next size;
  - cloud-init on `debian-13-x64` honours the host key in the user data: ssh accepted the
    pinned key from the first contact;
  - it honours the JSON cloud-config: the runtime ran from it.

  The adapter still treats only a 422 whose message names the size or the region as
  unavailable as "no capacity". Every other refusal stops the rental.

### 4.3 RunPod

- **The pod is created from the release image by digest**, with no registry credential.
  RunPod's create reference does not say whether a digest reference is
  accepted. On 2026-12-14 a 16-vCPU `cpu5g` pod took the digest reference and was ready 117 s
  after the create (R9), so the adapter keeps the digest.
- **The create request overrides the start command.** The image's `CMD`, and the `docker`
  feature's `ENTRYPOINT`, do not run. The start command:
  1. installs `openssh-server`, which the base image removes on purpose;
  2. writes the root key;
  3. starts the runtime and its watcher.
- **The image already holds** rsync, curl, jq, procps and the `dev` user with sudo, so the
  pod stops installing them.
- **Container disk:** at least the release image's size on disk plus 20 GB. A shape whose
  vCPU limit gives less is skipped.
- **Kept:** `client/libexec/devbox-runpod-postgres` stays, because no feature carries
  pgvector Postgres 16. The release image's `postgres-server-18` feature replaces Debian's
  `createcluster.conf`, so a new cluster has no `conf.d`: the script writes its listen address
  at the end of `postgresql.conf`, and pins the PGDG source below the image's own packages. `DEVBOX_PROVISION` and `DEVBOX_ENVIRONMENT` still run on top of the
  image.
- **rabbitmq.** No broker exists on a pod. A gate whose `DEVBOX_SERVICES` names `rabbitmq`
  is refused before the pod is rented, with exit 6 and the reason. That is the exit code of
  an unmet `DEVBOX_REQUIRES`.

## 5. The boot of a rented VM

### 5.1 The user data

The client sends:
- the host key, the gate password and the provider token;
- the owner name and the idle time;
- `devbox-vm-runtime` and `devbox-rented-idle`;
- one line `<tag> <sha> <image@digest>`.

The runtime files stay in the user data and are not fetched with the clone. A clone that
fails must still leave a watcher that deletes the server.

### 5.2 The order

`devbox-vm-runtime boot` runs once, in this order. Every step after step 3 runs under
`rented_activity`, so the idle clock cannot delete the server while it installs.

1. Read the rental's id from the metadata service, and write the API header file.
2. Install and start the idle watcher unit and the block unit.
3. Install `iptables` when it is missing, and block 169.254.169.254 in `DOCKER-USER`.
4. Copy the `<tag> <sha> <image@digest>` line to `/etc/devbox/rented/release`.
5. Scrub cloud-init's copies of the user data. The token sits in those files while they
   exist, so the scrub runs before the long install.
6. `git clone --depth 1 --branch <tag>` from `https://github.com/launchwrighthq/devbox.git`
   into `/opt/devbox`, and refuse when `git rev-parse HEAD` is not `<sha>`. This is the check
   of `infra/template/deploy`.
7. `infra/bootstrap.sh --firewall=1`.
8. Install docker, as `server/install.sh` installs it today.
9. `docker pull <image@digest>`.
10. `server/install.sh --local --workspace-image <image@digest> --features <release.features>`,
    with the pins of `release.args` in its environment.
11. `devbox-image-check --local`.
12. Set the gate password with `chpasswd`, LAST.

**A failed step deletes the server at once,** through `rented_terminate`, so a broken install
does not bill until the idle time ends. The client then sees the rental gone before ready,
and exits 3 (67 under `DEVBOX_STRICT=1`). The message says the install failed on the server,
and that `./deploy <target>` of the same tag on a VM reproduces it.

### 5.3 The local mode of the install

- **`server/install.sh --local`** runs every step on this host as root. Its ssh array becomes
  a local shell, and its one `scp` becomes `cp`. Two steps are skipped:
  - the root authorized-keys merge, because a rental has no root key and the gate account
    needs none;
  - the sshd drop-in's rollback timer and its proof login, because ssh from the laptop never
    reaches the rental as root. The gate password login of step 12 is the proof.
- **`devbox-image-check --local`** runs each probe with a local `docker run`.
- **`deploy.sh` is not on the rental path.**
- **The disk check:** each VM type's disk must hold the release image's size on disk plus
  40 GB. The client skips a smaller type, as it skips a type too small for the snapshot today.

### 5.4 Readiness

The readiness test does not change: a password the client sees accepted means the server is
ready. `DEVBOX_HETZNER_READY_SECONDS` and the new `DEVBOX_DIGITALOCEAN_READY_SECONDS` default
to twice the measured boot, rounded up to a minute (R10). On 2026-12-14 a Hetzner `ccx33` in
`nbg1` was ready 304 s after the create, so the Hetzner default is 660 s. A DigitalOcean `c-8`
in `lon1` was ready 630 s after it, its image check included, so the DigitalOcean default is
1260 s. Each figure is one boot.

The same rentals exercised the version handshake (D6). A cold and a warm `devbox verify`
on each VM passed the protocol check against the server half the VM installed from the
`v4.11.0` tag, and ran a green gate. They found three defects, each fixed after `v4.11.0`:
- the image check ran without the pins of `release.args`, so every VM failed its last install
  step and deleted itself;
- the sshd jail counted the readiness tries made before the gate account existed, and banned
  the client's address for an hour;
- the pod's Postgres setup wrote into a `conf.d` the release image's cluster does not have.

## 6. What this does not change

- **Deployed targets** still build their image on the host with `./deploy`. Pulling the
  release image there too is a separate decision.
- **The gate on a rented VM** keeps every rule of a deployed target: affinity is never
  recorded, `DEVBOX_RENT` order, the per-worktree record and its lock, and exit codes 1 to 4
  (65 to 68 strict).
- **`devbox hetzner up|status|down`** keeps its words. `devbox digitalocean up|status|down`
  is new.

## 7. Version effect

- `VERSION` moves to the next minor. The protocol stays 4, so no consumer must move its pin,
  and no deployed host needs a redeploy. A redeploy only brings the new local mode of
  `server/install.sh`, which a deployed host never uses.
- A client of an older minor keeps renting from the snapshot until the operator deletes the
  snapshot. After the deletion, that client refuses with exit 2, the "no snapshot" refusal
  that exists today. Moving the client pin to this release is the repair.

## 8. Done means

| ID | Requirement, in one plain sentence | How to check it | Level |
|---|---|---|---|
| D1 | Hetzner, DigitalOcean and RunPod each implement the adapter of section 4, and the lifecycle code exists once | a test runs `up`, `status` and `down` against a fake API for each provider through the same core functions | merged |
| D2 | a `vm` adapter's rental takes a gate through the gate transport, and a `pod` adapter's rental takes it over root ssh as the workspace | tests of each mode with a fake API and a fake ssh | merged |
| D3 | every rental starts from the digest in `release.image`, and no rental sends a registry credential | tests read the create bodies and the user data, and find the digest and no credential | merged |
| D4 | a rented VM refuses a clone whose HEAD is not the pinned sha, and then deletes itself | a test of `devbox-vm-runtime boot` with a fake git that returns another sha | merged |
| D4a | `server/install.sh --local` installs on the host it runs on, with no ssh and no scp | a test runs it with ssh and scp replaced by programs that fail, and finds exit 0 | merged |
| D4b | `devbox-image-check --local` runs each probe with a local `docker run` | a test with a fake docker | merged |
| D5 | `infra/deploy hetzner-snapshot` no longer exists, and no client reads a snapshot | `infra/deploy hetzner-snapshot` exits 2 as an unknown target; a grep for `devbox=workspace` in `client/` finds nothing | merged |
| D5a | a target deploy's last lines no longer name a snapshot refresh | `tests/test-infra-deploy.sh` | merged |
| D6 | a rental's handshake reports the client's own protocol and library sha | one real rental per VM provider, `devbox doctor` from a consumer | proven |
| D7 | `lib/devbox-lib.sh` changes no output, and `DEVBOX_PROTOCOL_VERSION` stays 4 | `tests/test-devbox-lib.sh` pins unchanged | released |
| D8 | a config that sets `DEVBOX_RUNPOD_IMAGE` prints one line that names the key and its removal, and still rents | a test with the key set | merged |
| R1 | `tools/export-client.sh` refuses a tree whose `release.image` key differs from the key of `release.features` and `release.args` | a test changes one fragment and finds exit 2 | merged |
| R2 | the client tree carries `DEVBOX_COMMIT` and `release.image`, and a client without `DEVBOX_COMMIT` refuses every rental with exit 2 | an export test, and a verify test with the file removed | merged |
| R3 | `.github/workflows/workspace-image.yml` builds and pushes the release image with `GITHUB_TOKEN` only, every action pinned to a SHA | `tests/test-workflows.sh` | merged |
| R4 | the GHCR package is public, and a `docker pull` by digest with no login succeeds | a pull from a machine with no ghcr.io login | released |
| R5 | a VM's boot runs every step after the block under the shared activity lock | a test of `boot` with an idle time of 1 s that finds no deletion during the install | merged |
| R6 | a failed boot step deletes the server at once, and the client exits 3 (67 strict) with the message of section 5.2 | runtime test, and a client test with a fake API that answers not found before ready | merged |
| R7 | a pod gate with `rabbitmq` in `DEVBOX_SERVICES` is refused with exit 6 before any pod is rented | a test that finds exit 6 and no create call | merged |
| R8 | the DigitalOcean no-capacity answer, the token's needed scopes and the host-key behaviour are measured and written into section 4.2 and `docs/rented-targets.md` | one real rental | proven |
| R9 | RunPod's answer to a digest image reference is measured and written into section 4.3 | one real pod | proven |
| R10 | the boot time of one real rental per VM provider is measured, and each `READY_SECONDS` default is set to twice it | the measurement and the new default in `docs/rented-targets.md` | proven |
| R11 | `docs/rented-targets.md` describes the core, the three adapters and the boot, and no longer describes the snapshot | a read of the file | merged |
| R12 | `docs/reference.md` names the DigitalOcean keys, `devbox digitalocean up\|status\|down` and the deprecation of `DEVBOX_RUNPOD_IMAGE`, and `docs/operating.md` drops the snapshot | a read of both files | merged |
| R13 | `packaging/client/README.md` names DigitalOcean beside RunPod and Hetzner | a read of the file | released |
| R14 | the `AGENTS.md` layout table names the adapter files, `devbox-vm-runtime`, the release files and the new workflow, and drops `devbox-hetzner-runtime` and `hetzner-snapshot` | a read of the table | merged |
| R15 | the shellcheck line of `AGENTS.md` still covers every new shell file | the definition-of-done command finds each new file | merged |
| R16 | `.claude/skills/release/SKILL.md` runs the image workflow and commits `release.image` before the gate | a read of the skill | merged |
| R17 | `infra/template/` no longer holds `hetzner/snapshot.env`, and `infra/read.sh` no longer reads it | `tests/test-infra-init.sh` | merged |
| R18 | `devbox status` lists DigitalOcean rentals beside RunPod and Hetzner | `tests/test-devbox-status-rentals.sh` | merged |
