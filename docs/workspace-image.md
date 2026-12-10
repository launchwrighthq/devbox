# The workspace image

A gate runs inside a workspace container, and the image decides what that gate can run. This
document says how the image is built from a base and features, how a deployment proves the
image carries what it promised, and how a project refuses an image that cannot serve it.

## 1. A kind of machine, never an instance

**This repository describes a KIND of machine, never an INSTANCE.** No host name, no image name
taken from a host, no core count and no pin that only one deployment wants. Every instance value
arrives from a deployment config file that the operator owns. A second host is a second config
file, never a second copy of any logic.

The config is plain `KEY=value`, holds no secret, and is passed to `deploy.sh --config <file>`.
`infra/template/targets/example.env.example` lists every key, with a comment for each.

```sh
DEVBOX_DEPLOY_HOST=root@192.0.2.10
DEVBOX_FIREWALL=0
DEVBOX_FEATURES="postgres-client node python"
DEVBOX_TOTAL_TOKENS=40
DEVBOX_MAX_JOBS=3
DEVBOX_WORKSPACE_MEMORY=16g
```

**A key is real when a named program reads it and a test proves the read.** A key that only
sits in a config file, described as a setting, changes nothing, and a deploy that prints the
value back makes the operator believe it took effect. `devbox-pool status` names where its token
total came from for that reason (`docs/pool.md` section 1).

### 1.1 Values that reach a workspace only when it is created

`DEVBOX_WORKSPACE_MEMORY` is the memory cap of each workspace container, default `16g`. It is
an instance value: one host's RAM divided by that host's job count. The runner checks it
against `^[0-9]+[kKmMgG]?$` before docker sees it, because a value typed by hand lands in a
root command.

The runner passes `--memory` and the image only on the `docker run` that creates a container.
A running workspace keeps the image and the cap it was created with. A new value reaches a
workspace only when that workspace is created again.

## 2. The base

`server/workspace/Dockerfile.base` holds what every devbox needs and nothing that one project
needs: a `debian:trixie-slim` root, `git`, `curl`, `ca-certificates`, `build-essential`,
`rsync`, `socat`, `sudo`, `procps`, `jq`, `strace`, `nftables`, `iproute2`, and the `dev`
user that the runner executes as.

- **`socat` and `dev` are not optional.** The runner's port forwarders and every
  `docker exec -u dev` depend on them, so they are base, not a feature. The runner also loads
  a kernel forward for the same ports into the workspace's network namespace, from the host
  with the host's `nft`, and socat serves whenever that forward is missing or fails its proof
  (`docs/operating.md`, "The workspace's own kernel forwards those ports").
- **`rsync` is base** because the sync's receiver runs inside the workspace
  (`docs/architecture.md` section 5.5).
- **`nftables` and `iproute2` are base** because a test may call `nft` and `ip` as it does on a
  laptop, and a workspace had neither, so such a test failed only in a remote gate.
- **No ssh daemon.** Nothing opens an ssh connection to a workspace, so a daemon would be a
  listening service on every workspace that nothing uses.
- **Recommends stay on.** `git` recommends `less` and `ssh-client`, so a person debugging inside
  a workspace has a pager, and a project that clones over ssh has the client.

**A workspace stays up on a blocking shell.** The base's `CMD` is
`bash -c "trap 'exit 0' TERM INT; sleep infinity & wait"`, and a fragment declares no `CMD`,
because the last one in the rendered file wins. The image publishes no port, and the runner
reaches a workspace only through `docker exec`. `bash` holds PID 1 for two reasons. The
kernel discards a default-action signal sent to PID 1, so a bare `sleep infinity` never sees
SIGTERM, and every `docker stop` waits ten seconds for the SIGKILL. And PID 1 inherits the
processes a gate orphans, so it has to reap them, or the container collects zombies for as
long as it lives.

## 3. Features

