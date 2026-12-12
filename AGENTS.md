# Working in this repository

devbox is bash. It has two halves that run on different machines and one library that both
halves load.

The design reasoning lives in `docs/`: `docs/architecture.md` (the two halves, the gate
account, the handshake), `docs/targets.md` (target choice, the watchdog), `docs/pool.md` (the
token pool and the queue), `docs/workspace-image.md` (the image and its probes) and
`docs/rented-targets.md` (RunPod and Hetzner). A comment that cites a design section points
there.

The manual is in two files. `docs/reference.md` is the project user's: the project contract,
the rented targets, CI, the subcommands, the handshake and the exit codes. `docs/operating.md`
is the host operator's: the deploy, a new host, the reconcile, the broker and the disk rescue.
`README.md` holds the introduction, the install and a first gate, and links both.

## Layout, and where each part runs

| Path | Runs on | Job |
|---|---|---|
| `client/bin/devbox` | laptop | the CLI: parses the subcommand, dispatches to `libexec/`; `result` to `devbox-result`, `probe` to `devbox-probe`, `ci` to `devbox-ci`, `cancel` to `devbox-cancel`, `setup` to `devbox-setup` |
| `client/libexec/devbox-verify` | laptop | the plan of the steps of `.devbox/steps`, or `DEVBOX_VERIFY` as one step `verify`, before any target is asked: `--plan` prints it and a plan whose every step carries writes its record, both with no ssh (`docs/specs/2026-11-14-client-owns-the-gate-design.md`); the cancel of this checkout's older gate and the TERM trap that tells 14 from 143; target selection, then one join per eligible target (a free lane with `lock`, a place in its queue with `run` in hold mode), the first grant, the `seed` verb after `ensure-workspace` on a deployed target with its one `==> seed:` line and never a gate failure, setup under that grant, `go`, gate, with the gate's stdout copied to the record's log and the runner's result and trace lines kept off the terminal; the gate's code, the first failed step's in plan order; the record and the verdict line; after a complete gate, `steps_traces` joins the runner's trace chunks per step and `devbox_plan_learn` merges them into the maps and gives each passed step its learned key (`docs/specs/2026-11-14-learned-selection-design.md`); `--step <name> --shard <i>/<n>`, one shard of one runner step; the `requires=` tokens of the steps that run added to `DEVBOX_REQUIRES`; the same steps on this laptop for `--local`, with the declared services in docker through `devbox_services_local_up` and `devbox_services_local_down`, the `DEVBOX_QUEUE_FULL_ACTION=local` fallback and a checkout with no `.devbox.env` that `DEVBOX_LOCAL_GATE` allows; `steps_setup_local`, `devbox_setup_local` of devbox-config before the services, for `--local` under a non-empty `CI` unless `--no-setup`, or with `--setup`, a failed setup's own status its exit, and `--setup` or `--no-setup` without `--local`, or both, refused with exit 2; `devbox cancel` as `--cancel`; the one stderr line of a forced deployed target whose estimate is not `now` while another target of `DEVBOX_TARGETS` would start the run now, after one probe of the others (`docs/targets.md` section 4); the run file of `devbox status`, `<private dir>/runs/<pid>`, rewritten at each phase and removed by the EXIT trap |
| `client/libexec/devbox-setup` | laptop | `devbox setup`: `devbox_setup_local` of devbox-config in the checkout root, with the skip and the key of `devbox verify --local`, no step and no service; the setup's own status its exit, 2 for a usage error, a directory outside a git checkout or a refused config |
| `client/libexec/devbox-steps-file` | laptop | sourced by verify, probe and ci: parse and check `.devbox/steps` into `STEP_NAMES` and the `STEP_*` arrays (spec section 6.7), `STEP_DIR`, `STEP_SHARDS`, `STEP_REQUIRES`, `STEP_MEMORY` and `STEP_CGROUP` among them, `each=` expanded, refused by line number with exit 2; `select=related` read, ignored and named in one warning line; `devbox_steps_from_verify`, the one step `verify` of a `DEVBOX_VERIFY` |
| `client/libexec/devbox-plan` | laptop | sourced by verify: each step's key over the manifest of the sync, over its `inputs=`, else the learned inputs of its map, else every synced file, with the base, the map base, the trace base and the map context of every step of the gate computed before any map is read, also under `--step`, and the map's setup key, `_devbox_plan_map_setup_key`, the setup key over each lock file with the devbox client's own entries left out by awk, and `PLAN_UNPINNED` of `devbox_map_unpinned`, which `devbox_map_select` compares and `devbox_plan_learn` writes as `<run-id>.unpinned` beside the record, then carry, select, narrow or run (learned-selection spec, sections 5.6 and 6), a select or narrow step whose runner configuration (`_devbox_plan_config_changed`) changed since its last full run or the record it narrows by run in full; the test files of a runner step by the runner's name rule, the selection of `devbox_map_select` with each file's reason, the `trace 1` of a step to trace, and the file split of `--shard`; `devbox_plan_learn` and `devbox_plan_rekey` after a gate; `devbox_rerun_setting`, the flag, the environment, the config, then `changed`; the plan file the runner reads, with a `memory` line per `memory=` and a `cgroup` line per `cgroup=`, and `devbox_plan_print` for `--plan` |
| `client/libexec/devbox-record` | laptop | sourced by verify, plan and result: the record of each gate under `<git common dir>/devbox/records/`, `<run-id>.record` beside its `.files` manifest, `.log` and, from `devbox_plan_learn`, `.unpinned`, written by rename and pruned to 200 with them; the step modes `full`, `narrowed`, `selected` and `shard`, and the seconds of each `file` line; the queries the plan carries, narrows and selects by, which skip a shard's lines, and `devbox_record_durations` for the shard split; the verdict line; `devbox_record_failures`, the `verify: failures <json>` line verify prints after a red verdict, one entry per failed step, and the awk `js()` and `num()` it shares with `devbox result --json` |
| `client/libexec/devbox-result` | laptop | `devbox result`: the newest record of this branch, else of any branch; `--failed-steps`, `--failed-files [<step>]`, `--log <step>`, and `--json`, the record as one JSON object built with awk's printf |
| `client/libexec/devbox-map` | laptop | sourced by plan and verify: the map of each step and context, `<git common dir>/devbox/maps/<step>.<ctx>.map`, written by rename (learned-selection spec, sections 5.5 and 5.6; gate-overload spec, section 6): `<ctx>` from `devbox_map_ctx`, of the map base and the map's setup key for a runner step and of the trace base for a step with no runner, each base over `DEVBOX_TRACE_FORMAT` and never the client version, the map's setup key the setup key with the devbox client's own entries left out of each lock file; every function below takes the step and its `<ctx>` and reads or writes that context's map alone; `devbox_map_update` merges one run's trace, drops after a full run that passed with a complete trace each test file it did not run, and then keeps the 8 newest `<step>.<16 hex>.map` of the step by mtime, `devbox_map_select` prints each test file to run with its reason, comparing a `package.json` or `pyproject.toml` by its `devbox_map_unpinned` line, its hash with every line that names the devbox client left out by sed, where the current tree or the pass's `<run-id>.unpinned` holds one, `devbox_map_step_inputs` the learned inputs, and the readers `devbox_map_state`, `devbox_map_step_traced`, `devbox_map_untraced`, `devbox_map_test_files`, `devbox_map_reads_setup`, `devbox_map_context`, `devbox_map_step_run` and `devbox_map_uncollected`, the test files of a map an older client wrote that the step's last full run, which passed, no longer collected, which the plan keeps off every list of the step; an older client's `<step>.map` is never read, written, renamed or removed |
| `client/libexec/devbox-services` | laptop, and its workspace half printed into the hooks script | sourced by devbox-config when a gate declares `DEVBOX_SERVICES`: `devbox_services_hook`, the shell text that starts or reaches postgres, redis, rabbitmq and minio in a workspace before the first step, a redis it starts with the runner's arguments, `--latency-monitor-threshold 100` among them, with the run's vhost and bucket and the cleanup when the gate ends; `devbox_services_local_up` and `devbox_services_local_down`, the docker containers of `--local` and CI |
| `client/libexec/devbox-probe` | laptop | `devbox probe [--local] <rev>`: the failed test files of the newest record, run with `<rev>`'s step commands in the worktree `<git common dir>/devbox/probe` under a lock, through devbox-run or here, one `probe <step> <path> pass\|fail` line per file; `devbox probe --record [--local] [--from <worktree>] [--wait <s>] <files...>`: the named failed files, run in the current checkout with the step commands of the `--from` checkout, no worktree, the same lock, then the line of `devbox_record_failures` when a file fails |
| `client/libexec/devbox-ci` | laptop | `devbox ci matrix`: the GitHub Actions matrix of `.devbox/steps`, one entry per step and per shard of a step with `shards=`; `devbox ci cache`: one JSON object, built with printf, of the setup's cache key (the sha256 of `devbox_setup_key` and `uname -s -m`) and paths (the output beside each lock file of `DEVBOX_SETUP_LOCKS`, the `DEVBOX_SETUP_OUTPUTS` paths, the key directory), and `"paths":[]` for a setup other than exactly `devbox_install_locks` that sets no `DEVBOX_SETUP_OUTPUTS`, or no setup |
| `client/libexec/devbox-cancel` | laptop | sourced by verify after devbox-targets: one gate per checkout, the marker `<private dir>/gates/<lane-1 slug>.gate`, the TERM to an older client, the `cancel` verb to its target, the 14-or-143 decision of a TERM; run as a program, it is `devbox cancel` and execs devbox-verify `--cancel` |
| `client/share/steps/devbox-steps` | laptop for `--local`, and written into each workspace by the hooks script of a verify gate | the step runner of spec section 6.3 and learned-selection sections 5.3, 5.6 and 7: the steps of a plan in parallel by `after=`, each in its `dir=`, one log per step, the ledger `step` lines and the plug-in of a `runner=` step, its file list (selected, narrowed or resumed, never `--exclude`), run in batches when the command with every file passes 96 KiB, because a wrapper such as npx joins it into one argument, its worker option and `DEVBOX_WORKERS` for every step; the memory budget, the workspace limit less 4 GiB, which starts a step only while its reservation fits (`docs/specs/2026-11-16-step-memory-budget-design.md`); the cgroup `devbox/<name>` of a `cgroup=nested` step whose shell sits at depth 0 or 1, made and removed with `sudo -n`, and the step failed with code 2 when it cannot be moved; the `strace -f` trace of a step with `trace 1` and the `devbox-steps: untraced` line when it cannot run; the `devbox-steps: trace` chunks after every step ended, then one `devbox-steps: result` line per step at the end; a plan in which one step runs streams that step |
| `client/libexec/devbox-sync` | laptop | shared source and Git sync |
| `client/libexec/devbox-run` | laptop | `devbox run -- <command>`: hands the command to devbox-verify, which holds the whole path, so the two cannot drift |
| `client/libexec/devbox-requires-local` | laptop | check this machine against `DEVBOX_REQUIRES` tokens, for the `DEVBOX_QUEUE_FULL_ACTION=local` fallback |
| `client/libexec/devbox-runpod` | laptop | CPU rental, execution and confirmed cleanup |
| `client/libexec/devbox-runpod-postgres` | RunPod CPU pod, as root | the pod's own pgvector Postgres 16 and DSN when a project sets `DEVBOX_NEEDS_POSTGRES=1` |
| `client/libexec/devbox-hetzner` | laptop | sourced by verify and status: create or reuse this worktree's Hetzner server from the newest `devbox=workspace` snapshot, hand verify a target it reaches with the gate transport, and confirmed deletion; `devbox hetzner up\|status\|down` |
| `client/libexec/devbox-rented` | laptop | sourced by devbox-runpod, devbox-hetzner, devbox-status and `infra/deploy hetzner-snapshot`: one provider API request with the token in a header file, the record write by rename, the rental name, RunPod's API address and `runpod_owner_name`, the test of a RunPod rental's name |
| `client/libexec/devbox-compare` | laptop | run both gates, diff the outcome |
| `client/libexec/devbox-gc` | laptop | reap workspaces whose worktree is gone, on every target; the keep-list holds every lane slug from 1 to the `DEVBOX_LANES` of each live worktree's committed config |
| `client/libexec/devbox-doctor` | laptop | prove every prerequisite, name each one that fails, one block per target, with the host's CPU limit, soft memory limit and swap as `ok` or `skip`, never `ok` for a limit the host says it cannot set, and its admission rule as `ok` with the idle CPU share and the two pressure readings or `skip` with the reason it admits on tokens |
| `client/libexec/devbox-status` | laptop | `devbox status`: sends the `status` verb to every target in parallel and prints one line per target with a bar for the grants' hints, busy cores and memory, the running jobs, the `queued` runs from the host's tickets, and swap while the host uses it, then one table of every gate, read-only; it writes the unreachable cache and never reads it. `--watch` redraws the view every interval over one ssh master per target for the session, with one job per target at most. The rentals: the RunPod and Hetzner records of every worktree, one GET per provider, the pod's idle state over the record's ssh config, and this worktree's ready Hetzner server as a target; GET alone, no record written, the APIs and pods at most every 30 seconds in watch mode. The tickets of one run on several targets, which carry one run id, are one row whose target cell joins those targets with `+`. The runs on this laptop are table rows, the lane wait as phase `lock`: the run files of verify and run, joined with a target's gates on target and slug or on the run id, `lost` when every target the run names answered without the gate for over a minute, named `<repository>/<worktree>` from the file's path and marked when the repository is the one status runs in, and a file whose pid is gone or recycled is removed |
| `client/libexec/devbox-config` | laptop | sourced: the one data parser, for `.devbox/config.env` and `.devbox.env`, where `.devbox.env` is found, and the `DEVBOX_STRICT=1` rule that lets the environment win, which verify and status share; `DEVBOX_LANES` from the committed config alone, 2 when it sets none, which verify and gc share; `DEVBOX_RERUN`, `DEVBOX_SETUP_INPUTS`, `DEVBOX_SETUP_OUTPUTS` (a path may start with `~/`), `DEVBOX_SHARED_INPUTS` and `DEVBOX_LOCAL_GATE`, and `DEVBOX_VERIFY` optional beside `.devbox/steps`; `devbox_lock_files`, the tracked `uv.lock`, `package-lock.json`, `pnpm-lock.yaml` and `yarn.lock` the default setup installs, and `_devbox_install_lock`, which fails by name on a machine without the lock file's tool and removes pnpm's workspace state before `pnpm install`; `DEVBOX_SERVICES`, `DEVBOX_SERVICE_ENV`, `DEVBOX_WORKER_MEMORY` and `DEVBOX_STEP_MEMORY` from the committed file alone, with `DEVBOX_NEEDS_POSTGRES` and `DEVBOX_DB_URL_VAR` made one with them, and `devbox_service_var`; the hooks script, with the setup skip of `DEVBOX_SETUP_INPUTS` and its outputs check, which asks for each `DEVBOX_SETUP_OUTPUTS` path too, no symlink repair under `DEVBOX_HOOKS_TARGET=local`, `devbox_setup_local`, the setup on this machine that verify and `devbox setup` share, `DEVBOX_WORKER_MEMORY` and `DEVBOX_STEP_MEMORY` as bytes, the services text of devbox-services, and `devbox_steps_hooks`, the runner and the plan for all three remote paths and `--local` |
| `client/libexec/devbox-targets` | laptop | sourced by verify, gc, doctor and status: the parallel probe and its limits, `devbox_select` (`docs/targets.md` section 4, a pure function, one `join` line per eligible target and the affinity grace of rule 1), affinity and the unreachable cache |
| `client/libexec/devbox-ssh-install` | laptop | write, print or remove this host's `~/.ssh/config` block, for the operator's root access |
| `client/libexec/devbox-transport` | laptop | sourced by verify, gc, doctor and status: one gate verb over ssh, or one rsync, as `devbox-gate` with the gate password, and `devbox_gate_spawn`, one verb in the background with ssh as the direct child, for the joins; the private dir, and in it the run file that verify writes and status reads, with its run id, whose first word `devbox_run_id_prefix` hashes from the machine id, and the targets of a run that waits on several joined by `+`; `devbox_pid_identity`, the pool's pid start time test; `devbox_protocol_repair`, the two repairs of a protocol mismatch |
| `client/libexec/devbox-askpass` | laptop | the `SSH_ASKPASS` helper: prints the gate password from ssh's environment, never from an argv |
| `client/share/ledger/` | laptop, and copied into each workspace by the hooks script of a verify gate | the ledger tools of a resumable gate (`docs/specs/2026-11-13-resumable-gates-design.md`): `devbox-ledger`, the step helper; `vitest-ledger.mjs` and its pure `ledger-core.mjs`, the vitest reporter and the exclusion helper; `devbox_ledger.py`, the pytest plugin; `devbox-trace-hook.mjs`, the vitest worker hook the runner loads with `NODE_OPTIONS=--import` for a traced step, which writes `vitest-<pid>[-<thread>].trace` and the `.modules` side file the reporter reads (learned-selection spec, section 5.2) |
| `deploy.sh` | laptop, acts on the host | build the image, run `server/install.sh`, then prove the image |
| `infra/deploy` | laptop, or the CI of a deployment directory; acts on the host | the operator CLI. `init <dir>` writes a deployment directory from `infra/template/`, with a fresh gate password in its `.env.production` at mode 0600, and refuses a directory that exists and is not empty. Every other command reads the deployment directory that `DEVBOX_DEPLOY_DIR` names. A deploy of one target, several or `--all` from its `targets/` runs `bootstrap.sh` and `deploy.sh`, sends the gate password and the alert URL on stdin, and prints the two `.devbox.env` lines of the target, `DEVBOX_TARGET_<NAME>` and the pin `DEVBOX_TARGET_<NAME>_HOSTKEY`, read over the operator's root ssh. `secrets` runs `infra/github-secrets.sh`, `client-env` runs `infra/devbox-env`, and `hetzner-snapshot` builds the snapshot rented Hetzner servers start from, through the Hetzner API, from the directory's `hetzner/snapshot.env`. `drain <target> [--reason <text>]`, `undrain <target>` and `drain-status <target>` run `devbox-runner drain on`, `off` and `status` over the operator's root ssh, the reason checked with `devbox_drain_reason_ok` and sent on stdin to a constant remote command; `restart <target> [--timeout <s>] [--yes]` drains, runs `devbox-runner drain wait` with the time left (8100 s by default, a new connection when ssh drops), reads the boot id, runs `systemctl reboot`, waits 900 s for a new boot id and 300 s for a health line no older than 90 s, undrains and waits 300 s for `ok`; a host drained before keeps its drain, without `--yes` it reads the status, prints the plan and exits 4, and a host not idle in time exits 5 and stays drained |
| `DEVBOX_DEPLOY_DIR` | laptop and CI, in the environment | the deployment directory every `infra/` program reads. Unset, or not a directory, is refused with exit 2 by every `infra/deploy` command but `init`. The template's `deploy` sets it to its own directory. devbox itself holds no secrets file, no target file, no snapshot config and no deploy workflow of any operator |
| `infra/bootstrap.sh` | devbox host, as root, sent on stdin by `infra/deploy` | the host part `server/install.sh` does not own: the fail2ban `sshd` jail, and with `DEVBOX_FIREWALL=1` the nftables table `inet devbox_firewall` |
| `infra/read.sh` | laptop and CI, sourced | the one reader of a deployment directory, every path under `DEVBOX_DEPLOY_DIR`: the target names in `targets/`, one target file (it refuses a key no reader takes, and takes every key deploy.sh reads, `DEVBOX_ADMIT_BUSY_DELAY` among them), `.env.production` and `hetzner/snapshot.env`; `INFRA_COMMANDS`, the command words no target may take, `drain`, `undrain`, `drain-status` and `restart` among them. For `infra/deploy`, `infra/ci-ssh`, `infra/github-secrets.sh` and `infra/devbox-env` |
| `infra/ci-ssh` | CI runner of a deployment directory | the deploy workflow's setup: the deploy key from stdin, an ssh config and a known_hosts built from each target's recorded host key, and whether the runner must join a private network to reach a target. A target with no recorded key is refused by name |
| `infra/github-secrets.sh` | laptop | behind `infra/deploy secrets`: push the keys of `.env.production` to the `production` environment of the GitHub repository that the deployment directory's `origin` names, each on `gh secret set --env production`'s stdin, after it restricts what that environment deploys; then delete any repository-level copy. `--dry-run` prints every API call and name, and calls nothing |
| `infra/devbox-env` | laptop | behind `infra/deploy client-env`: write or update a consumer checkout's `.devbox.env` from the deployment directory's `targets/` and `.env.production`, by rename at mode 0600, printing key names only |
| `infra/template/` | copied by `infra/deploy init` | the files of a new deployment directory: `README.md`; `deploy`, the wrapper that fetches devbox at that tag into `.devbox/`, sets `DEVBOX_DEPLOY_DIR` and runs `.devbox/infra/deploy`; `.gitignore`; `.env.example`, the master of `.env.production` under the env layout rule; `targets/example.env.example`, every key of a target file; `hetzner/snapshot.env`; and `.github/workflows/deploy.yml`, the CI deploy. No secret and no real target. `init` writes `DEVBOX_VERSION`, the devbox commit every deploy runs as `<tag> <40-hex sha>`, from `VERSION` and the HEAD of its checkout, and `.env.production` beside these files |
| `.github/workflows/verify.yml` | GitHub runner | the definition of done below and the export check: the tests as four parallel jobs of `run-tests.sh --shard <i>/4`, then shellcheck and the export check in one job. No secret |
| `client/ci/gate.yml` | GitHub runner of a project that calls it | the shared CI gate, a `workflow_call` workflow that `tools/export-client.sh` writes to `.github/workflows/gate.yml` of the client tree with `DEVBOX_WORKFLOW_MAJOR` from `VERSION`, served as `launchwrighthq/devbox-client/.github/workflows/gate.yml@v<major>`. `plan` reads the toolchain from the checkout, installs the client the project pins in `package.json` or `pyproject.toml`, refuses another major, and prints the matrix of `devbox ci matrix` less `skip-steps` (an empty one fails) and the cache of `devbox ci cache`; `setup` runs `devbox setup` once on a cache miss and saves it; `step` runs `devbox verify --local --step --shard` per entry. No client version, no secret, every action pinned to a SHA, every input through `env:` |
| `server/install.sh` | laptop, acts on the host | install the server half over ssh, and the pinned `sysbox-ce` when `DEVBOX_FEATURES` names `docker`; ensure `nft` and `nsenter` on every host (the `nftables` and `util-linux` packages), never enabling `nftables.service`; record the host keys in `/etc/devbox/config`, those of the late-binding queue and the six admission keys (`DEVBOX_ADMISSION`, `DEVBOX_ADMIT_SETTLE`, `DEVBOX_ADMIT_BUSY_DELAY`, `DEVBOX_ADMIT_CPU_IDLE`, `DEVBOX_ADMIT_MEMORY_PRESSURE`, `DEVBOX_ADMIT_IO_PRESSURE`) and `DEVBOX_HEALTH_DISK_MAX_PCT`, refused at or below the rescue trigger, included; write root's keys to `/etc/ssh/authorized_keys.d/root`, merged from `/root/.ssh/authorized_keys` and never emptied, and the sshd drop-in that reads that file before `.ssh/authorized_keys` and whose `Match User devbox-gate` block reads no key file and ends a connection whose client stopped answering in 60 s (`ClientAliveInterval 15`, `ClientAliveCountMax 4`); give the host `DEVBOX_SWAP_SIZE` of swap, or `provision: FAILED` |
| `server/workspace/` | read on the laptop, probes also deployed to the host | the image manifest: `Dockerfile.base` (with `strace`, for the trace of a step), `base.probe`, one `<name>.Dockerfile` and one `<name>.probe` per feature, `minio` among them for the `minio` service, and `render.sh` |
| `server/bin/devbox-runner` | devbox host | `ensure-workspace`, `seed`, `gc`, `gc-volumes`, `gc-databases`, `gc-rescue`, `gc-vhosts`, `broker-check`, `check-requires`, `oom-count`, `reconcile`, `watchdog`, `status`, `drain`, `version`. `drain` with `on [<reason words>]`, `off`, `status` or `wait [<seconds>]` is the operator's, run as root and by no gate verb: `on` writes `/etc/devbox/drain`, `<epoch> [<reason>]`, by rename, `off` removes it, each rewrites the drain's words in `/run/devbox/health` at once with the watchdog's epoch kept, `status` prints the drain, the health line and the pool snapshot's grants and tickets, and `wait` returns 0 after two reads of the snapshot `DEVBOX_DRAIN_POLL_SECONDS` apart that show no grant, 75 past its seconds, 1 when the drain is lifted or the pool gives no snapshot 12 times, 2 on a host that is not drained. `seed <slug> <machine-id> <project>` copies an idle workspace of the same owner and project, its lane lock held shared, into a new one, the copy in a `docker run --rm --network none` helper of the workspace image with the source read-only and no host path, staged in the target and moved in by rename(2), leaves out the Postgres password, `.ssh` and the ledger, and answers one line, `seed warm`, `seed copied <source> <MiB> <seconds>` or `seed cold <reason>`. `ensure-workspace` first removes an existing workspace that is not running, or in which `docker exec <c> stat -c %u /etc/passwd` does not print `0` (`workspace_needs_recreate`), with one `devbox-runner: warning:` line, and creates it again over its volumes. `ensure-workspace` creates under `/run/devbox-locks/<slug>.create`, because the run holds the lane's `<slug>.lock`, and writes the new container's idle CPU limit, or a live grant's, and its `memory.high`. After the socat forwarders start, `ensure-workspace` loads the kernel forward: the table `ip devbox_forward` in the workspace's network namespace, through `nsenter -t <pid> -n` from the host, one nat rule per port of `WORKSPACE_FORWARDS` to that service's address on the devbox network, a masquerade, `route_localnet` on `all` and `lo` there alone and a `raw` prerouting drop of the loopback range `127/8` from any interface but `lo`; one connect to `127.0.0.1:5435` and the rule's counter prove it, and any miss resets `route_localnet`, deletes the table, keeps socat and prints one `devbox-runner: warning:` line, never a failure. `ensure-workspace` starts the workspace's redis-server with `--latency-monitor-threshold 100`; then, started or found running, the runner moves that server from the host into the leaf cgroup `devbox-redis` beside `init.scope` under the container's cgroup, with `memory.swap.max` 0, on every call; a container cgroup whose `cgroup.subtree_control` enables no memory (plain runc), a server that does not appear within 5 s or a refused write keeps the server where it is and prints one `devbox-runner: warning:` line, never a failure. `reconcile` check 6 writes `memory.high` back, and the idle CPU limit of a workspace no grant names, under `--restore-limits`. The watchdog counts a gate's wall clock and stall from the meta `go` line, and reads `degraded swap <pct>%` past `DEVBOX_HEALTH_SWAP_MAX_PCT` and `degraded disk <pct>%` at `DEVBOX_HEALTH_DISK_MAX_PCT`, above the rescue trigger, never at it, and `degraded drained by the operator since <UTC time>: <reason>` while `/etc/devbox/drain` exists, the drain's words first and a `down` kept `down`. `status <machine-id>` is the host half of `devbox status`: the pool's snapshot, then, outside the pool lock, the owner of each gate from its `devbox.machine` label, its cgroup figures and the watchdog's stop reason, with swap in the host record and the run id in each ticket record |
| `server/bin/devbox-pool` | devbox host | the pool. Under `DEVBOX_ADMISSION=pressure`, the default, it grants the head of its queue when no job runs, or when fewer than `DEVBOX_MAX_JOBS` jobs run, at least `DEVBOX_ADMIT_CPU_IDLE` percent of all cores are idle over about 10 s, from the `cpu` line of `/proc/stat` as the difference of readings the queued process keeps in memory, and `/proc/pressure` memory `some` and io `full` avg10 are below their `DEVBOX_ADMIT_*_PRESSURE` limits and the newest grant is `DEVBOX_ADMIT_SETTLE` seconds old, and the head has queued since its ticket's arrival for its busy wait, `DEVBOX_ADMIT_BUSY_DELAY` (60 s, 0 for none) times the share of its want the free cores of this pass (the idle share times the cores, rounded down) cannot cover; `queue-estimate` answers `now` only with that wait 0, and its model and `snapshot`'s grant each ticket no earlier than its arrival plus its wait, and nothing while the rule refuses the head now on the job limit, the memory rule, the idle share or a pressure limit until the first running job projected to end, `unknown` when every running job is past its median; the grant is a worker hint, the cores over the running jobs plus one, at least 2, at most the want, and the held and total it reports are the hints and the core count; it writes `cpu.weight` by grant age at every grant and release; `admission`, the doctor line of the rule, the readings and the busy wait, with the free cores, the head's want and its wait left; with no pressure readings, or under `tokens`, the vCPU token pool of `pool_may_grant`. Either rule admits a job only while `MemAvailable` less `DEVBOX_MEMORY_RESERVE` is at least `DEVBOX_MEMORY_HEADROOM`; a queued run reads its capacity again on every wait pass, when `/etc/devbox/config` changed, and keeps its last good values over a refused one; `run --hold`, a grant that waits for `go` from the client within `DEVBOX_HOLD_PREP_SECONDS`, else releases and exits 80, and reads the env header that follows `go`; a queued `run --hold` tests its stdin on every wait pass, leaves the queue at its end with exit 0 while its watched session process may live, and keeps a line read there for the hold; the CPU limit of each grant in the workspace's cgroup, and the idle limit at the release; `--label`, the history slug, lane 1's, and `--run-id`, the third line of a ticket; `stop`, the watchdog's way to stop one run, and gate-root's for the `cancel` verb; `snapshot`, one record per grant and ticket for `devbox-runner status`, a grant record ending in its run id and container for `cancel`. `queue-estimate` and `snapshot` run one queue simulation, `_simulate_queue`. While `/etc/devbox/drain` exists it grants nothing under either rule, rule 1 on an empty host included, every running grant goes on and every ticket keeps its place; `queue-estimate` answers `unknown` after a `never`, `snapshot` puts no start on a ticket, and `status` and `admission` name the drain |
| `server/bin/devbox-gate` | devbox host, as `devbox-gate` | the sshd ForceCommand and login shell of the gate account: splits `$SSH_ORIGINAL_COMMAND` with `read -ra`, checks the verb and every word, runs `sudo -n gate-root`. The verbs: `version`, `memory-cap`, `doctor`, `pool-status`, `check-requires`, `queue-estimate`, `probe`, `ensure-workspace`, `seed`, `lock`, `sync` (sent as `rsync --server`), `sync-finish`, `setup`, `run`, `oom-count`, `gc`, `status`, `ledger` and `cancel`. `seed <slug> <machine-id> <project>` copies a warm sibling workspace into a new one before its first sync. `ledger <slug> <project>` prints the workspace's ledger of a resumable gate, read-only. `cancel <lane-1 slug> <machine-id> <run-id>` lets a newer `devbox verify` stop the older gate of its checkout. `lock <wait> <slug1> [<slug2> [<slug3> [<slug4>]]]` takes one to four lane slugs; `run <slug> <project> <want> <min> <max-wait> <gate-max-seconds> <mode> <history-slug> <run-id>` takes nine words |
| `server/libexec/gate-root` | devbox host, as root | installed to `/usr/local/libexec/devbox/gate-root`: checks every word again, then runs the verb. `seed` runs `devbox-runner seed`; `lock` tries each lane's flock without blocking, lane 1 first, once a second until the wait passes, and answers `LOCKED <slug>`; `run` starts `devbox-pool run --hold`, which reads the env header after `go`; `doctor` adds the `cpu-limit`, `memory-high` and `swap` lines, each `ok` or `skipped <reason>`; `ledger` reads `/home/dev/.devbox/ledger/<project>.ledger` as `dev` inside the container, and refuses one over 4 MiB; `cancel` finds the grant of that run id and lane-1 slug in the pool's snapshot, checks that its container's `devbox.machine` label is the caller's, and stops it with `devbox-pool stop` and the reason `cancelled by a newer gate of this checkout`. `doctor` adds the `admission` line from `devbox-pool admission`: `ok`, `skipped <reason>` or `failed <reason>`. On a rented Hetzner server it holds the shared activity lock for each verb |
| `server/bin/devbox-image-check` | laptop, acts on the host | run every probe inside the image, over ssh |
| `server/bin/devbox-runpod-runtime` | RunPod CPU pod | entrypoint, activity locks and supervised idle self-termination |
| `server/bin/devbox-hetzner-runtime` | rented Hetzner server, as root, shipped in its cloud-init user data | `boot`: the idle watcher unit and the block unit, the DOCKER-USER block of 169.254.169.254, the removal of cloud-init's copies of the user data, then chpasswd for devbox-gate; `watch`: idle self-deletion; `block`: the DOCKER-USER rule, run by `devbox-hetzner-block.service` before `docker.service` on every boot |
| `server/bin/devbox-rented-idle` | RunPod pod and rented Hetzner server, sourced | the idle clock and the activity lock both runtimes and gate-root share |
| `server/systemd/` | devbox host | one service and five schedules: `devbox-watchdog.service` runs `devbox-runner watchdog`, a pass every 30 seconds that writes `/run/devbox/health`, ends a transaction that blocks a gate, stops a gate past `DEVBOX_GATE_MAX_SECONDS` or one that does no work, alerts through `/etc/devbox/alert-url`, and on every second pass runs reconcile, which removes stale run files, returns stuck grants that are idle or whose client is gone, stops orphans older than 12 hours (an orphaned gate after 30 minutes) and writes back each workspace's `memory.high` and, with no grant, its idle CPU limit; `devbox-volume-gc.*` removes workspace volumes with no container, `devbox-database-gc.*` removes per-run databases, `devbox-rescue-gc.*` evicts least-recently-used workspaces when the disk is nearly full, `devbox-vhost-gc.*` removes idle broker vhosts, `devbox-broker-check.*` proves the broker makes a dead-lettered quorum queue, restarts a dead `rabbit_fifo_dlx_sup`, and restarts the broker when that is not enough |
| `lib/devbox-lib.sh` | BOTH | `DEVBOX_PROTOCOL_VERSION`, `devbox_slug` and the lane slugs of `devbox_lane_slugs`, `devbox_pg_ident`, `devbox_machine_id`, `devbox_lib_fingerprint`, `devbox_handshake_verdict`, `devbox_version_match_text`, `pool_held`, `pool_may_grant`, the argument guards `require_safe_name`, `require_env_name`, `is_uint`, `require_uint`, `require_safe_token`, `require_gate_max_seconds`, `require_machine_id`, `require_lanes`, `require_run_id` and their one exit `devbox_guard_exit`, the cgroup lookup `container_cgroup_file` and `container_cgroup_dir` that the pool and the runner share, the meta readers `grant_meta`, `grant_max_seconds` and `grant_go_epoch` and the stuck cap `devbox_grant_cap` that reconcile and the pool's status share, `devbox_sync_finish_script`, the probe line's `devbox_probe_line` and `devbox_probe_parse`, `devbox_health_fields`, the one reading of the watchdog's health line that the probe line and the status reply share, the status reply's `devbox_status_line` and `devbox_status_parse`, and the drain's `devbox_drain_reason_ok`, `devbox_drain_read` and `devbox_drain_text`, which the pool, the runner and `infra/deploy` share |
| `tests/` | laptop | `run-tests.sh` and its cases; `--shard <i>/<n>` runs every n-th file from the i-th, for CI |
| `tools/export-client.sh` | laptop | write the client distribution (`launchwrighthq/devbox-client`) into a directory, with `client/ci/gate.yml` moved to `.github/workflows/gate.yml` and its major filled in, and check that its `lib/devbox-lib.sh` equals this checkout's |
| `.claude/` | laptop | Claude Code rules, the memory index, the release and deploy skills, and the agent-harness install: its engine in `.claude/agent-harness/`, the `lw-*` skills, the rules in `.claude/rules/lw/` and the hooks. `tools/export-client.sh` does not copy it into the client distribution |
| `.agents/` | laptop | the agent-harness config, `harness.toml`, and the devbox manifest `devbox/harness.toml` with the two git hooks in `devbox/githooks/`: the conventional-commit subject check and shellcheck of the staged shell files |

