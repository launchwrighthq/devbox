# Architecture

devbox runs a project's gate on a remote host and returns the gate's exit code. This document
says which part runs where, what the two halves share, and how a client reaches a host. The
`docs/reference.md` and `docs/operating.md` are the manual. This file holds the reasoning behind it.

## 1. Two halves and one library

devbox is bash. It has two halves that run on different machines, and one library that both
halves load.

| Part | Runs on | Job |
|---|---|---|
| `client/bin/devbox` and `client/libexec/` | the developer's laptop | parse the subcommand, choose a target, lock the worktree, sync the tree, run the setup and the gate |
| `server/bin/` and `gate-root` | each deployed host | the gate account, workspaces, their Postgres roles, the token pool, the watchdog |
| `server/workspace/` | read on the operator's laptop | the workspace image: a base, feature fragments and their probes |
| `lib/devbox-lib.sh` | BOTH | the slug, the Postgres identifier, the machine id, the handshake, the pool arithmetic, the argument guards, the probe and status line formats |
| `deploy.sh`, `server/install.sh` | the operator's laptop, acting on a host over root ssh | build the image, install the server half, prove the image |

The table in `AGENTS.md` lists every file.

### 1.1 Where a part comes from

A project declares the client as a development dependency. npm puts it in
`node_modules/.bin/devbox`, a Python extra puts it in `.venv/bin/devbox`, and a vendored clone
of a tag puts it in `vendor/devbox/client/bin/devbox`. A project's gate guard looks for the
vendored client first and `PATH` second.

The client package carries `client/`, `lib/devbox-lib.sh` and the runtimes of the rented
targets (`docs/rented-targets.md`). It does not carry the server installer. The operator
installs a host from a checkout of this repository, with `deploy.sh` or
`devbox server install <host>`.

**Installing a server is an explicit operator action, never a side effect of `devbox verify`.**
Clients are pinned per project. A verify that upgraded a shared host would let one project's
pin decide every other project's server.

### 1.2 Who knows what

A project and a developer each own a file, and devbox owns neither.

| File | Committed | Owner | Holds |
|---|---|---|---|
| `.devbox/config.env` | yes | the project | how to install, how to verify, how many tokens to ask for, what the image must carry |
| `.devbox/exclude` | yes | the project | what must not reach the workspace, as rsync patterns |
| `.devbox.env` | no | the developer | which targets, the rented VMs `devbox rent up` lists among them, the gate password, the provider tokens, how long to queue |

Only the project knows how to install its dependencies and run its gate. Only the developer
knows which hosts they can reach. `.devbox.env` names hosts and holds a password, so it stays
out of every repository.

Both files are parsed as DATA by `client/libexec/devbox-config`, never sourced. A sourced file
makes a password that holds `$`, a quote or a backtick break the run, or run as code on the
laptop. The loader unsets every key of `.devbox.env` before it reads the file, and exports
none of them, so a value from an earlier shell never stands in for a missing line.

### 1.3 How an executable finds the library

Every client and server executable sits at depth 2 from the repository root, and they all
resolve the library with the same snippet, which uses `readlink -f`. The client is often
reached through a symlink from `node_modules/.bin`, `.venv/bin` or `~/.local/bin`, and
`dirname "${BASH_SOURCE[0]}"` alone resolves to the symlink's directory, where no `lib/`
exists. On a host, `server/install.sh` deploys the library to
`/usr/local/lib/devbox/devbox-lib.sh`.

## 2. The shared library is the compatibility surface

Client and server compute the workspace slug with the same code, and they must. The slug is a
one-way hash of a laptop path, and the host cannot derive it.

A rule that both halves apply is written in the library once. Three client programs once
carried their own parse of the version answer. The answer gained a second field, one copy was
never updated, and that copy read a correct answer as "the server did not report a protocol
version". Every run of the one client command that deletes containers, volumes and Postgres
roles then exited with a wrong diagnosis. `devbox_handshake_verdict` is that comparison now,
and every client calls it.

**A change that makes the two halves disagree bumps `DEVBOX_PROTOCOL_VERSION` in the same
commit, and the release major with it.** Without the bump the two disagree silently. Section 4
says which changes those are and what the handshake does about it. The protocol version is not the release version. That
is `VERSION` at the repository root.

## 3. Slugs and Postgres identifiers

### 3.1 The slug

`devbox_slug` names one workspace: one machine, one project, one worktree. It joins four parts
with dashes:

