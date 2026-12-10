# infra

The operator tools of devbox. They create a deployment directory, deploy its targets, push its
CI secrets, write a developer's `.devbox.env`, and build the Hetzner snapshot. devbox holds no
state: the secrets, the targets and the CI workflow of one operator live in a deployment
directory, which the operator may push as a private repository.

| Path | Job |
|---|---|
| `deploy` | the operator CLI: `init`, a deploy of one target, several or `--all`, `secrets`, `client-env`, `hetzner-snapshot`, `drain`, `undrain`, `drain-status`, `restart` |
| `read.sh` | sourced: the one reader of a deployment directory, its target files and its `.env.production` |
| `bootstrap.sh` | the host part `server/install.sh` does not own: fail2ban, and the firewall |
| `ci-ssh` | run by the deploy workflow: the deploy key, an ssh config and a known_hosts on the runner |
| `github-secrets.sh` | behind `deploy secrets`: push `.env.production` to the `production` environment secrets of the deployment directory's GitHub repository |
| `devbox-env` | behind `deploy client-env`: write or update a consumer checkout's `.devbox.env` |
| `template/` | what `deploy init` copies into a new deployment directory. It documents every key. |

Nothing here ships in a client package. `package.json` and `pyproject.toml` leave `infra/` out.

## Create a deployment directory

```sh
infra/deploy init ../my-deployment
```

`init` refuses a directory that exists and is not empty, with exit 2. It copies `template/`
and writes two more files:

- `DEVBOX_VERSION`, the devbox tag and sha this checkout is at, as one line `<tag> <40-hex sha>`.
  Every `./deploy` runs that commit. `init` refuses a checkout with uncommitted changes to
  tracked files, because its sha would not describe the code.
- `.env.production`, from `.env.example`, at mode 0600, with a new gate password of 32 or more
  characters and every other key empty. `init` never overwrites one.

The directory then holds:

| Path | What it is |
|---|---|
| `deploy` | a wrapper: fetch devbox at `DEVBOX_VERSION` into `.devbox/`, refuse any sha but the pinned one, then run its `infra/deploy` with `DEVBOX_DEPLOY_DIR` set to this directory |
| `.gitignore` | `.env.production` and `.devbox/` |
| `.env.example` | the master of `.env.production`: every key name, no value |
| `targets/example.env.example` | every key of a target file, with a comment on each |
| `hetzner/snapshot.env` | the `deploy.sh --config` file of the Hetzner snapshot, and its build server's type and location |
| `.github/workflows/deploy.yml` | the CI deploy |

`infra/deploy` run with no `DEVBOX_DEPLOY_DIR`, for any command but `init`, exits 2 with:

```
run ./deploy in a deployment directory, or create one: infra/deploy init <dir>
```

## Fill it in

1. Fill the empty keys of `.env.production`. `.env.example` names each key and the command that
   needs it. `DEVBOX_ALERT_URL` is an https URL the watchdog posts to, such as a webhook URL. An
   empty value means no alerts.
2. For each host, copy `targets/example.env.example` to `targets/<name>.env`. The name is
   `[a-z0-9]+`, and it may not be `runpod`, `hetzner`, `local`, `init`, `secrets`, `drain`,
   `undrain` or `restart`.
3. Set `DEVBOX_DEPLOY_HOST` to the operator's root ssh destination, such as
   `root@203.0.113.10`, or an alias in `~/.ssh/config`.
4. Set `DEVBOX_FIREWALL=1` for a host the internet reaches, and `0` for a host on a protected
   LAN. A deploy refuses a file that does not set it.
5. Keep `DEVBOX_FEATURES` and every feature pin equal on every target, so a project's
   `DEVBOX_REQUIRES` passes on each of them.
6. Set the pool: `DEVBOX_TOTAL_TOKENS`, `DEVBOX_MAX_JOBS` and `DEVBOX_WORKSPACE_MEMORY`. The
   memory cap times the job count must fit in the host's RAM, with room for Postgres, RabbitMQ
   and the page cache. The comments in the example file give the reasoning.