The workspace manifest is READ where `devbox-image-check` and `render.sh` run, which for a
deployment is the laptop. `deploy.sh` runs `render.sh` here and ships the one rendered
Dockerfile to the host over stdin, so no fragment file crosses. `devbox-image-check` reads
`base.probe` and one `<name>.probe` per feature, then asks the host for one `docker run --rm`
per probe, which is why its first argument is an ssh destination.

`server/install.sh` deploys the PROBES to `/usr/local/lib/devbox/workspace` and copies
`devbox-image-check` into `/usr/local/bin`, so that program also runs on the host. It deploys
no fragment, because a host does not build the image. It needs to know how to prove what was
built.

Every client and server executable sits at depth 2 from the repository root. They all resolve
the library with the same snippet, which uses `readlink -f`. The client is reached through a
symlink from `node_modules/.bin`, `.venv/bin` or `~/.local/bin`, and
`dirname "${BASH_SOURCE[0]}"` alone resolves to the symlink's directory, where no `lib/`
exists. `deploy.sh` sits at the root and sources no library, and it resolves its own payloads
with that same `readlink -f`, because a `deploy.sh` reached through a symlink must still find
the checkout that holds `server/workspace/`.
`infra/deploy` sits at depth 2 too, sources `client/libexec/devbox-config` to read
`.env.production` with the parser the client reads `.devbox.env` with, and resolves the
checkout with the same `readlink -f`. `infra/ci-ssh`, `infra/github-secrets.sh` and
`infra/devbox-env` do the same, and all four read the deployment directory through
`infra/read.sh`. `infra/template/deploy` never runs from this checkout: `init` copies it into a
deployment directory, where it runs the `infra/deploy` of the devbox it fetched.