| Part | Source | Length |
|---|---|---|
| machine | the sanitized hostname | at most 8 |
| project | `DEVBOX_PROJECT` | at most 18 |
| worktree | the basename of the checkout path | at most 18 |
| hash | sha256 of the machine id and the path | 6 hex characters |

An example is `laptop-app-main-a1b2c3`. The workspace container is `ws-<slug>`.

The hash covers the machine id as well as the path. Two laptops often hold the same project at
the same absolute path. A hash of the path alone gave both one slug, so they shared a
container, a volume, a Postgres role and a database, and their two gates overwrote each
other's tables. The machine id, not the hostname, goes into the hash, because two laptops can
carry the same vendor default hostname. The hostname is the readable part only.

### 3.2 The machine id

`devbox_machine_id` reads `/etc/machine-id`, then `/var/lib/dbus/machine-id`. It accepts hex
only, because the value reaches a docker label filter that decides which workspaces `gc` may
delete. It refuses rather than fall back to the hostname, because a fallback that is not
unique per machine brings back the collision of section 3.1.

Two limits follow from this, and no check on the laptop can see either one:

- **A cloned machine id** puts two machines in one slug space and one `gc` scope. Two VMs
  imaged from one template carry the same `/etc/machine-id`, so a `gc` on one removes the
  other's workspaces.
- **A renamed machine** gets new slugs, because the hostname is the first part. Its old
  workspaces become unreachable. The server refuses a keep-list that matches none of a
  machine's workspaces, so the rename fails loudly instead of deleting data.

### 3.3 The Postgres identifier

Each workspace gets a Postgres role and database named `ws_<slug>`, with dashes made
underscores, from `devbox_pg_ident`. Postgres folds an unquoted identifier to lowercase and
truncates it silently at 63 bytes.

`devbox_pg_ident` keeps the LAST seven characters of a long identifier. The last six
characters of a slug are its hash, and they are the only part that tells two worktrees apart
when their project and basename agree. A truncation from the left drops them first. That put
two checkouts on one Postgres role while their container names stayed distinct.

### 3.4 The workspace role holds CREATEROLE

A project's integration tests that run `CREATE ROLE` failed with
`permission denied to create role`. `ensure-workspace` makes the workspace role with
`LOGIN CREATEDB CREATEROLE`, and runs `ALTER ROLE ... CREATEROLE` on every call, so an older
role gets the attribute too. On a RunPod pod, `devbox-runpod-postgres` gives its one role the
same attribute. That cluster goes with the pod, so nothing there needs collecting.
On a devbox host, `ensure-workspace` also runs
`ALTER ROLE ... SET createrole_self_grant = 'set, inherit'` on every call, so Postgres grants
each role the workspace creates back to it with SET and INHERIT, and a test can `SET ROLE` to
that role and `DROP OWNED BY` it.

The boundary rests on Postgres 16. A non-superuser `CREATEROLE` role may alter, drop or grant
only a role it holds ADMIN OPTION on, and Postgres grants that option to the creator of each new
role and to no one else. Measured as a workspace role on `postgres:16-alpine`, and kept as the
opt-in real case of `tests/test-workspace-createrole.sh`:

| A workspace role | Result |
|---|---|
| creates a role, with `LOGIN`, `CREATEDB` or `CREATEROLE` | allowed |
| alters, drops or grants a role it made | allowed |
| runs `SET ROLE` to, or `DROP OWNED BY`, a role it made | allowed, through `createrole_self_grant` |
| runs `SET ROLE` to another workspace's role, the `devbox` admin role or a predefined role | `permission denied to set role` |
| alters or drops another workspace's role | `permission denied to alter role` / `drop role` |
| alters or drops the `devbox` admin role, a superuser | refused |
| creates a `SUPERUSER` or `REPLICATION` role, or makes itself `SUPERUSER` | refused |
| grants itself or another workspace's role to anything | `permission denied to grant role` |
| grants `pg_read_server_files`, `pg_write_server_files`, `pg_execute_server_program`, `pg_read_all_data` or `pg_signal_backend` | `permission denied to grant role` |
| creates a role under a name another workspace will need | allowed, and handled below |

Roles are cluster-wide, so a workspace can create `ws_<slug>` before that workspace exists.
Adopting it would hand the squatter a role it administers. `ensure-workspace` therefore refuses
an existing workspace role that any role holds ADMIN OPTION on, and names the holders. A role
the admin role made never has such a holder, because a superuser's `CREATE ROLE` records no
membership. It also refuses an existing workspace role that the registry `public.devbox_roles`
in the admin database does not list. The runner registers each role it creates in the
transaction that creates it, `gc` deletes the entry in the transaction that drops the role, and
the run that creates the table seeds it once with every `ws_` role that no non-superuser role
holds ADMIN OPTION on. Event triggers do not fire for roles, so the check runs at adoption.

