#!/bin/bash
# Write the client distribution, published as launchwrighthq/devbox-client, into
# a directory.
#
# usage: tools/export-client.sh <target-dir>
#
# This checkout is the one source. Every exported file is copied from its place
# here, and the two distribution manifests are generated from the root ones, so
# the version and the metadata have one home. A distribution edited by hand is a
# second copy of the client, and two copies that drift are the failure the
# version handshake exists to catch: two checkouts on one Postgres role while
# their container names stay distinct.
#
# Exit: 0 written, 1 a check failed, 2 a usage error or a refused tree (no
# server/workspace/release.image, one that is not the three words the
# workspace-image workflow prints, or one whose image key the release files no
# longer give).
set -euo pipefail

ROOT="$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")"

# The client tests that exercise only client/, lib/ and the RunPod runtime, and
# pass with no other server file present. Every other test reads server/,
# deploy.sh or the full manual, and fails in the distribution for that reason
# alone. test-verify-forward-env.sh is the one that looks like a client test and
# is not: it reads server/bin/devbox-runner. test-services.sh and
# test-steps-trace.sh are two more: the first reads the minio feature and the
# second strace in the base image, both under server/workspace/.
TESTS=(
  test-cancel.sh
  test-ci-matrix.sh
  test-cli-dispatch.sh
  test-devbox-compare.sh
  test-devbox-config.sh
  test-devbox-env.sh
  test-devbox-gc.sh
  test-devbox-lib.sh
  test-devbox-run.sh
  test-devbox-status.sh
  test-devbox-status-rentals.sh
  test-devbox-status-local.sh
  test-doctor.sh
  test-gate-transport.sh
  test-git-common-exclude.sh
  test-handshake-fingerprint.sh
  test-hetzner.sh
  test-late-binding.sh
  test-ledger-resume.sh
  test-ledger-tools.sh
  test-lfs-pointers.sh
  test-local-setup.sh
  test-map.sh
  test-no-scheduled-run.sh
  test-plan-carry.sh
  test-probe-record.sh
  test-probe.sh
  test-protocol-handshake.sh
  test-queue-fallback.sh
  test-record.sh
  test-rent.sh
  test-result-json.sh
  test-resume-owed.sh
  test-runpod-postgres.sh
  test-runpod-runtime.sh
  test-runpod.sh
  test-select.sh
  test-setup-inputs.sh
  test-steps-cgroup.sh
  test-steps-file.sh
  test-steps-runner.sh
  test-strict-mode.sh
  test-sync.sh
  test-target-select.sh
  test-trace-vitest.sh
  test-verify-cancel.sh
  test-verify-learn.sh
  test-verify-safe-name.sh
  test-verify-steps.sh
  test-version-agreement.sh
)

# What npm ships. Named file by file under server/ so that a server program
# added to this checkout later never reaches the client package by accident.
NPM_FILES='["client/", "server/bin/devbox-runpod-runtime", "server/bin/devbox-vm-runtime", "server/bin/devbox-rented-idle", "lib/devbox-lib.sh", "VERSION", "DEVBOX_COMMIT", "release.image", "README.md", "LICENSE"]'
# What the sdist ships. The wheel's force-include maps client, server and lib
# as they stand, and the exported server/ holds the two rented runtimes and their
# shared idle clock alone: the client ships each to the host it rents.
SDIST_INCLUDE='include = ["client", "server", "lib", "tests", "packaging", "VERSION", "DEVBOX_COMMIT", "release.image", "README.md", "LICENSE"]'

die() { echo "export-client: $*" >&2; exit 1; }

[ "$#" -eq 1 ] || { echo "usage: tools/export-client.sh <target-dir>" >&2; exit 2; }
target="$1"

# A non-empty target is refused. A file left there by an earlier export, such
# as a test this list no longer names, would be published with the new tree.
if [ -e "$target" ] && [ -n "$(ls -A "$target" 2>/dev/null)" ]; then
  echo "export-client: $target is not empty; remove it or name a new directory" >&2
  exit 2
fi
command -v jq >/dev/null 2>&1 || die "jq is required to generate package.json"