`devbox-ssh-install` is the only file of the client that writes `~/.ssh/config`, and it writes
it only when a developer asks for it by name. That file is global, mutable, shared with
every other tool and hard to reverse safely, so nothing else in the client may write it. A
client does not need it: it reaches a host as `devbox-gate` with the gate password, through
`devbox-transport`, and `devbox doctor` prints no Host block.

## The docker feature runs under Sysbox

A workspace's own `dockerd` runs under `sysbox-runc`, never with the host's docker socket and
never with `--privileged`. The socket gives every workspace root on the host, and
`--privileged` gives it every host device, so the design rejects both.
`docs/workspace-image.md` section 9 holds the decision and its security boundary.
Four rules keep it whole:

- `devbox-runner` passes `--runtime=sysbox-runc` only when `/etc/devbox/config` names `docker` in
  `DEVBOX_FEATURES`, and `server/install.sh` installs `sysbox-ce` on exactly those hosts. A flag
  on a host without the package makes every `docker run` on it fail.
- The inner data root is the volume `ws-<slug>-docker`. `gc`, `gc-volumes` and `gc-rescue`
  remove it with `ws-<slug>-home`. A new collector that removes one removes both.
- The `dockerd` argv in `server/workspace/features/docker.Dockerfile` and the furniture line in
  `reconcile_orphans` are one string written twice. `tests/test-reconcile.sh` reads it out of the
  fragment, so a change to one fails until the other follows.