`gc` drops the roles a workspace made before it drops the workspace role. "Made" is read from
`pg_auth_members`: the roles the workspace role holds ADMIN OPTION on through a grant whose
grantor is the bootstrap superuser (oid 10), which is the grant Postgres writes at
`CREATE ROLE`. The query recurses, because a made role with `CREATEROLE` can make roles too. A
role another workspace made and shared WITH ADMIN OPTION carries that workspace as grantor, so
it is never dropped. The order is fixed:

1. read the made roles, while the workspace role still anchors the query;
2. drop every database the workspace role or a made role owns, without `WITH FORCE`;
3. run `DROP OWNED BY` the workspace role and the made roles in each database `pg_shdepend`
   still names for them, and in the admin database for a shared dependency such as a membership
   one of them granted;
4. drop the made roles in one `DROP ROLE` statement;
5. drop the workspace role.

`gc` skips steps 3 and 4 for a workspace that made no role, so that workspace gets exactly the
statements it got before the attribute existed.

Two limits remain. Role names are one namespace, so two gates that create the same fixed name
collide: a suite gives its roles a per-run name or drops them at teardown. And the watchdog's
lock-wait rule ends a blocker only when both backends log in as the same `ws_` role, so a
backend that logs in as a made role is outside that rule.

## 4. The version handshake

`devbox-runner version` prints one line with two fields:

```
<protocol-integer> <sha256 of the library the server loaded>
```

The client compares the protocol integer, once per target per run, before it syncs. The
`probe` verb (`docs/targets.md` section 3) carries the same two fields, so the handshake costs
no call of its own.

| What the server printed | What the client does |
|---|---|
| a different integer | exit 5, naming both protocols and the repair |
| the same integer, any second field | continue with no output |

The protocol integer is the compatibility number, and the release major moves with it
(`tests/test-version-agreement.sh`). A client and a host of one major run together whatever
their minor and patch. The handshake once refused a host whose library differed by one byte,
comments included, so every release that touched the library forced every consumer to move
its pin before its next gate could run. The fingerprint is now a report that `devbox doctor`
prints.

The danger the fingerprint watched for is a change to what the library computes: a slug or a
Postgres name that two halves of one protocol compute differently puts two checkouts on one
Postgres role. That change is a protocol bump and a major release, and
`tests/test-devbox-lib.sh` pins both outputs for the current protocol so that a change to
either fails until the protocol moves.

Three more cases exit 5: the server answered nothing, the answer is not a version, and this
client's library carries no `DEVBOX_PROTOCOL_VERSION`. The first two ask for a server install.
The last asks for the client to be reinstalled, because no server install repairs a stale
laptop.

A host writes the version answer, so `devbox_handshake_verdict` and `devbox status` remove every
character that is not printable from it, and from the ssh error text a host returns, before a
client prints it. A host can then send no terminal escape sequence to a laptop. That change to
the library moved the protocol to 8.

The protocol changes when a change makes the two halves disagree: an output of the library
that the other half computes or reads, the words or the answer of a gate verb in
`devbox-gate`, `gate-root`, `devbox-runner` or `devbox-pool`, or a removed verb. A comment, a
new function or a new verb keeps it. `server/install.sh` installs those programs beside the
library in one run.

## 5. The gate account

A client never logs in as root and never sends a command string. It sends one verb and its
words to `devbox-gate@<host>`, with one gate password that the operator sets on every deployed
host.

### 5.1 What the password can do

The account `devbox-gate` can do one thing: send the devbox gate verbs. It cannot open a
shell, cannot run `docker`, cannot read `/etc/devbox/pgpassword`, and cannot write outside a
workspace.

Whoever holds the password can run any code inside a workspace container as `dev`. That is the
job of a gate (the steps of `.devbox/steps`, `devbox run -- <command>`), so it is the accepted boundary. The
container is the isolation between that code and the host.

The transport is ssh. rsync, output streaming and exit codes already work over it, and a new
network service would be a second attack surface to defend.

### 5.2 The host side

`server/install.sh` writes the account, its sudoers line and the sshd drop-in, so every host it
installs can take a gate. `/etc/ssh/sshd_config.d/10-devbox.conf`:

