---
name: deploy
description: Use when the operator asks to deploy, redeploy or upgrade a devbox host, or after /release changed the library or the server half. Runs ./deploy with --dry-run in the operator's deployment directory, then --yes, then proves the host with devbox doctor from a consumer.
---

# Deploy a devbox host

A deploy overwrites the library every client handshakes against. It needs the operator's
word, or a `/release` run that includes it. `infra/README.md` is the operator guide. This skill
is the order of the steps.

## 1. Find the deployment directory

A deploy runs in a deployment directory, never in this checkout. `infra/deploy init <dir>`
creates one, and the operator keeps it, often as a private repository. Ask the operator for
its path when the task does not name it, and call it `D`.

- `D/DEVBOX_VERSION` names the devbox commit every deploy runs, as `<tag> <40-hex sha>`.
  `D/deploy` fetches that tag into `D/.devbox/`, refuses any sha but the pinned one with exit 2,
  and runs its `infra/deploy` there. An upgrade is a reviewed one-line change of
  `DEVBOX_VERSION`, tag and sha, committed in `D` before the deploy.
- `D/targets/<name>.env` is one host. `ls D/targets` lists them. The operator names the
  target, or says `--all`. Never pick one yourself.
- Never read `D/.env.production`. It holds the gate password.

`DEVBOX_SOURCE=<path>` makes `D/deploy` fetch the tag from a checkout in place of the public
repository. The sha check still applies, and `D/deploy` refuses it under `GITHUB_ACTIONS`. Use
it only on the operator's word, and say so in the report.

## 2. The dry run

```bash
cd D && ./deploy <target> --dry-run
```

It changes nothing. Read three things in its output:

- **The image line.** `already set in /etc/devbox/config` is the normal case.
  `fresh host, nothing to adopt` on a host that ran devbox before means the target file
  points at the wrong machine: stop.
- **The workspaces the build replaces.** Each one keeps the old image until it is recreated.
- **Every step it lists.** A step you did not expect is a question for the operator.

Then read the pool over the operator's root ssh, the `DEVBOX_DEPLOY_HOST` of the target file,
so you do not rebuild under a running gate:

```bash
ssh -o BatchMode=yes <DEVBOX_DEPLOY_HOST> devbox-pool status
```

A held grant is a gate in progress. Wait for it, or ask the operator.

## 3. The deploy

```bash
cd D && ./deploy <target> --yes
```

It builds the image on the host, so it can run for many minutes. Run it in the background, or
give the Bash call its 30-minute timeout. Exit codes: 0 done, 1 a step failed on the host, 2 a
refusal, 3 the host did not answer, 4 `deploy.sh` needs `--yes`. With several targets it names
each failed one at the end. On exit 0 the image check has passed, and the last lines print
the two `.devbox.env` lines of the target.

## 4. Prove the host

The host must answer with the library of the tag that `D/DEVBOX_VERSION` names:

```bash
ssh -o BatchMode=yes <DEVBOX_DEPLOY_HOST> devbox-runner version
sed -n 's/^DEVBOX_PROTOCOL_VERSION=//p' D/.devbox/lib/devbox-lib.sh
sha256sum D/.devbox/lib/devbox-lib.sh
```

The host prints `<protocol> <sha256>`. Both fields must equal the local ones.

Then run `devbox doctor` from a consumer checkout whose client pin matches the deployed
library. Ask the operator which consumer, and call its checkout `P`:

```bash
cd P && <P's vendored client>/client/bin/devbox doctor
```

`devbox doctor` finds its project from the working directory, so the `cd` is required. Read
every line. Every check must be `ok`.

A handshake FAIL from a consumer pinned to an older major is expected after a major release.
That consumer needs a pin bump. It is not a failed deploy. A consumer of the same major
passes, whatever its minor and patch.

## 5. Report

`deployed` when step 3 exited 0 and the host's version matches. `proven` when doctor passed,
naming the consumer it ran from. Name every consumer the operator listed that is still pinned
to a tag the host now refuses.