`read.sh` refuses a key that neither `infra/`, `deploy.sh` nor a fragment under
`server/workspace/` reads, so a misspelt key fails the run instead of doing nothing.

## Deploy

Run every command in the deployment directory.

```sh
./deploy lan1 --dry-run
./deploy lan1 --yes
./deploy --all --yes
```

For each target, `./deploy` proves ssh with the operator's key, runs `bootstrap.sh`, runs
`deploy.sh --config targets/<name>.env`, sets the gate password of `devbox-gate`, writes or
removes `/etc/devbox/alert-url`, and prints the two `.devbox.env` lines of the target:
`DEVBOX_TARGET_<NAME>=<address>` and `DEVBOX_TARGET_<NAME>_HOSTKEY=SHA256:...`, the pin of its
ed25519 host key. `--dry-run` and `--yes` pass to `deploy.sh`. A dry run runs no `bootstrap.sh`
and sets nothing, and still prints both lines.

The pin is read with `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub` over the operator's own
root ssh, which the host already passed against the operator's `known_hosts`, and never with
`ssh-keyscan`, which trusts whatever answers. A client sends the gate password only to a host
whose key has that fingerprint, so a man in the middle on a developer's first contact gets
nothing.

The gate password and the alert URL cross on stdin. They never appear in an argv, in the
output, or in the environment of `deploy.sh`.

`--all` runs every `targets/*.env`. Every named target deploys at once, and its log prints as
one block, in file order, when it ends. A failed target does not stop another one. At the end,
`./deploy` names each failed target with its exit code, and exits with the first non-zero code
in file order: 1 a step failed on the host, 2 a refusal, 3 the host did not answer, 4
`deploy.sh` needs `--yes`.

### Upgrade devbox

`./deploy` fetches devbox at the tag in `DEVBOX_VERSION` into `.devbox/`, by a shallow clone of
`https://github.com/launchwrighthq/devbox`, and fetches again when the file names another tag.
`DEVBOX_SOURCE`, a path or a URL, replaces that address, for a local checkout under test.
`./deploy` refuses `DEVBOX_SOURCE` with exit 2 when `GITHUB_ACTIONS` is set. After a fresh
clone, and before each run from the cached `.devbox/`, it compares `git rev-parse HEAD` with the
sha in `DEVBOX_VERSION` and refuses a mismatch with exit 2, naming both. A tag stays where it is
only while a repository ruleset holds, so the sha is what a deploy trusts. An upgrade is a
reviewed one-line change of `DEVBOX_VERSION`, tag and sha, then `./deploy --all`. Take the sha
from `git rev-parse '<tag>^{commit}'` in a devbox checkout you reviewed, or from a fresh `infra/deploy init`.

### Record a host key

Run `./deploy` for the target once from the laptop. With no pin in the file, its last step
prints two lines:

```
==> lan1: record these two lines in .../targets/lan1.env, so the deploy workflow can trust this host
    DEVBOX_HOST_KEY="ssh-ed25519 AAAA..."
    DEVBOX_HOST_KEY_PIN=SHA256:...
```

Both are read over the operator's root ssh. Paste them into the target file and commit it. From
then on, `./deploy` compares the host's key with the pin on every run, and fails the target with
exit 1 when they differ: a reinstalled host has a new key, and every client and every CI run
would refuse it.

### The target keys for CI and for clients

Each target file holds four keys beside the `deploy.sh` ones. None is a secret.