```
PasswordAuthentication no
PermitRootLogin prohibit-password
AuthorizedKeysFile /etc/ssh/authorized_keys.d/%u .ssh/authorized_keys

Match User root
    ExposeAuthInfo yes
Match User devbox-gate
    AuthorizedKeysFile none
    MaxAuthTries 3
    PasswordAuthentication yes
    ForceCommand /usr/local/bin/devbox-gate
    PermitTTY no
    DisableForwarding yes
    PermitTunnel no
    ClientAliveInterval 15
    ClientAliveCountMax 4
Match all
```

- **Root's keys live outside root's home**, in `/etc/ssh/authorized_keys.d/root` (root:root
  0644, its directory root:root 0755), and `AuthorizedKeysFile` reads that file before
  `.ssh/authorized_keys`. An `rsync -a --delete` whose target a script computed from the
  basename of a path that ended in `/..` once mirrored a checkout over `/root`: it deleted
  `/root/.ssh` and gave `/root` to uid 1000, and sshd refused root's key on every new login.
  StrictModes checks every directory from the key file up to `/`, and nothing under `/root` is
  on that path. Before it writes the drop-in, `install.sh` merges the keys of
  `/root/.ssh/authorized_keys` into the keys the copy already holds, so the copy never loses a
  key, and it refuses a host where neither file holds one, with nothing changed.
- **The gate account reads no key file** (`AuthorizedKeysFile none`). It logs in with its
  password, and its home is empty and owned by root. No file in
  `/etc/ssh/authorized_keys.d/` can give it a key, and `install.sh` writes only `root` there.
- **`AuthorizedKeysFile` drops `.ssh/authorized_keys2`** for every other account. This file is
  read first, so its value replaces the compiled default, which reads both files.
- **`DisableForwarding yes`** turns off TCP, stream-local, agent and X11 forwarding in one
  line. A forwarding request opens no session channel, so `ForceCommand` never runs. With
  `AllowStreamLocalForwarding` left at its default, `ssh -N -L` with the gate password reaches
  every unix socket the account can open.
- **`10-` sorts first.** Debian and Ubuntu include `sshd_config.d/*.conf` at the top of
  `sshd_config`, and sshd keeps the first value it reads, so this file wins over cloud-init's
  `50-cloud-init.conf`. A host whose `sshd_config` has no such include is refused.
- **`Match all` ends the block.** A Match block runs to the next Match or to the end of the
  configuration. Without it, every later keyword binds to `devbox-gate` alone.
- **`MaxAuthTries 3` sits inside the block.** Set globally, it binds root too, and OpenSSH
  counts each refused public key as one failure. An operator whose agent offers three other
  keys first then gets "Too many authentication failures" on every root ssh. The gate client
  sends one password with `PubkeyAuthentication=no`, so the limit still holds for the gate.
- **The login shell is `/usr/local/bin/devbox-gate`**, not `/usr/sbin/nologin`. sshd runs
  `ForceCommand` as `<shell> -c <command>`, so `nologin` refuses every forced command before
  the dispatcher starts. The dispatcher reads `$SSH_ORIGINAL_COMMAND` and ignores its own
  arguments, so a console login, which sets no such variable, is refused.
- **The sudoers line** allows exactly
  `devbox-gate ALL=(root) NOPASSWD: /usr/local/libexec/devbox/gate-root`. It is written to a
  temporary name that holds a dot, which sudo skips, checked with `visudo -cf`, then moved.
- **A broken sshd locks the operator out of a remote host**, so `sshd -t` runs before the
  reload, and a rollback is armed before it: a transient `systemd-run` unit puts the previous
  drop-in back after 120 seconds and reloads ssh. After the reload, `install.sh` opens a fresh
  root login with `ControlMaster=no`, and that login stops the timer only when the key it logged
  in with, which sshd writes to `$SSH_USER_AUTH` under `ExposeAuthInfo`, is in
  `/etc/ssh/authorized_keys.d/root`. A login that fails, or that only the home file admits, lets
  the host restore its old drop-in by itself.

The account's password stays locked until the operator's deploy sets it. A reinstall keeps it.

### 5.3 The dispatcher and gate-root

`server/bin/devbox-gate` reads `$SSH_ORIGINAL_COMMAND`. It refuses a newline, a carriage return
or a tab, splits the rest into words with `read -ra`, and never uses `eval` or `bash -c`. It
accepts a verb from a fixed list, checks the number of words and every word with the guards in
the library, then runs `exec sudo -n /usr/local/libexec/devbox/gate-root <verb> <words>`.
stdin, stdout, stderr and the exit code pass through. Every refusal exits 2.