A feature is a fragment, `server/workspace/features/<name>.Dockerfile`, appended to the base
in the order `DEVBOX_FEATURES` names it. The directory is the menu. A deployment picks from it,
and `docs/operating.md` lists what each feature carries.

The usual default set is `postgres-client node python`. `postgres-client` matters most: the
runner hands each workspace a DSN, and the DSN is worthless without a client in the workspace.

**Services, and which ones are shared.** The rule is what a server costs.

- **Postgres is shared.** One container on the devbox network, and `ensure-workspace` hands
  each workspace its own role, database and DSN, so two gates cannot see each other's rows.
- **Redis is per workspace.** A `redis-server` with no persistence is one process and a few MB.
  A shared one would be a second service to own and tune, with one eviction policy for every
  project, and Redis has no per-workspace boundary to hand out. `ensure-workspace` starts one
  inside each workspace on `127.0.0.1:6379`, with `noeviction`, when the image carries the
  `redis` feature.
- **The message broker is shared.** A broker is a heavy process, and several inside concurrent
  workspaces buy nothing over one on the network they already share. Every workspace reaches
  the SAME default vhost, so a project that runs gates side by side creates a vhost per run
  for itself.

## 4. Probes: one list, not three

Each feature declares how to prove it landed, beside its fragment:

```
server/workspace/features/<name>.Dockerfile
server/workspace/features/<name>.probe      one probe per line, in the token format of section 6
```

The base has `server/workspace/base.probe`, checked before any feature's. A feature list names
features, so `socat` and the `dev` user would otherwise be checked by nobody. An image without
`socat` fails at the runner's port forwarder minutes into a gate, with an error about a
database connection.

A probe uses the same token format a project writes in `DEVBOX_REQUIRES`. One resolver then
serves both the image check and a project's requirements, so the two can never disagree about
what a pin means. A new feature is checked from the day it lands, because its probe file is
the check.

Adding a feature is two files and one name: the fragment, the probe, and the name in
`DEVBOX_FEATURES`, then a deploy.

### 4.1 render.sh

```
server/workspace/render.sh <features-dir> <base-file> <name>...
```

It writes one complete Dockerfile to stdout, the base first, then each named feature in the
order given, and exits non-zero naming any feature it has no fragment for. Rendering to stdout
keeps the assembly testable without Docker:

```
server/workspace/render.sh server/workspace/features server/workspace/Dockerfile.base \
  postgres-client node python
```

## 5. Pins

**Every pin is mandatory.** A fragment that installs a pinned version declares
`ARG DEVBOX_<NAME>` with no default, and refuses an empty value with a message that says why.
An unset build argument expands to an empty string, so the install becomes `<package>=*`, and
installs whatever the distribution ships that day. A pin that can silently stop pinning is worse
than no pin.

`deploy.sh` reads each fragment's `ARG` lines. A defaultless `DEVBOX_`-named `ARG` takes its
value from the config key of the same name, as `docker build --build-arg`. An `ARG` with a
default stays optional. An `ARG` that is not a shell name, or that has no default and is not
`DEVBOX_`-named, is refused, because no config key could fill it.

## 6. What a project declares: DEVBOX_REQUIRES

`DEVBOX_REQUIRES` in `.devbox/config.env` says what the project's gate needs from the image.
It is committed, because the project is what knows.

```sh
DEVBOX_REQUIRES="tool=2:1.2.3 shellcheck /usr/share/zoneinfo"
```

| Token | Satisfied when |
|---|---|
| `/absolute/path` | the path exists in the image, `test -e` |
| `name=version` | the output of `name --version` CONTAINS the version text |
| `name` | `command -v name` succeeds |

- **A substring, not a line.** A version banner is prose. A Debian package prints its version
  with an epoch, such as `2:1.2.3-1`, inside a longer line, so the pin is inside that line and
  equal to none of it.
- **The epoch rule is in the library.** `devbox_version_match_text` turns a pin into the text to
  look for. Two programs once compared the same pin with two hand-written rules, only one of
  them dropped the Debian epoch, and one pin passed one program and failed the other.