# ── the release image ────────────────────────────────────────────────────────
#
# A rental pulls the digest that release.image names, and the line carries the
# key of the fragments and pins that image was built from. A fragment, the
# feature list or a pin changed after the build would otherwise ship beside a
# digest built from the old ones, and every rental would run an image that
# differs from the manifest this release documents. The third word is the
# image's size on disk in whole GB. A client without it checks a VM type's disk
# against the 40 GB margin alone and asks RunPod for the flavor's whole
# container disk, so a type too small for the unpacked image fails its pull
# after the boot is billed. The client reads at most four digits there, and a
# longer count would make every rental of this release refuse its own tree.
# Every refusal comes before the first byte is written.
read -r release <"$ROOT/VERSION" || true
[ -n "$release" ] || die "no release version in $ROOT/VERSION"
IMAGE_FILE="$ROOT/server/workspace/release.image"
repair="run the workspace-image workflow for $release (gh workflow run workspace-image.yml -f version=$release), then commit the line it prints as server/workspace/release.image"
image_line=""
image_ref=""; image_key=""; image_gb=""; image_rest=""
image_line_ok() {
  [ "$(grep -c '' "$IMAGE_FILE")" -eq 1 ] || return 1
  read -r image_ref image_key image_gb image_rest <"$IMAGE_FILE" || return 1
  [[ "$image_ref" =~ ^ghcr\.io/launchwrighthq/devbox-workspace@sha256:[0-9a-f]{64}$ ]] \
    && [[ "$image_key" =~ ^[0-9a-f]{64}$ ]] && [[ "$image_gb" =~ ^[1-9][0-9]{0,3}$ ]] \
    && [ -z "$image_rest" ]
}
if [ -e "$IMAGE_FILE" ]; then
  image_line_ok || {
    echo "export-client: server/workspace/release.image is not one line '<ghcr.io/launchwrighthq/devbox-workspace@sha256:<64 hex>> <image key> <size on disk in GB, a positive integer>'" >&2
    echo "export-client: $repair" >&2
    exit 2
  }
  work="$(mktemp -d)" || die "mktemp -d failed"
  trap 'rm -rf "$work"' EXIT
  key_now="$(bash "$ROOT/server/workspace/image-key.sh" release "$work")" || {
    echo "export-client: server/workspace/image-key.sh cannot compute the release image key (its message is above)" >&2
    exit 2
  }
  if [ "$key_now" != "$image_key" ]; then
    echo "export-client: server/workspace/release.image was built with the image key ${image_key:0:12}, and release.features and release.args give ${key_now:0:12} now: a fragment, the feature list or a pin changed after the build" >&2
    echo "export-client: $repair" >&2
    exit 2
  fi
  image_line="$image_ref $image_key $image_gb"
elif [ "${DEVBOX_EXPORT_ALLOW_NO_IMAGE-}" = 1 ]; then
  # The escape of a checkout whose first release image is not built yet, set by
  # the export step of .github/workflows/verify.yml. A release never sets it: a
  # client tree without release.image refuses every rental.
  echo "export-client: warning: no server/workspace/release.image, and DEVBOX_EXPORT_ALLOW_NO_IMAGE=1 lets this export go on without it; a release never sets it" >&2
else
  echo "export-client: no server/workspace/release.image, so a rental of this client would have no image to pull" >&2
  echo "export-client: $repair" >&2
  exit 2
fi

# The devbox commit a rented VM clones and checks. GIT_DIR from a calling hook
# would name another repository, and its HEAD would be written here as the
# commit every rental of this release refuses to run without.
commit="$(env -u GIT_DIR -u GIT_WORK_TREE git -C "$ROOT" rev-parse HEAD)" \
  || die "git rev-parse HEAD failed in $ROOT; the export needs a devbox checkout"