`gate-root` runs as root and checks every word again, because it must not trust its caller.
The client applies the same guards before it sends, so one copy of each rule runs in three
places: `require_safe_name`, `require_safe_token`, `require_uint`, `require_env_name` and
`require_gate_max_seconds`. A caller names itself in `DEVBOX_GUARD_WHO`, which starts every
refusal.

**A new remote action is a new verb in BOTH programs**, with a test of every rejected shape.

| Verb | Words | What gate-root runs |
|---|---|---|
| `version` | none | `devbox-runner version` |
| `probe` | want, min | the handshake, the health line and the queue estimate in one line (`docs/targets.md` section 3) |
| `check-requires` | one token or more | `devbox-runner check-requires` (`docs/workspace-image.md` section 6) |
| `queue-estimate` | want, min | `devbox-pool queue-estimate` (`docs/pool.md` section 4) |
| `ensure-workspace` | slug, machine id | `devbox-runner ensure-workspace`, which answers the workspace's DSN |
| `lock` | slug, wait | `flock -w <wait>` on the worktree's lock file, prints `LOCKED`, then reads stdin to its end |
| `sync` | (an rsync server line) | `docker exec -i -u root ws-<slug> rsync --server <options> . /home/dev/<project>/` |
| `sync-finish` | slug, project, optional worktree | gives the tree to `dev`, then runs `devbox_sync_finish_script` as `dev` |
| `setup` | slug, project | the project's `DEVBOX_SETUP` inside the workspace |
| `run` | slug, project, want, min, max wait, max seconds, `verify` or `command` | `devbox-pool run` around a `docker exec` of the gate |
| `oom-count` | slug | `devbox-runner oom-count` |
| `memory-cap` | none | `DEVBOX_WORKSPACE_MEMORY` from `/etc/devbox/config` |
| `gc` | optional `--dry-run`, machine id, one slug or more | `devbox-runner gc` |
| `doctor` | none | one line each for `docker`, `devbox-runner`, `devbox-pool` |
| `pool-status` | none | `devbox-pool status` |
| `status` | machine id | `devbox-runner status` (`docs/specs/2026-11-12-devbox-status-design.md`) |

`gc` with an empty keep-list is refused, because the server deletes every workspace of the
machine that the list does not name.

### 5.4 Values cross on stdin

No verb takes a secret as a word. The `run` verb reads a header on its stdin: a count, then
that many `NAME=value` lines (the DSN and the forwarded variables), then the gate's own stdin.
gate-root writes the lines to a 0600 file under `/run`, passes it to `docker exec` with
`--env-file`, and removes it when the verb ends. `ps aux` is readable by every user on a host,
so an argument is a public string for as long as the process runs.

A value that holds a newline is refused, because an env file is one `NAME=value` per line and
a newline forges a second assignment.

### 5.5 The sync verb

`sync` is the one verb that carries a stream. The client runs
`rsync ... devbox-gate@<host>:sync/<slug>/<project>/`, and sshd hands the dispatcher the server
side of rsync. The dispatcher accepts it only for a push (`--sender` is refused), only when
every option is one word of rsync's option characters, and only when the destination is
`sync/<slug>/<project>/` or `sync/<slug>/<project>/.git-common/`, the git common dir that a
linked worktree needs.

Of the git dir, the client sends git's own entries alone: `HEAD`, `config`, `config.worktree`,
`packed-refs`, `shallow`, `refs/`, `reftable/`, `info/` and `modules/`, and `objects/` empty,
a submodule's too. No git object travels, because the objects are the history, and one
project's history was many GB on the first gate of each new worktree. A project that sets
`DEVBOX_GIT_OBJECTS=head` gets one pack of the current commit, which a second push sends
beside the first, and which the first push protects by name on the receiver. A main
checkout adds `.git/index` and the `.git/sharedindex.*` files of a split index, and a linked
worktree adds its own `worktrees/<name>/` folder. Other tools write
into the git dir too, such as an agent tool's gate logs and another tool's worktree archive,
and each of those once travelled with every gate. An `H` rule hides every other entry from the
sender, so `--delete` removes the copy that an older client sent. On a main checkout an `R`
rule ahead of the project's exclude rules lets the receiver delete it, because a project line
such as `logs/` protects a path on the receiver.