- `docker` is the only fragment with an `ENTRYPOINT`. It execs the base's `CMD`, so the base's
  `bash` stays PID 1.

## The gate account

A client never logs in as root and never sends a command string. It sends one verb and its
words to `devbox-gate@<host>`. `server/bin/devbox-gate` accepts the verb from a fixed list,
checks every word with the guards in `lib/devbox-lib.sh`, and runs
`sudo -n /usr/local/libexec/devbox/gate-root <verb> <words>`. `gate-root` runs as root and
checks every word again. A new remote action is a new verb in BOTH programs, with a test in
`tests/test-gate-dispatch.sh`. `infra/deploy`, `deploy.sh`, `devbox server install` and
`devbox-image-check` are operator paths and still log in as root with the operator's key.

## Claude Code

`CLAUDE.md` imports this file. `.claude/rules/` adds Claude Code habits and points back here for
every project rule. `.claude/memory/memory.md` is the memory index, and it ships with no row.
`.claude/skills/` holds the release and deploy procedures, and the `lw-*` skills of agent-harness
hold the land, branch, work-status and spec procedures. All of it is published
with the rest of this repository. A fact about one operator's hosts, accounts or projects
belongs in that operator's deployment directory, never in `.claude/`.

## lib/devbox-lib.sh is the compatibility surface