- **A fixed string, not a pattern.** As a regular expression, `1.2.3` also matches `1823`.
- **stderr is merged.** Some tools print their version banner to stderr and leave stdout empty.
- **A token is checked before it leaves the laptop.** It may hold `A-Za-z0-9._:/+~=-`, may not
  start with a dash and may not be all dots, because it becomes an argument on a shared host.

`devbox verify` checks the tokens once per run, before the sync, through `check-requires`. The
server resolves each token INSIDE the workspace image, because only the server knows which
image it runs. A target whose image fails a token is skipped. When every target fails, verify
exits 6 and names the project, the requirement, the image and the fix. The fix is in another
repository: the deployment adds the feature and deploys again. `devbox doctor` reports the
same check without running a gate.

**This is the check that catches a remote gate quietly weaker than the local one.** A remote
run on an image that lacked a required system tool reported green after it errored every test that
needed the tool. Tests that skip when a binary is missing drop out of the remote gate's count
with no message. A gate that reports a pass over less code than the local gate covers is the
failure this tool exists to prevent.

## 7. deploy.sh

```
./deploy.sh --config <file> [--dry-run] [--yes]
```

`server/install.sh` provisions Docker, the network, Postgres, the token pool and the server
programs. It does not build the image, so a host it has just installed fails its first
`docker run`, after the install has already printed green. `deploy.sh` closes that gap. It runs
in order, and every step is idempotent, because this is the normal way to update a host:

1. Read the config. Refuse an unreadable file, a missing `DEVBOX_DEPLOY_HOST`, an unknown
   feature and a required pin that is empty.
2. Prove `ssh -o BatchMode=yes <host> true`. On failure, print the ssh `Host` block and never
   write `~/.ssh/config`.
3. Resolve the image name by adoption: an explicit setting wins, then the host's existing
   config, then the one image the host already runs, then a neutral default. Refuse to guess
   between two distinct images. Adoption means a re-provision never renames the image out
   from under a live host.
4. Render the Dockerfile on the laptop, ship that one file to the host on stdin, and build it
   there. No fragment file crosses. Before the build, on a kernel with AppArmor on, install
   the `apparmor` package when `apparmor_parser` is missing: dockerd needs it to load its
   `docker-default` profile, and without it the build fails at its first `RUN`.
   `server/install.sh` sends the same line before it uses docker.
5. Run `server/install.sh` against the host.
6. Run `devbox-image-check` against the built image with the resolved feature list. An image
   that builds is not an image that works.
7. Print what a project needs.

`--dry-run` prints every step and the resolved image and changes nothing. `--yes` is required
for a run that changes the image the host uses, which is the one destructive thing the command
can do. Exit codes: 0 done, 1 a step failed on the host, 2 a refusal, 3 the host is
unreachable, 4 the run needs `--yes`.

## 8. The image check

`server/bin/devbox-image-check <ssh-host> [image] [feature...]` reads `base.probe` and
one `<name>.probe` per feature on the machine where it runs, then asks the host for one
`docker run --rm` per probe. Its first argument is an ssh destination for that reason.

`server/install.sh` also deploys the probes to `/usr/local/lib/devbox/workspace` and installs
`devbox-image-check` into `/usr/local/bin`, so the check also runs on the host. It deploys no
fragment, because a host does not build the image: it needs to know how to prove what was
built. `docs/TODO.md` records that nothing yet proves a deployed probe file is still the one
this repository ships.

## 9. The docker feature, under Sysbox

A project whose tests run `docker compose` needs a Docker daemon in its workspace. The
`docker` feature gives each workspace a `dockerd` of its own, and the host runs that workspace
under `sysbox-runc`. The two other designs are rejected. The host's `/var/run/docker.sock`
gives every workspace root on the host, and `--privileged` gives it every host device and
capability.

### 9.1 The rules