**The rsync receiver runs inside the workspace container, never as root on the host.** Code in
a workspace has container root (`dev` has passwordless sudo), so it can plant any symlink in
the volume. A receiver on the host that checks the destination's real path and then starts
rsync loses a race: rsync follows a parent symlink when it writes its temp file and renames
it, so a loop that swaps the project directory for a symlink to a host path writes there as
host root. Inside the container, a symlink resolves in the container's own mount namespace, so
the container stays the boundary. The host needs no `rrsync` and no python3.

### 5.6 The run verb and a client that goes away

Over the gate account, the parent of `devbox-pool run` is gate-root, run by sudo. Neither one
exits when the ssh session ends, so a "parent is gone" test on the pool's own parent never
fires. gate-root walks up from its parent past every `sudo` to the first `sshd` or
`sshd-session` process, and names it in `DEVBOX_POOL_WATCH_PID`. The pool watches that process
and stops the gate when it ends. sudo resets the environment, so a client cannot set the
variable. When no such process is found, gate-root sets nothing and warns on stderr, rather
than watch the wrong process.

## 6. The client transport

`client/libexec/devbox-transport` holds the two calls every client program uses:
`devbox_gate <verb> <words>` and `devbox_gate_rsync <rsync args> <remote path>`. It refuses a
word outside `A-Za-z0-9._:/+~=@%-` before ssh starts.

### 6.1 The password reaches ssh through SSH_ASKPASS

`client/libexec/devbox-askpass` prints `$DEVBOX_GATE_PASSWORD` with the `printf` builtin. The
variable is set only in the environment of the ssh process, never exported to the gate.
Every ssh to a deployed target carries `SSH_ASKPASS_REQUIRE=force`,
`PreferredAuthentications=password`, `PubkeyAuthentication=no` and
`NumberOfPasswordPrompts=1`. This needs OpenSSH 8.4 or later, and `devbox doctor` checks the
version.

### 6.2 One connection per target per run

Each run opens one `ControlMaster` per target, with a control path in a private directory
named by the run's own pid: `$XDG_RUNTIME_DIR/devbox`, or `${TMPDIR:-/tmp}/devbox-<uid>`, at
mode 0700. A directory that is a symlink or that another user owns is refused. `%C` alone
hashes only the host, the port and the user, so without the pid every run on the laptop shares
one master. sshd allows 10 sessions per connection, and each run holds two, so about the sixth
concurrent run is refused.

The master is opened first, with `-f -N` and its stderr in a file. A master that goes to the
background keeps the streams it started with, and one started inside `$(... 2>&1)` holds that
pipe open for as long as it persists. The run closes its master with `ssh -O exit` from its
EXIT trap.

**The `run` verb takes a connection of its own**, with `ControlMaster=no` and
`ControlPath=none`. Over the master, the sshd session that gate-root watches is the master's
connection, which outlives a killed run. On its own connection, that process ends exactly when
the client does. A run therefore authenticates twice: once for the master, once for the gate.

### 6.3 Host keys are pinned

Each deployed target names the SHA256 fingerprint of its ed25519 host key in
`DEVBOX_TARGET_<NAME>_HOSTKEY`. The operator's deploy prints that line. Every ssh carries
`UserKnownHostsFile=~/.config/devbox/known_hosts`, `StrictHostKeyChecking=yes`,
`HostKeyAlgorithms=ssh-ed25519` and `GlobalKnownHostsFile=/dev/null`, so that file is the only
record. ssh never adds a key to it.

Before any connection that could send the password, `devbox_gate_pin` reads every entry the
file holds for the address, and each one must equal the pin. With no entry, it runs
`ssh-keyscan -t ed25519`, computes the fingerprint of the answer, and writes the entry only
when it equals the pin. ssh-keyscan sends no password.

A key that is not the pin stops the run before any password is sent. The message names the
target and both fingerprints, and says the cause is a reinstalled host or a man in the middle.
Trust on first contact is not enough here: the client probes every target on its own, often
from an agent that nobody watches, so a fingerprint printed for a person to compare is never
compared. A man in the middle on the first contact, from a laptop on a public network, would
receive the gate password, and that password opens every target.

### 6.4 The laptop's ssh config stays untouched

`~/.ssh/config` is global, mutable, shared with every other tool and hard to reverse safely.
The client reaches a host through the transport above and needs no entry there. Only
`devbox ssh-install` writes that file, between marked delimiters, and only when the operator
asks for it by name, for the operator's own root access. `devbox doctor` prints the block and
changes nothing.
