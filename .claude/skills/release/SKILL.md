---
name: release
description: Use when the operator asks to release devbox, cut a new devbox-client version, publish the client, or tag a release. Bumps the version, runs the gate, tags, exports the client tree, runs the global publish-audit skill on it, pushes one client commit, one tag and the v<major> branch to launchwrighthq/devbox-client when the audit passes, then pushes main and the tag to origin.
---

# Release devbox and its client

Read `.claude/rules/publishing.md` first. The `/release` request is the operator's approval
for every step below, the redeploy included. It does not approve a commit or a push in a
consumer repository.

`X.Y.Z` is the new version. `S` is a new, empty folder in the session scratchpad. `<main>` is
the main checkout, the first `worktree` line of `git worktree list --porcelain`. Open the turn
with one line naming the version, whether the protocol moves, and the steps you will run.

## 1. Preconditions

```bash
CLIENT_URL="$(git -C <main> remote get-url origin | sed 's/devbox\.git$/devbox-client.git/')"
git ls-remote --tags "$CLIENT_URL" 'v*'
git ls-remote --heads "$CLIENT_URL" 'v*'
git -C <main> ls-remote --tags origin 'v*'
git -C <main> describe --tags --abbrev=0 main
git -C <main> symbolic-ref --short HEAD
```

- `vX.Y.Z` must exist on neither remote. A tag ruleset makes a pushed tag permanent, so a
  version once pushed is spent.
- The `describe` line is the last release tag, `vL`.
- The `--heads` line names the client branches that projects call the shared workflow at, one
  per major: `refs/heads/v4` serves `gate.yml@v4`. `vX` exists for a minor or patch of `X`,
  and does not yet for the first release of major `X`. Step 9 moves it or creates it. A
  missing `vX` on a minor or patch means a release was pushed without it: say so, and step 9
  creates it at this release.
- The shared checkout is on `main`. Work in a worktree, and call its absolute path `W`:
  `git -C <main> worktree add <main>/.claude/worktrees/release-X.Y.Z -b release/X.Y.Z main`.
- Pick `X.Y.Z` by what changed since `vL`: major when the protocol moves, minor for a new
  feature, patch for a fix. A change that makes a consumer change its config moves the
  protocol too, so a client of the older major is refused with the repair named. A minor or
  patch release needs no consumer to move its pin. Ask when unsure.

## 2. Bump

1. **The release version, in three files**: `VERSION`, `"version"` in `package.json`, and
   `version =` in `pyproject.toml`. `tests/test-version-agreement.sh` fails when they differ.
2. **The protocol.** Run `git -C W diff --quiet vL -- lib/devbox-lib.sh`, and
   `git -C W diff --stat vL -- server/bin/devbox-runner server/bin/devbox-pool`.
   - Read each change. Does it make the two halves disagree, by the rule in `AGENTS.md`: an
     output the other half computes or reads, a verb's words or answer, a removed verb? Then
     `DEVBOX_PROTOCOL_VERSION` must differ from the value in `git -C W show vL:lib/devbox-lib.sh`,
     and `X` is the next major. If the change came without its bump, bump it now, with the
     pinned values in `tests/test-devbox-lib.sh`.
   - A protocol bump also moves the `docs/reference.md` sentence "It is `N` today" in "The version
     handshake", and adds one clause saying what made it `N`.
   - A comment, a new function or a new verb keeps the protocol, and the release is a minor
     or a patch. A new verb reaches a client only after its hosts are deployed, because an
     older host of the same major refuses an unknown verb.

## 3. Release image

Every rental pulls the workspace image by the digest in `server/workspace/release.image`.
`tools/export-client.sh` refuses (exit 2) a tree with no such file, a line that is not the
three words below, or one whose image key differs from the key of `release.features` and
`release.args` now.

1. The workflow builds a ref that exists on `origin`. Push the release branch by name:
   `git -C W push origin release/X.Y.Z`.
2. Run the workflow on that branch, and watch it to its end. A cold build takes about 30 min.

   ```bash
   gh workflow run workspace-image.yml --repo launchwrighthq/devbox --ref release/X.Y.Z -f version=X.Y.Z
   gh run list --repo launchwrighthq/devbox --workflow workspace-image.yml --branch release/X.Y.Z --limit 1
   gh run watch <run id> --repo launchwrighthq/devbox --exit-status
   gh run view <run id> --repo launchwrighthq/devbox --log | grep 'release.image: '
   ```

3. Write the three words after `release.image: ` as the one line of
   `W/server/workspace/release.image`:
   `ghcr.io/launchwrighthq/devbox-workspace@sha256:<64 hex> <image key> <GB>`. The third
   word is the image's size on disk in whole GB, rounded up. Never type it by hand: a
   client sizes every rented disk from it.
4. Check it: `bash W/tools/export-client.sh "$(mktemp -d)"` must exit 0 with no
   `DEVBOX_EXPORT_ALLOW_NO_IMAGE` set.
5. Commit it by name, `server/workspace/release.image` alone, as
   `chore(release): workspace image X.Y.Z`.