- **The runtime follows the feature list.** `server/install.sh` installs `sysbox-ce` only when
  the deployment's `DEVBOX_FEATURES` names `docker`. `devbox-runner` passes
  `--runtime=sysbox-runc` only when `/etc/devbox/config` names `docker`. The flag on a host
  without the package makes every `docker run` on it fail. A host without the feature is
  unchanged.
- **Pinned and checked.** `sysbox-ce` 0.7.1, from the GitHub release asset, installed only when
  its sha256 is the one upstream publishes. A different installed version is refused, not
  upgraded, because an upgrade removes every Sysbox container first.
- **A host Sysbox cannot run on is refused before any change.** `install.sh` asks the host
  first, in its dry run and in its real run, and exits 2 with the reason.
- **The inner data root is a second volume per workspace.** `ws-<slug>-docker` is mounted at
  `/var/lib/docker`. `gc`, `gc-volumes` and `gc-rescue` remove it with `ws-<slug>-home`.
- **The daemon is furniture.** `reconcile` never counts `dockerd` and its `containerd` as
  orphaned work. A container that a gate starts inside the workspace is work.
- **A docker miss never blocks a gate that does not use docker.** `ensure-workspace` prints a
  warning on stderr and goes on.

### 9.2 What a host needs

The check runs as root on the host, sent on stdin with `bash -s` and positional arguments. Each
failure is exit 3 on the host and exit 2 from `install.sh`.

| Check | Reason |
|---|---|
| systemd runs (`/run/systemd/system` exists) | `sysbox-ce` is three systemd services |
| `dpkg` and `apt-get` exist | the package is a `.deb` |
| `dpkg --print-architecture` is `amd64` | the pin and its sha256 are for amd64 |
| kernel 5.19 or newer | ID-mapped overlayfs. Without shiftfs, which only Ubuntu ships, Sysbox needs it so that it does not change the ownership of the container root at start |
| docker is not the snap | Sysbox does not support it |
| `daemon.json` does not turn time namespaces on | Docker 29.5 gives each container a private time namespace, and `sysbox-runc` then fails with `namespace {"time" ""} does not exist` (nestybox/sysbox issue 1011). The workaround is `"features": {"time-namespaces": false}`. On docker 29.5 or later, the install writes that key and restarts docker, which restarts every container on the host. A key set to `true` is the operator's, and is refused |
| `sysbox-ce` absent or at 0.7.1 | an upgrade removes every workspace container first (exit 4 on the host) |

The package's own `preinst` lets Debian 13 through without a check of its own, so these checks
are the only gate. Debian 13's own `docker.io` is 26.1.5, so a host that `install.sh` gave
docker never reaches the issue 1011 branch.

**The network keys come first.** The package's debconf `config` script runs before its
`postinst`. It exits 1 whenever `dockerd` runs, `daemon.json` lacks a `"bip"` or a
`"default-address-pools"` line, and `docker ps -a` lists any container. Every provisioned devbox
has `devbox-postgres` and `devbox-rabbitmq`, so a first install of the feature failed on every
such host and left the package half-configured. `install.sh` therefore merges a `bip` and a
`default-address-pools` entry, with the `postinst`'s own values (`network_keys` in
`server/install.sh`), into `/etc/docker/daemon.json` before the package's scripts run. It
adds a key only where the file has none, keeps every other key, writes a temp file, parses it
back and renames it into place. It refuses a `daemon.json` that is not one JSON object, and a
key whose subnet a route of the host already overlaps (`docker0` excepted for the `bip`), with
exit 5 on the host and exit 2 from `install.sh`. A pinned package that dpkg does not report as
`install ok installed` is finished with `dpkg --configure sysbox-ce` after the same merge. The
new keys take effect at docker's next restart: `docker0` moves to the new `bip`, and the
`devbox` network keeps its subnet. `infra/bootstrap.sh` accepts the bridges by interface name,
so the firewall does not change.

After the install, `install.sh` fails unless `systemctl is-active sysbox` succeeds and
`docker info` lists `sysbox-runc`.