`install.sh` deploys the same file to `/usr/local/lib/devbox/devbox-lib.sh` on the host.
Client and server compute the workspace slug with that code, and they must, because the slug
is a one-way hash of a laptop path that the host cannot derive.

A rule that BOTH halves apply is written here once, and the version handshake is the case that
proves why. `devbox-verify`, `devbox-gc` and `devbox-doctor` each carried their own parse of
what `devbox-runner version` answers. Protocol 2 gave that answer a second field, and gc's
copy was never updated, so it matched a correct `<integer> <sha256>` against `*[!0-9]*` and
read it as "the server did not report a protocol version". Every gc run against a server this
repository installs exited 5 with a wrong diagnosis, on the one client command that destroys a
container, a volume and a Postgres role. `devbox_handshake_verdict` is that comparison now,
and all three clients call it.

**A change that makes the two halves disagree bumps `DEVBOX_PROTOCOL_VERSION`, and the
release major with it.** That is an output of `lib/devbox-lib.sh` the other half computes or
reads (the slug, the Postgres name, a line format), a verb's words or answer, or a removed
verb. A comment, a new function or a new verb keeps the protocol, and the release is a minor
or a patch. The handshake refuses only another protocol, so a client and a host of one major
work together whatever their minor and patch. `tests/test-devbox-lib.sh` pins the slug and the
Postgres name for the current protocol, and `tests/test-version-agreement.sh` holds the major
equal to the protocol. The recorded consequence of a slug change without a bump is two
checkouts landing on one Postgres role while their container names stay distinct.