| Key | What it is | Read by |
|---|---|---|
| `DEVBOX_GATE_ADDRESS` | the address a client dials for the gate, `address` or `address:port` | `deploy` (the `.devbox.env` line), `deploy client-env` |
| `DEVBOX_CI_ADDRESS` | the IPv4 address the deploy workflow dials | `ci-ssh` |
| `DEVBOX_HOST_KEY` | the host's ed25519 public key line, `ssh-ed25519 <base64>` | `ci-ssh` (the runner's known_hosts) |
| `DEVBOX_HOST_KEY_PIN` | its SHA256 fingerprint, `SHA256:<43 characters>` | `deploy` (compared with the host), `deploy client-env` |

`read.sh` checks each value when a file is read, and checks that the key line and the pin
belong to one key. A host on a LAN has its LAN address as `DEVBOX_GATE_ADDRESS`, and its
VPN address as `DEVBOX_CI_ADDRESS`, because a GitHub runner reaches a LAN only through a
VPN.

## A developer's .devbox.env

```sh
./deploy client-env ../some-project --targets lan1,vps1
```

It writes `<checkout>/.devbox.env`: `DEVBOX_TARGETS`, each target's `DEVBOX_TARGET_<NAME>` from
`DEVBOX_GATE_ADDRESS` and `DEVBOX_TARGET_<NAME>_HOSTKEY` from `DEVBOX_HOST_KEY_PIN`, and
`DEVBOX_GATE_PASSWORD` from `.env.production`. For two targets `lan1` and `vps1`:

```sh
# Targets
DEVBOX_TARGETS=lan1,vps1
DEVBOX_TARGET_LAN1=192.0.2.10
DEVBOX_TARGET_LAN1_HOSTKEY=<the SHA256:... line ./deploy lan1 prints>
DEVBOX_TARGET_VPS1=203.0.113.10
DEVBOX_TARGET_VPS1_HOSTKEY=<the SHA256:... line ./deploy vps1 prints>
DEVBOX_GATE_PASSWORD=<the value in .env.production>
```

Without `--targets` it keeps the list the file has, or else takes every target. `--rent runpod`
or `--rent runpod,hetzner` sets `DEVBOX_RENT`, and the file must already hold that rental's key.
It keeps every other key the file holds that the client reads, and refuses any other key by
name. It refuses a target with no pin, a line it cannot parse (by its line number, never its
text), and a checkout whose git does not ignore `.devbox.env`. It writes a new file beside the
old one at mode 0600, loads it with the client's own loader, and renames it into place. It
prints key names, never a value.

A target on a LAN is unreachable from a laptop off that LAN, and the client then runs on the
next target. Until a target exists, leave it out of `DEVBOX_TARGETS`, with no address and no
pin line: the client refuses a `DEVBOX_TARGET_<NAME>` or a `DEVBOX_TARGET_<NAME>_HOSTKEY` that
the list does not name, and a listed target with no pin.

A reinstalled host has a new key. Run `./deploy` for it, record the two new lines, and run
`./deploy client-env` for each developer. Until then, their runs skip that target with a
message that names both fingerprints, and send it no password. A developer whose
`~/.config/devbox/known_hosts` still holds the old key removes it with the `ssh-keygen -R`
command that message and `devbox doctor` print.

## A new VPS

A VPS provider often sets a root password at order time. `./deploy` logs in with the operator's
key only (`BatchMode=yes`), so put that key on root first, once:

- add the public key in the order form, or
- run `ssh-copy-id root@<address>` with the root password the provider sent.

Then set `DEVBOX_DEPLOY_HOST` in `targets/<name>.env` and deploy. `server/install.sh` writes an
sshd drop-in that turns off password login for every account except `devbox-gate`, so the root
password stops working after the first deploy. If a bad sshd config locks you out, the
provider's web console is the way back in.

The deploy copies root's keys to `/etc/ssh/authorized_keys.d/root`, a root-owned file that sshd
reads before `/root/.ssh/authorized_keys`, so a sync or a delete inside `/root` cannot lock root
out. Add a new root key to `/etc/ssh/authorized_keys.d/root` (root:root 0644), not only to
`/root/.ssh/authorized_keys`. A deploy merges the home file into the copy and never removes a
key, so remove a revoked key from both files.