### 9.3 The security boundary

- **The workspace's root is not the host's root.** Sysbox always runs a container in a user
  namespace. Root inside maps to an unprivileged uid range on the host.
- **The inner `dockerd` is root in that namespace and nowhere else.** It holds no host socket.
  An inner `--privileged` container is privileged relative to the workspace only.
- **`/proc` and `/sys` are virtualised** by `sysbox-fs`, a FUSE daemon that runs as root on the
  host.
- **The `dev` user is in the inner `docker` group.** That makes `dev` root inside the workspace,
  which it already is through the passwordless sudo of `Dockerfile.base`. The boundary does not
  move.
- **What grows.** Three root daemons on the host (`sysbox-mgr`, `sysbox-fs`, `sysbox-runc`), and
  the kernel surface of user namespaces: nested overlayfs, nftables and mounts inside a user
  namespace. A kernel bug in one of these is a host escape. The defence is the kernel patch
  level, so a docker host follows its distribution's security updates and reboots for kernel
  fixes.
- **What does not change.** A workspace stays on the `devbox` network, and its inner networks
  are inside its own network namespace. Inner containers are in the workspace's cgroup, so
  `DEVBOX_WORKSPACE_MEMORY` bounds the whole stack. The watchdog, `oom-count`, `reconcile` and
  `devbox-pool` read the same `system.slice/docker-<id>.scope` cgroup under `sysbox-runc`.

### 9.4 The image, the runner and the collectors

`features/docker.Dockerfile` installs `docker.io`, `docker-cli`, `docker-compose` and
`docker-buildx`, pinned by `DEVBOX_DOCKER_VERSION` and `DEVBOX_DOCKER_COMPOSE_VERSION`, and adds
`dev` to the `docker` group. It writes two scripts:

- `/usr/local/sbin/devbox-dockerd` starts nothing when `/proc/self/uid_map` is
  `0 0 4294967295`, which is plain runc: a probe, a `check-requires` run, or a workspace created
  before the feature. Otherwise it removes stale pid files and execs
  `dockerd --host=unix:///var/run/docker.sock --group=docker --log-level=warn`.
- `/usr/local/sbin/devbox-entrypoint`, the image's `ENTRYPOINT`, starts that script in the
  background and execs the base's `CMD`. `docker` is the only fragment with an `ENTRYPOINT`, and
  the base's `bash` stays PID 1, so the trap and the reaping of section 2 still work.

`ensure_workspace_under_lock` adds `--runtime=sysbox-runc -v ws-<slug>-docker:/var/lib/docker`
to the `docker run` that creates a workspace. On every call it then checks the daemon. It
restarts a dead one with `docker exec -d` and the same script, and waits up to 30 seconds for
`docker info` inside the workspace. A container with no `devbox-dockerd` is compared by image id
with the current image: one created from an older image is told to `docker rm -f ws-<slug>`,
and only one whose image is current is told the image was built without the feature. A
workspace keeps the runtime it was created with, so one that predates the feature gets the
warning until an operator removes its container. The volumes and the checkout stay.

The volume has two reasons. The inner images survive a container that is re-created over the
same volumes. And `gc`, `gc-volumes` and `gc-rescue` can reach the bytes: without a volume,
Sysbox mounts a directory of its own under `/var/lib/sysbox`, which no collector can name or
free while the container lives.

| Verb | What it does with `ws-<slug>-docker` |
|---|---|
| `gc` | removes it beside `ws-<slug>-home` when it exists, and names a failed removal |
| `gc-volumes` | treats an orphaned one as an orphaned home volume, with the same age floor |
| `gc-rescue` | T1 reclaims an orphaned one; a T2 eviction removes it with the home volume |
| `reconcile` | skips `dockerd` with the exact argv above, and `containerd --config /var/run/docker/containerd/containerd.toml ...`, as furniture |