`DEVBOX_PROTOCOL_VERSION` is not the release version. That is `VERSION` at the repository
root.

## Definition of done

Both of these, copied as they stand and run from the repository root, on every change:

```
bash tests/run-tests.sh
shellcheck -x client/bin/* client/libexec/* server/bin/* server/libexec/* server/install.sh lib/*.sh tests/*.sh deploy.sh server/workspace/render.sh client/share/ledger/devbox-ledger client/share/steps/devbox-steps tools/export-client.sh infra/deploy infra/bootstrap.sh infra/read.sh infra/ci-ssh infra/github-secrets.sh infra/devbox-env infra/template/deploy .agents/devbox/githooks/* .claude/hooks/*.sh
```

Green tests, and a shellcheck that prints nothing and exits 0. `-x` is required, because the
library is sourced through a resolved path that shellcheck cannot follow on its own. The
globs ARE the file list: an executable added tomorrow is checked the day it lands, rather
than the day somebody remembers to name it here. `bash tests/run-tests.sh` rather than
`tests/run-tests.sh`, so the gate does not rest on that one file's execute bit.

`deploy.sh` and `server/workspace/render.sh` are named one at a time, because neither sits
under a glob above. One change added both, and this command kept the older list, so for that
change the documented gate checked neither file. An executable outside those globs needs its
own name here on the day it lands. `tools/export-client.sh` is named.
`client/share/ledger/devbox-ledger` is named, because the rest of that directory is
JavaScript and Python, which shellcheck cannot read. `client/share/steps/devbox-steps` is
named, because no glob reaches `client/share/`. No glob covers `infra/`, because `infra/README.md` and most of `infra/template/` are not
shell, so each shell file there is named: `infra/deploy`, `infra/bootstrap.sh`,
`infra/read.sh`, `infra/ci-ssh`, `infra/github-secrets.sh`, `infra/devbox-env` and
`infra/template/deploy`. One helper script once landed outside every glob, and the command
never named it, so no gate checked it until a release compared this list with the files that
exist. `tests/test-workflows.sh` fails when a shell file under `infra/` is missing from this
command, and when `.github/workflows/verify.yml` runs a command other than this one.