**The first release after the image workflow exists** needs two more actions:
- Remove the `env:` block with `DEVBOX_EXPORT_ALLOW_NO_IMAGE: "1"` from the "Export check"
  step of `.github/workflows/verify.yml`, in the same commit. `tests/test-workflows.sh` fails
  while both exist.
- The operator makes the package `devbox-workspace` public once, by hand, in the package
  settings of the `launchwrighthq` organization on GitHub. A rental pulls with no login, so a
  private package refuses every rental. GitHub cannot make a public package private again.
  Ask the operator, and put it in `Needs you` until it is done.

## 4. Gate and land

1. Both commands under "Definition of done" in `AGENTS.md`, as they stand, from the root of `W`.
2. Commit the bump by name as `chore(release): devbox X.Y.Z`.
3. `/lw-land` it onto local `main`. Do not push yet.

## 5. Export

1. Nothing untracked or ignored may sit in an exported path, because the script copies
   `client/` whole:
   `git -C W status --porcelain --ignored -- client lib server/bin/devbox-runpod-runtime server/bin/devbox-vm-runtime server/bin/devbox-rented-idle server/workspace packaging tests VERSION README.md`
   must print nothing.
2. `W/tools/export-client.sh S/tree`. Any failure is fixed in the source, never in `S/tree`.
3. `bash S/tree/tests/run-tests.sh`. The client tree must pass its own tests with no other
   file present.

## 6. Build the client commit

Clone the published client and replace its whole tree with the export. One new commit on top
of the published `main`, so the push is a fast-forward and nothing is forced.

```bash
git clone -q "$CLIENT_URL" S/repo
git -C S/repo rm -rq .
cp -a S/tree/. S/repo/
git -C S/repo add -A
AUTHOR_NAME="$(git -C W config user.name)"
AUTHOR_EMAIL="$(git -C W config user.email)"
TZ=UTC git -C S/repo -c user.name="$AUTHOR_NAME" -c user.email="$AUTHOR_EMAIL" \
  commit -q -m "feat: devbox-client X.Y.Z"
TZ=UTC git -C S/repo -c user.name="$AUTHOR_NAME" -c user.email="$AUTHOR_EMAIL" \
  tag -a vX.Y.Z -m "devbox-client X.Y.Z"
git -C S/repo branch -f vX HEAD
```

The author is the publisher's, which the checkout's git config holds. A personal account
never authors a public commit. `git add -A` is safe here alone: `S/repo` holds nothing but
the export. `TZ=UTC` keeps the local time zone out of the dates. A parentless commit would
need a force push of `main`, and that takes the operator's explicit word.

`vX` is a branch, never a tag. A project calls `gate.yml@vX`, and a release tag can never
move, so a tag would serve the first `X.0.0` workflow for the life of the major. Every
release commit of `X` sits on the published `main` after the one `vX` holds, so moving `vX`
is a fast-forward too.

## 7. Publish audit

Run the global `publish-audit` skill on the exported tree (`S/tree`) and the client repository
(`S/repo`) before the push. The laptop's global pre-push gate refuses a push to a public
repository that fails the audit.

## 8. On a failed audit

Push no tag and no `main`. Delete `S`, which only this session wrote.

1. Fix each finding in `W`, and commit it.
2. A finding in a comment of `lib/devbox-lib.sh` keeps the protocol.
3. Start again at step 4, which now gates and lands the fix, with a new `S`. A fix under
   `server/workspace/` changes the image key, so step 3 runs again first. The version stays
   `X.Y.Z`, because no tag was pushed.

## 9. Push

```bash
git -C S/repo push --atomic origin main refs/tags/vX.Y.Z refs/heads/vX:refs/heads/vX
git ls-remote "$CLIENT_URL" main refs/tags/vX.Y.Z refs/heads/vX
TZ=UTC git -C <main> tag -a vX.Y.Z -m "devbox X.Y.Z" "$(git -C W rev-parse HEAD)"
git -C <main> push --atomic origin main refs/tags/vX.Y.Z
git -C <main> ls-remote origin main refs/tags/vX.Y.Z
git -C <main> push origin --delete release/X.Y.Z
```

Each push names its refs and is atomic, so a half-published repository cannot happen: the
client `main`, the tag and `vX` move together, or none moves. In the client answer,
`refs/heads/vX` names the commit of `main`. The devbox tag marks the commit the export came
from. After `/lw-land`, that commit is also local `main`. The last line deletes the release
branch step 3 pushed for the image build, which this session created and `main` now holds.

## 10. Redeploy and consumers

Run `/deploy` for each host the operator names, after the deployment directory's
`DEVBOX_VERSION` moves to `vX.Y.Z <sha>`, the commit sha that `git rev-parse 'vX.Y.Z^{commit}'`
prints.

A minor or patch release needs no consumer bump: every client of major `X` keeps running on
the redeployed hosts. A major release makes every client of an older major exit 5 against a
redeployed host, so every consumer needs a pin bump to `vX.Y.Z` before or with the deploy.
This repository names no consumer. The operator's deployment repository lists them, with each
one's pin and refresh command. Bump each only on the operator's word, by that repository's
own rules.

## 11. Report

Name each rung: `released` (both tags exist, and the client `vX` names the release commit),
`deployed`, and `proven` (the `/deploy` doctor). List the consumers still pinned to an older tag.