[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die "git rev-parse HEAD in $ROOT printed '$commit', which is no commit sha"

mkdir -p "$target"
target="$(cd "$target" && pwd)"

# ── the payload ──────────────────────────────────────────────────────────────
mkdir -p "$target/lib" "$target/server/bin" "$target/tests" \
         "$target/packaging/python/devbox_client"
cp -R "$ROOT/client" "$target/"
cp "$ROOT/lib/devbox-lib.sh" "$target/lib/"
cp "$ROOT/server/bin/devbox-runpod-runtime" "$ROOT/server/bin/devbox-vm-runtime" \
  "$ROOT/server/bin/devbox-rented-idle" "$target/server/bin/"
cp "$ROOT/packaging/python/devbox_client/__init__.py" "$target/packaging/python/devbox_client/"
cp "$ROOT/VERSION" "$target/"
# Beside VERSION, where a client reads all three from its own tree.
printf '%s\n' "$commit" >"$target/DEVBOX_COMMIT"
[ -z "$image_line" ] || printf '%s\n' "$image_line" >"$target/release.image"
# The README pins install examples to a tag, and names the workflow branch of
# its major. @VERSION@ and @MAJOR@ are replaced from VERSION here, so the release
# version keeps one home and the examples never name a tag older than the tree
# they ship in. VERSION was read above, before the release image check.
major="${release%%.*}"
sed -e "s/@VERSION@/$release/g" -e "s/@MAJOR@/$major/g" "$ROOT/packaging/client/README.md" >"$target/README.md"
! grep -qE '@(VERSION|MAJOR)@' "$target/README.md" || die "README.md still holds @VERSION@ or @MAJOR@"
# The shared CI workflow. GitHub serves a reusable workflow only from
# .github/workflows/ of a repository, so it moves there, and client/ci/ leaves the
# client tree: a second copy with its placeholder would ship in every package.
# Its client major is written from VERSION here, so the major has one home.
mkdir -p "$target/.github/workflows"
sed "s/@MAJOR@/$major/g" "$ROOT/client/ci/gate.yml" >"$target/.github/workflows/gate.yml"
rm -r "$target/client/ci"
! grep -q '@MAJOR@' "$target/.github/workflows/gate.yml" || die "gate.yml still holds @MAJOR@"
grep -qxF "  DEVBOX_WORKFLOW_MAJOR: \"$major\"" "$target/.github/workflows/gate.yml" \
  || die "gate.yml carries no DEVBOX_WORKFLOW_MAJOR line for major $major"
cp "$ROOT/packaging/client/LICENSE" "$target/LICENSE"
cp "$ROOT/packaging/client/gitignore" "$target/.gitignore"
# The helpers the exported tests read. test-verify-learn.sh copies the step
# runner stub, and the export once left it out: 17 of that file's checks failed
# in the client tree, and passed in this repository.
cp "$ROOT/tests/lib.sh" "$ROOT/tests/gate-stub-hold.sh" "$ROOT/tests/step-runner-stub.sh" \
  "$ROOT/tests/run-tests.sh" "$target/tests/"
for t in "${TESTS[@]}"; do
  cp "$ROOT/tests/$t" "$target/tests/"
done

# ── the manifests ────────────────────────────────────────────────────────────
#
# The root manifest's "//" prose describes this checkout's layout, server/
# included, so it is replaced. Every other field, the version first, passes through.
jq --argjson files "$NPM_FILES" '
  ."//" = [
    "The version must equal VERSION; tests/test-version-agreement.sh checks it.",
    "The package name is scoped because `devbox` on npm is the Nix tool from",
    "Jetify; the installed command is still `devbox`. No install hook: the",
    "package writes nothing outside its own directory."
  ]
  | .files = $files
' "$ROOT/package.json" >"$target/package.json"

# The leading comment block of the root pyproject.toml describes this
# checkout, so it is replaced, and the sdist include gains LICENSE. Each edit
# must land exactly once: a pattern that stopped matching would publish the
# root text unchanged.
# The awk variable is sdist_include, never include. gawk, the awk of a GitHub
# runner, refuses that name as a gawk builtin, while mawk accepts it, so the
# export passed on a laptop with mawk and failed in CI.
# The wheel maps DEVBOX_COMMIT and release.image beside VERSION, where the
# installed client reads them. A force-include of a file that does not exist
# fails the wheel build, so release.image is mapped only when this export wrote
# it.
awk -v sdist_include="$SDIST_INCLUDE" -v with_image="${image_line:+1}" '
  BEGIN { header = 1 }
  header && /^#/ { next }
  header && /^$/ { next }
  header {
    print "# The version must equal VERSION; tests/test-version-agreement.sh checks it."
    print "# The distribution carries the client half only: client/, lib/, the RunPod"
    print "# and VM runtimes under server/bin/, VERSION, DEVBOX_COMMIT and release.image."
    print ""
    header = 0
  }
  /^include = \[/ { print sdist_include; replaced++; next }
  /^"VERSION" = "devbox_client\/VERSION"$/ {
    print
    print "\"DEVBOX_COMMIT\" = \"devbox_client/DEVBOX_COMMIT\""
    if (with_image) print "\"release.image\" = \"devbox_client/release.image\""
    mapped++
    next
  }
  { print }
  END { if (replaced != 1) exit 3; if (mapped != 1) exit 4 }
' "$ROOT/pyproject.toml" >"$target/pyproject.toml" \
  || die "pyproject.toml has no single sdist include line or no single VERSION force-include line to extend"

# ── checks ───────────────────────────────────────────────────────────────────
# The distribution and a host installed from this checkout must agree on the
# handshake fingerprint, which is the sha256 of this one file.
cmp -s "$ROOT/lib/devbox-lib.sh" "$target/lib/devbox-lib.sh" \
  || die "the exported lib/devbox-lib.sh differs from $ROOT/lib/devbox-lib.sh"

echo "export-client: wrote $target ($(find "$target" -type f -not -path "$target/.git/*" | wc -l) files), lib identical, DEVBOX_COMMIT ${commit:0:12}, release.image $([ -n "$image_line" ] && echo "key ${image_key:0:12}, $image_gb GB on disk" || echo absent)"