A warning that is a genuine false positive gets a `# shellcheck disable=SCxxxx` on the line
above it, naming that one code, with a comment saying why the tool is wrong there. Never a
file-level blanket disable, and never a change of behaviour made only to quiet the tool.
Either one turns the gate into decoration, which is the same silent green this repository
keeps finding in its own history.

## Secrets never travel in an argv

A value that is secret goes through stdin, a file, or `--env-file`. It never becomes an
argument, on either machine.

`ps aux` is readable by any user on the host, so an argument is a public string for as long as
the process runs. `devbox-runner` pipes SQL with a quoted password into `psql` on stdin for
that reason. `install.sh` writes the new password to a file on the host and has the remote
shell read it back from disk, so no argv on either side ever carries it.
`infra/deploy` sends the gate password to `chpasswd` and the alert URL to a file on the stdin
of a remote command whose text is a constant, and it never prints either one.

## Two hazards to read before you add code

**A command built as a string for a remote shell.** The pgpassword rotation comments in
`install.sh` (search for `DEVBOX_ROTATE_PG_PASSWORD`) record what went wrong: the outer quotes
were single, so a `$(cat ...)` was expanded by the REMOTE shell while it built the argv for
`docker exec`, which put the password in that argv. A quoted heredoc
piped to stdin has no nested quoting to get wrong. Read those comments before you add any
`ssh host '...'` that carries a value. A client call to a deployed host never takes that shape:
it is a gate verb (see "The gate account").