The `dockerd` argv in the fragment and the furniture line in `reconcile_orphans` are one string
written twice. `tests/test-reconcile.sh` reads it out of the fragment, so a change to one fails
until the other follows. A compose stack a gate leaves running is orphaned work, and
`--kill-orphans` stops it after 12 hours. A gate should end with `docker compose down`.

### 9.5 Risks

- **nestybox/sysbox issue 1018 is open on Debian 13's kernel 6.12.** `sysbox-fs` can hang in
  `fuse_flush`, leave tasks in D state and hang every container start and every `docker` call
  on the host, gates included. The watchdog bounds each of its own calls at 20 seconds, so its
  pass goes on while the host hangs. A host that wedges is recovered through the `abort` file of
  the stuck connection under `/sys/fs/fuse/connections`, and the feature leaves that target
  until upstream fixes it. An operator with several hosts gives the feature to one first.
- **A reboot can break the ownership of a workspace's root.** After a host reboot, docker
  restarted the existing workspaces under `sysbox-runc`, and in most of them `/etc/passwd` and
  `/etc/sudo.conf` belonged to uid 65534 inside, while `/` and `/usr/bin/sudo` still showed 0.
  `sudo` then refused to run, so every `cgroup=nested` step failed. Workspaces created after the
  boot were sound. `ensure-workspace` asks each existing workspace for the owner of
  `/etc/passwd` with one `docker exec`, and removes and creates again a workspace that answers
  anything but `0` or is not running, over the same two volumes.
- **Image pulls.** Each workspace pulls its compose images once into its own volume, from the
  host's address. Many new workspaces in a day can reach Docker Hub's anonymous pull limit.
- **Disk.** Inner images make each workspace larger. `gc-rescue` reclaims them with the
  workspace, so a full disk costs evictions sooner.

## 10. pnpm, promtool and playwright-deps

- `pnpm`: corepack from Node, so it needs `node` before it. `COREPACK_HOME` is
  `/usr/local/share/corepack`, owned by `dev`. The build runs `pnpm --version` once, so the
  binary is in the image. Without that call, the `dev` user's first `pnpm` downloads pnpm again.
- `promtool`: the binary from the Prometheus release tarball, pinned by
  `DEVBOX_PROMTOOL_VERSION` and `DEVBOX_PROMTOOL_SHA256`.
- `playwright-deps`: the packages of Playwright's chromium table for the base's Debian release.
  The build downloads the headless shell, checks its sha256, runs `ldd`, fails on any
  "not found", records the library names and deletes the browser. The `playwright-deps` command
  checks the recorded names against the linker cache with no network.

## 11. postgres-server-18

`postgres-server-18` puts the PostgreSQL 18 server binaries in the image, for a project whose
tests start a cluster of their own. The shared Postgres service is PostgreSQL 16 with no version
pin, so a test of a setting that arrived after 16, such as `transaction_timeout`, cannot run
there.

- Debian trixie ships PostgreSQL 17 only, so the package comes from the PostgreSQL project's
  apt repository, PGDG. The build checks the key's fingerprint and installs `postgresql-18`.
  An apt preferences file holds PGDG below trixie, except for the 18 packages and `libpq5`,
  because PGDG also serves `postgresql-client` 19, and without the hold the install made `psql`
  19 in every workspace. `psql` is 18 with the hold, the client `postgresql-18` depends on, and
  it reads the shared 16 server. The build removes the source and the preferences again.
- `createcluster.conf` turns off the `main` cluster that `postgresql-common` creates at
  install, so the image holds no data directory and starts no server.
- `initdb` and `pg_ctl` are linked into `/usr/local/bin`, because Debian keeps them in
  `/usr/lib/postgresql/18/bin`, off `PATH`. A project requires them as `initdb` and `pg_ctl`,
  or as `initdb=18.` and `pg_ctl=18.` to pin the major.
- The runner starts nothing from it. A test's cluster lives in the workspace, under its memory
  cap, and the DSN still names the shared server.
- A version pin on the shared service would serve the same need without a cluster per test.
  It is not designed yet.