## CI

Push the deployment directory to a private GitHub repository. Keep it private: its run logs
print host names, sizes and pins.

### The secrets

```sh
./deploy secrets --dry-run
./deploy secrets
```

It pushes every key of `.env.production` that has a value to the `production` environment
secrets of the repository that the directory's git `origin` names, each value on the stdin of
`gh secret set --env production`. It reads the file with the reader `./deploy` uses, refuses a
short gate password and a `DEVBOX_DEPLOY_SSH_KEY` that does not decode to an OpenSSH private
key, and sends nothing until every check passes. `--dry-run` prints every API call (method and
path) and every secret name, and calls nothing. Run it again after every change to
`.env.production`.

`DEVBOX_DEPLOY_SSH_KEY` is the operator's root key for CI, written as `base64 -w0 <private
key>`. Authorize its public half for root on every target. `TAILSCALE_AUTHKEY` is needed only
when a target's `DEVBOX_CI_ADDRESS` is in a private or a CGNAT range. Use a reusable key, not
an ephemeral one: each GitHub runner is a new machine and joins again.

The secrets are environment secrets because a repository secret reaches every branch. The
deploy job's `if:` guard lives in the workflow file, so a branch that edits the file can drop
the guard and read every secret. Before it sets a secret, the script creates or updates the
environment with custom deployment branch policies, and adds the policy for the branch `main`
when the listing lacks it. It deletes any tag policy an earlier setup left, and says so: no
ruleset protects a tag here (GitHub offers rulesets on a private repository only on a paid
plan), so a tag policy would hand the secrets to a job on any commit a writer tags. GitHub then
refuses a job that names `production` from any other ref, before its first step. A key the file leaves empty has its environment secret deleted, so
a CI deploy sends what a laptop deploy sends. After the secrets are set, it deletes any
repository-level secret of the same names, pushed or empty, because a job with no environment
secret of a name reads the repository copy. A 404 there means no copy existed.
`DEVBOX_ALERT_URL` is optional: an empty one deletes both copies, prints that alerts are off,
and makes a CI deploy remove `/etc/devbox/alert-url` as a laptop deploy does.

### The deploy workflow

`.github/workflows/deploy.yml` runs on a dispatch from the Actions tab, with `targets` (`all`,
or names separated by commas) and `dry_run` (default true), and on a push to `main` that
changes `DEVBOX_VERSION` or `targets/`, which deploys every target for real. It runs only from
`main`, so a dispatch on an unreviewed branch deploys nothing. One run at a time; a running one
is never cancelled.

1. `./deploy --help` fetches devbox at `DEVBOX_VERSION` into `.devbox/`, with no token.
2. `ci-ssh` writes the deploy key, an ssh config that maps each target's `DEVBOX_DEPLOY_HOST`
   to its `DEVBOX_CI_ADDRESS` as root, and a known_hosts built from each `DEVBOX_HOST_KEY`,
   with `StrictHostKeyChecking yes`. A selected target whose file records no host key is
   refused by name, and the run stops before any deploy.
3. The runner joins a VPN with `TAILSCALE_AUTHKEY` only when a selected target's CI
   address is in a private or a CGNAT range.
4. It writes `.env.production` from the gate password and the alert URL at mode 0600, refusing
   only an empty gate password (an empty or absent alert URL means no alerts on that host), and
   runs `./deploy --yes`, with `--dry-run` unless the dispatch set `dry_run` to false.

## Rotate the gate password

1. Write a new value for `DEVBOX_GATE_PASSWORD` in `.env.production`. One way:
   `head -c 48 /dev/urandom | base64 | tr -d '/+=\n'`.
2. Run `./deploy --all --yes`.
3. Run `./deploy secrets`, so the next CI deploy sends the new value.
4. Run `./deploy client-env <checkout>` for each developer, or give each the new value.

Between steps 2 and 4, a client with the old value gets exit 3 with "the gate password was
refused", never a silent skip. Under `DEVBOX_STRICT=1` that exit is 75. The fail2ban jail does
not count a refused gate password, so a client that retries with the old value is not banned,
and the exit stays "refused". A ban would reject the connection, and the client would report
the target unreachable (3, or 67 under strict mode) instead.

## The Hetzner snapshot

A rented Hetzner server starts from a snapshot labelled `devbox=workspace` (README "Rented
Hetzner target"). Build it, and build it again after each deploy that changes the image or the
server half. A target deploy does not build it, and its last line names this step:

```sh
./deploy hetzner-snapshot --dry-run
./deploy hetzner-snapshot
```

It reads `HCLOUD_TOKEN` from `.env.production`. Use a Hetzner project that holds devbox alone,
because every rented server carries a token of that project. The build:

1. registers an ssh key made for this build through the API, and makes a host key that the
   server receives in its user data, so the first ssh trusts nothing on first use;
2. creates a server from `debian-13`, the release `server/install.sh` is proven on, with the type and
   location in `hetzner/snapshot.env`;
3. runs `bootstrap.sh` and then `deploy.sh --config hetzner/snapshot.env --yes` on it. `--yes`
   is always given, because the server is new and holds no workspace;
4. locks `devbox-gate`, removes root's authorized keys, the cloud-init state and the machine
   id, so each rented server boots as a new machine, and powers the server off;
5. creates the snapshot, labelled `devbox=workspace`, and prints its id;
6. deletes the build server and the ssh key, and then every older `devbox=workspace`
   snapshot. Each delete is confirmed by a not-found read.

A build that fails deletes its server and its ssh key, takes no snapshot and keeps every older
one. `--dry-run` reads the snapshot list and prints the plan; it creates and deletes nothing.
A running rented server keeps its image until it deletes itself; `devbox hetzner down` in its
checkout moves that worktree to the new snapshot at once.

## Take a host out of service

An operator once had to restart shared hosts. Nothing stopped new gates, so the operator
waited for an idle moment and raced the next grant. A drain ends that race.

```sh
./deploy drain lan1 --reason "disk settings"
./deploy drain-status lan1
./deploy undrain lan1
```

`drain` runs `devbox-runner drain on` on the host over the operator's root ssh. The host
writes `/etc/devbox/drain`, one line `<epoch> [<reason>]`. From the pool's next pass:

- the pool grants nothing, under either admission rule, also on an empty host;
- every running gate goes on, and the watchdog still stops one past its limit;
- every queued run keeps its place. A run that also queued on another target is granted
  there. A run that waits only on this host waits until the undrain, within its own ceiling;
- the watchdog's health line reads
  `degraded drained by the operator since <UTC time>: <reason>`. Every client skips a
  degraded host, and `devbox status` and `devbox doctor` show the line. A host that is also
  down for another reason stays `down`, and the reason names both. The command rewrites the
  line at once, so clients do not wait up to 30 seconds for the next pass;
- `devbox-pool queue-estimate` answers `unknown`, never `now`, and the doctor's admission
  line is `skipped` with the drain's words.

The reason is words of letters, digits and `. _ : / + -`, at most 100 characters, with no
comma. It crosses to the host on stdin, never in the remote command's text.

The drain file is in `/etc`, so a reboot keeps it. Only `undrain` (`devbox-runner drain off`)
puts the host back. A deploy keeps it too: `server/install.sh` does not touch the file.
Reconcile, the collectors and every other watchdog rule keep running on a drained host.

`drain-status` prints whether the host is drained, since when and why, its health line, and
each gate that runs and each run that waits there.

### Restart a host

```sh
./deploy restart lan1
./deploy restart lan1 --yes
./deploy restart lan1 --yes --timeout 14400
```

Without `--yes`, `restart` reads `drain-status`, prints the plan, changes nothing and exits 4.
With `--yes` it runs these steps, and every step that fails leaves the host drained:

1. Drain the host, with the reason `restart by infra/deploy`.
2. Run `devbox-runner drain wait` on the host until no gate runs there, and print its progress.
   The wait ends when two reads of the pool, 5 seconds apart, show no grant. `--timeout`
   bounds it, 8100 seconds by default: the default `DEVBOX_GATE_MAX_SECONDS` of 7200 plus the
   default `DEVBOX_HOLD_PREP_SECONDS` of 900, so a gate that started just before the drain
   ends, or the watchdog stops it, inside the wait. A project may set its gate limit up to
   14400 seconds. Past the timeout, `restart` exits 5 and reboots nothing. When the ssh
   connection drops, the wait goes on over a new one with the time that is left.
3. Read the boot id, and run `systemctl reboot`.
4. Wait up to 900 seconds for ssh to answer with a new boot id.
5. Wait up to 300 seconds for a watchdog health line no older than 90 seconds.
6. Undrain the host, and wait up to 300 seconds for the health line to read `ok`.

A host that was drained before `restart` keeps its drain: step 1 sends nothing, and step 6 is
left to the operator, `./deploy undrain <target>`.

| Exit | Meaning |
|---|---|
| 0 | done |
| 1 | a step failed on the host: the reboot command, no fresh health line, or a health line that does not read `ok` after the undrain |
| 2 | a refusal: a target, an option, a reason or a timeout |
| 3 | the host did not answer ssh, before the restart or with a new boot id after it |
| 4 | `restart` needs `--yes`, and nothing was changed |
| 5 | the host did not go idle within `--timeout`, and it stays drained |

`devbox-runner drain wait` exits 0 when no gate runs, 75 when its seconds pass with a gate
still running, 1 when the drain is lifted during the wait or the pool gives no answer, and 2
on a host that is not drained.

### Restart through the hypervisor

A stop and a start of the virtual machine, which applies new disk or CPU settings, is the
operator's own step, in the provider's console or API. Drain around it:

1. `./deploy drain lan1 --reason "disk settings"`
2. On the host: `devbox-runner drain wait 8100`, until it prints `no gate runs on this host`.
   Or run `./deploy drain-status lan1` until it shows `grants: 0 running`.
3. Stop and start the virtual machine.
4. `./deploy drain-status lan1`, until its health line is fresh and names only the drain.
5. `./deploy undrain lan1`, and check that the health line reads `ok`.

The drain survives the stop, so the host takes no gate between its start and step 5.

## bootstrap.sh

`./deploy` sends it to the host on stdin, as `bash -s -- --firewall=0|1 --ssh-port=<N>`. The
port is the one `ssh -G` resolves for `DEVBOX_DEPLOY_HOST`, so an alias with `Port 2222` in
`~/.ssh/config` gives 2222. It is idempotent: it rewrites a file only when its content changed,
and restarts a service only then. Its whole body is one function called on the last line, so
bash reads all of it before a command can read the rest of stdin.

- fail2ban, with the `sshd` jail on the ssh port: 5 failures in 10 minutes ban the address for
  1 hour. A refused `devbox-gate` password is not counted (see "Rotate the gate password"). A
  bot that tries root or another user is still banned. To lift a ban by hand:
  `fail2ban-client set sshd unbanip <address>`.
- With `--firewall=1`: the nftables table `inet devbox_firewall`, with an input chain of
  policy drop. It accepts loopback, established and related traffic, ICMP and ICMPv6, the ssh
  port over tcp, and traffic from the Docker bridges (`docker0` and `br-*`). The unit
  `devbox-firewall.service` loads it at boot. It never uses `nftables.service`, because
  `/etc/nftables.conf` opens with `flush ruleset`, which deletes Docker's rules.
- With `--firewall=0`: it removes that table and unit when an earlier run installed them.