**A Postgres identifier.** Postgres folds unquoted identifiers to lowercase and truncates
silently at 63 bytes. `devbox_pg_ident` keeps the LAST seven characters of a slug, because
that is the only part telling two worktrees apart.

## Comments record incidents

Every comment in this repository states a measured failure: a load average far above the core count, thousands
of silently skipped tests, a password in an argv, two checkouts colliding on one Postgres role.
They are evidence, not decoration. Do not delete one to tidy up, and do not shorten one into a
description of what the line does.

When you change code under a comment, keep the comment's evidence and update only what the
code changed. When you add a non-obvious decision, write a comment in the same voice: state
the failure it prevents.

<!-- lw-harness:start -->
## Harness rules and skills

`ah install` writes this block from the harness manifests. Do not edit it by hand.
Claude Code loads the rule files by itself. Codex does not load `.claude/rules/` and does not expand
`@` imports, so read each rule below that covers the files you change before you change them.

| Rule | Covers | File |
|---|---|---|
| Anti-slop: Simplified Technical English, banned words and patterns, no em dashes | every file | `.claude/rules/lw/anti-slop.md` |
| Git workflow: worktrees, landing, no stash | every file | `.claude/rules/lw/git-workflow.md` |
| Secrets: never read a credential file | every file | `.claude/rules/lw/secrets.md` |
| Spec format and rendering | `docs/specs/**`, `docs/superpowers/plans/**` | `.claude/rules/lw/spec-format.md` |
| The report at the end of a task and the levels of done | every file | `.claude/rules/lw/operator-report.md` |
| Codex: hooks, trust and the skill adapters | every file | `.claude/rules/lw/codex.md` |
| Instance-agnostic code: correct with two or more replicas | every file | `.claude/rules/lw/instance-agnostic.md` |
| Code limits: one concern per file, small functions, layer boundaries, the comment budget and error handling | every file | `.claude/rules/lw/code-limits.md` |
| Core principles: truth over optimism, verify before done, ask before an uncertain change | every file | `.claude/rules/lw/core-principles.md` |

Skills: `lw-spec-write`, `lw-spec-audit`, `lw-spec-reconcile`, `lw-goal-spec`, `lw-work-status`, `lw-branch-audit`, `lw-land`, `lw-env`, `lw-deploy-status`, `lw-spec-mockup`, `deploy`, `release`. Claude Code runs one as `/<name>`, Codex as `$<name>`.
A skill reads project facts from `.agents/harness.toml` and free-text notes from `.claude/adapters/<skill name without lw->/`.

<!-- lw-harness:end -->
