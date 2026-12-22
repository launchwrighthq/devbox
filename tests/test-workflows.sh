#!/bin/bash
# The GitHub workflows, read as text: this repository's verify workflow, the
# deploy workflow that infra/deploy init copies into a deployment directory, and
# the shared gate workflow that tools/export-client.sh writes into the client.
#
# No runner is here, so this checks the shape that keeps a workflow safe and in
# step with the repository: every action pinned to a commit, read-only
# permissions, no expression and no secret in the text of a run line, the deploy
# job's guard to main, its production environment, the deploy workflow's inputs
# and triggers and its VPN condition, every secret it reads being a key of
# the template's .env.example, which ./deploy secrets pushes, its env-file step
# run with a filled, an empty and an absent alert URL and an empty gate
# password, the shellcheck line of verify being the AGENTS.md command word
# for word, and the workspace image workflow's one write grant, its one secret
# and its two steps run against a fake docker. Parsed with grep and awk, so the
# suite needs no YAML reader.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
W="$REPO/.github/workflows"
DEPLOY="$REPO/infra/template/.github/workflows/deploy.yml"
VERIFY="$W/verify.yml"
GATE="$REPO/client/ci/gate.yml"

contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
has_line() { grep -qxF -- "$1" <<<"$2"; }
# 0 when the file $1 holds the lines $2... one after another, exactly. A `*`
# matches any one line. grep cannot do this: it reads a newline in its pattern
# as the start of a second pattern, and an empty one matches every file.
has_lines() {
  local file="$1" i j n
  local -a want=("${@:2}") got=()
  mapfile -t got <"$file"
  n="${#want[@]}"
  for ((i = 0; i + n <= ${#got[@]}; i++)); do
    for ((j = 0; j < n; j++)); do
      [ "${want[$j]}" = "*" ] || [ "${got[$((i + j))]}" = "${want[$j]}" ] || continue 2
    done
    return 0
  done
  return 1
}

# The text of every run step of a workflow, one line each. A `run: |` block is
# every following line indented deeper than the run key, and blank lines in it.
run_text() {
  awk '
    function indent(s) { match(s, /^ */); return RLENGTH }
    inblock {
      if ($0 ~ /^ *$/ || indent($0) > key) { print; next }
      inblock = 0
    }
    /^ *(- )?run: */ {
      key = indent($0); if ($0 ~ /^ *- /) key += 2
      rest = $0; sub(/^ *(- )?run: */, "", rest)
      if (rest ~ /^[|>][-+]?$/) { inblock = 1 } else { print rest }
    }
  ' "$1"
}

assert_ok "the three workflows exist" test -f "$DEPLOY" -a -f "$VERIFY" -a -f "$GATE"
# devbox deploys nothing from its own repository: the deploy workflow lives in the
# template, and runs in an operator's deployment directory.
assert_fail "this repository holds no deploy workflow of its own" test -e "$W/deploy.yml"
for wf in "$W"/*.yml "$DEPLOY" "$GATE"; do
  n="${wf#"$REPO"/}"
  uses="$(grep -E '^[[:space:]]*(- )?uses:' "$wf" | grep -v 'uses: \./' || true)"
  assert_ok "$n uses at least one action, so the pin check below is about something" test -n "$uses"
  unpinned="$(grep -vE 'uses: [A-Za-z0-9_.-]+/[A-Za-z0-9_./-]+@[0-9a-f]{40} # v[0-9]' <<<"$uses" || true)"
  assert_eq "" "$unpinned" "$n pins every action to a 40-character commit, with its tag in a comment"
  assert_ok "$n sets top-level permissions to contents: read" has_lines "$wf" "permissions:" "  contents: read" ""
  # The workspace image workflow pushes to GHCR, and its one job holds the one
  # write grant, checked with that workflow below.
  if [ "$wf" = "$W/workspace-image.yml" ]; then
    assert_eq "      packages: write" "$(grep -E '^[[:space:]]+[a-z-]+: write' "$wf")" \
      "$n grants one write permission, packages, to its job"
  else
    assert_fail "$n grants no write permission" grep -qE '^[[:space:]]+[a-z-]+: write' "$wf"
  fi
  text="$(run_text "$wf")"
  assert_ok "$n has run steps, so the checks below read something" test -n "$text"
  # An expression in a run line is pasted into the script before the shell
  # starts: a secret becomes part of the command text, and an input becomes code.
  # shellcheck disable=SC2016  # the literal text a workflow expression opens with
  assert_fail "$n puts no \${{ }} expression in the text of a run line" contains '${{' "$text"
  bad_secret="$(grep -nE 'secrets\.[A-Z_]' "$wf" | grep -vE '^[0-9]+:[[:space:]]+[A-Za-z_]+: \$\{\{ secrets\.[A-Z_]+ \}\}$' || true)"
  assert_eq "" "$bad_secret" "$n names a secret only as the whole value of an env or with key"
done

# ── the deploy workflow ──────────────────────────────────────────────────────
d="$(cat "$DEPLOY")"
text="$(run_text "$DEPLOY")"
assert_ok "deploy runs on workflow_dispatch" has_line "  workflow_dispatch:" "$d"
assert_ok "with a targets input whose default is all" \
  has_lines "$DEPLOY" "      targets:" "*" "        type: string" "        default: all"
assert_ok "and a dry_run input, a boolean whose default is true" \
  has_lines "$DEPLOY" "      dry_run:" "*" "        type: boolean" "        default: true"
assert_ok "deploy runs on a push to main that changes DEVBOX_VERSION or targets/" \
  has_lines "$DEPLOY" "  push:" "    branches: [main]" '    paths: ["DEVBOX_VERSION", "targets/**"]'
assert_fail "and on no pushed tag" grep -q 'tags:' "$DEPLOY"
assert_ok "the deploy job runs only from main, never from an unreviewed branch" \
  has_line "    if: github.ref == 'refs/heads/main'" "$d"
# The guard above lives in this file, and a branch that edits the file drops it.
# The environment's branch policies live in the repository settings, and its
# secrets reach only a job that names it.
assert_ok "the deploy job names the production environment" has_line "    environment: production" "$d"
assert_eq "1" "$(grep -c '^    environment: production$' "$DEPLOY")" "the job names one environment, once"
assert_eq "1" "$(grep -c '^  [a-z_-]*:$' <(sed -n '/^jobs:/,$p' "$DEPLOY"))" \
  "deploy.yml holds one job, so the job-level guard covers every step"
assert_ok "one concurrency group for every run" \
  has_lines "$DEPLOY" "concurrency:" "  group: deploy" "  cancel-in-progress: false"
assert_ok "the deploy job names its runner image, never ubuntu-latest" \
  has_line "    runs-on: ubuntu-26.04" "$d"
assert_ok "the deployment repository is checked out first" \
  has_line "      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1" "$d"
assert_ok "./deploy fetches devbox at DEVBOX_VERSION before ci-ssh runs" \
  has_lines "$DEPLOY" "      - name: Fetch devbox at DEVBOX_VERSION" "        run: ./deploy --help >/dev/null"
assert_ok "the VPN join is pinned to the tailscale action" \
  has_line "        uses: tailscale/github-action@780049a30b6ff5c378a9e7b389d15ece7a204888 # v4.1.3" "$d"
assert_ok "and runs only when a selected target needs the VPN" \
  has_lines "$DEPLOY" "        if: steps.ssh.outputs.vpn == 'true'" \
  "        uses: tailscale/github-action@780049a30b6ff5c378a9e7b389d15ece7a204888 # v4.1.3"
# shellcheck disable=SC2016  # the literal text of a workflow expression
assert_ok "keyed on TAILSCALE_AUTHKEY" has_line '          authkey: ${{ secrets.TAILSCALE_AUTHKEY }}' "$d"
assert_fail "and naming no control server of an operator" contains "login-server" "$d"
assert_ok "the ssh step is the one the VPN condition reads" has_line "        id: ssh" "$d"
# shellcheck disable=SC2016  # the run line's own text, which the runner's shell expands
assert_ok "ci-ssh from the fetched devbox writes the ssh files, with the key on stdin" \
  contains 'printf '"'"'%s'"'"' "$DEVBOX_DEPLOY_SSH_KEY" | DEVBOX_DEPLOY_DIR="$PWD" bash .devbox/infra/ci-ssh "$HOME/.ssh"' "$text"
assert_ok "./deploy runs with --yes" contains 'args=(--yes)' "$text"
assert_ok "and --dry-run unless a dispatch said dry_run false" contains 'args+=(--dry-run)' "$text"
# shellcheck disable=SC2016  # the run line's own text, which the runner's shell expands
assert_ok "and runs ./deploy" contains './deploy "${args[@]}" "${names[@]}"' "$text"
assert_ok ".env.production is written at umask 077" has_line "          umask 077" "$text"

# The env-file step, run as the runner runs it. Alerts are optional: only an
# empty gate password is refused, and an empty or absent alert URL writes an
# empty key, which ./deploy reads as no alerts on that host.
STEP_TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$STEP_TMP"' EXIT
write_env_step="$(run_text <(sed -n '/^      - name: Write \.env\.production$/,/^      - name: \.\/deploy$/p' "$DEPLOY"))"
assert_ok "the env-file step was found" contains "printf '# Gate" "$write_env_step"
STEP_PW='Zq8LgateTestPasswordWorkflowStep0123456789'
STEP_URL='https://alerts.invalid/devbox-workflow-step'
step_rc=0; step_out=""; step_err=""
# run_env_step DIR NAME=VALUE...: the step in DIR with only those variables set.
run_env_step() {
  local dir="$STEP_TMP/$1"; shift
  mkdir -p "$dir"
  step_rc=0
  (cd "$dir" && env -i PATH="$PATH" "$@" bash -c "$write_env_step") >"$dir.out" 2>"$dir.err" || step_rc=$?
  step_out="$(cat "$dir.out")"
  step_err="$(cat "$dir.err")"
}
env_lines() { cat "$STEP_TMP/$1/.env.production"; }
want_file() { printf '# Gate\nDEVBOX_GATE_PASSWORD=%s\n\n# Alerts\nDEVBOX_ALERT_URL=%s\n' "$STEP_PW" "$1"; }

run_env_step filled DEVBOX_GATE_PASSWORD="$STEP_PW" DEVBOX_ALERT_URL="$STEP_URL"
assert_eq "0" "$step_rc" "the step with both secrets exits 0"
assert_eq "$(want_file "$STEP_URL")" "$(env_lines filled)" "and writes both, in the blocks of .env.example"
assert_eq "600" "$(stat -c %a "$STEP_TMP/filled/.env.production")" "at mode 0600"
run_env_step empty DEVBOX_GATE_PASSWORD="$STEP_PW" DEVBOX_ALERT_URL=
assert_eq "0" "$step_rc" "an empty alert URL secret is no refusal"
assert_eq "$(want_file "")" "$(env_lines empty)" "and writes an empty DEVBOX_ALERT_URL"
assert_ok "and the log says the watchdog sends no alert" contains "watchdog sends no alert" "$step_out"
run_env_step absent DEVBOX_GATE_PASSWORD="$STEP_PW"
assert_eq "0" "$step_rc" "an absent alert URL secret is no refusal"
assert_eq "$(want_file "")" "$(env_lines absent)" "and writes an empty DEVBOX_ALERT_URL"
run_env_step nogate DEVBOX_GATE_PASSWORD= DEVBOX_ALERT_URL="$STEP_URL"
assert_eq "2" "$step_rc" "an empty gate password secret exits 2"
assert_ok "and the refusal names it" contains "secret DEVBOX_GATE_PASSWORD is empty" "$step_err"
assert_ok "and writes no file" test ! -e "$STEP_TMP/nogate/.env.production"
run_env_step nogate2 DEVBOX_ALERT_URL="$STEP_URL"
assert_eq "2" "$step_rc" "an absent gate password secret exits 2"

# A line of a run step that names a secret's variable may only hand it to a
# builtin: printf into a pipe or a file, or a test. Any other command would take
# the value as an argument, which ps shows to every account on the runner.
secret_vars="$(sed -nE 's/^[[:space:]]+([A-Za-z_]+): \$\{\{ secrets\.[A-Z_]+ \}\}$/\1/p' "$DEPLOY" | sort -u)"
assert_ok "the deploy workflow reads secrets into variables" test -n "$secret_vars"
for v in $secret_vars; do
  lines="$(grep -E "\\\$\\{?$v\\b" <<<"$text" || true)"
  bad="$(grep -vE '^[[:space:]]*(printf |\[ -n )' <<<"$lines" || true)"
  assert_eq "" "$bad" "\$$v reaches only printf or a test, never a command's argv"
done

# Every secret the workflow reads is a key of the template's .env.example, which
# init copies and ./deploy secrets pushes, and it reads the four a CI deploy needs.
read_names="$(grep -oE 'secrets\.[A-Z_]+' "$DEPLOY" | sed 's/^secrets\.//' | sort -u)"
master_keys="$(sed -nE 's/^([A-Z_][A-Z0-9_]*)=.*/\1/p' "$REPO/infra/template/.env.example" | sort -u)"
assert_ok "the template's master was read" grep -qx DEVBOX_GATE_PASSWORD <<<"$master_keys"
assert_eq "" "$(comm -23 <(printf '%s\n' "$read_names") <(printf '%s\n' "$master_keys"))" \
  "the deploy workflow reads no secret that .env.example does not name"
for k in DEVBOX_GATE_PASSWORD DEVBOX_ALERT_URL DEVBOX_DEPLOY_SSH_KEY TAILSCALE_AUTHKEY; do
  assert_ok "the deploy workflow reads $k" grep -qx "$k" <<<"$read_names"
done

# ── the verify workflow ──────────────────────────────────────────────────────
v="$(cat "$VERIFY")"
text="$(run_text "$VERIFY")"
agents_sc="$(grep -E '^shellcheck -x ' "$REPO/AGENTS.md")"
assert_eq "1" "$(grep -c . <<<"$agents_sc")" "AGENTS.md holds one shellcheck command"
assert_ok "verify runs the AGENTS.md shellcheck command word for word" has_line "$agents_sc" "$text"
# The suite runs as shards, and the matrix lists every shard from 1 to the count the run line
# names, so no shard, and no file, is left out of CI.
# shellcheck disable=SC2016  # the run line's own text, which the runner's shell expands
shard_line="$(grep -E '^bash tests/run-tests\.sh --shard "\$SHARD/[0-9]+"$' <<<"$text")"
assert_eq "1" "$(grep -c . <<<"$shard_line")" "verify runs the suite once, as shards of run-tests.sh"
# shellcheck disable=SC2016  # the run line's own text, which the runner's shell expands
shard_count="$(sed -nE 's#.*"\$SHARD/([0-9]+)"$#\1#p' <<<"$shard_line")"
matrix="$(sed -nE 's/^ +shard: \[([0-9, ]+)\]$/\1/p' "$VERIFY" | tr -d ' ')"
assert_eq "$(seq -s, 1 "${shard_count:-0}")" "$matrix" "the shard matrix lists every shard from 1 to $shard_count"
# shellcheck disable=SC2016  # the literal text of a workflow expression
assert_ok "each shard job reads its shard from the matrix" grep -qxF '          SHARD: ${{ matrix.shard }}' "$VERIFY"
# shellcheck disable=SC2016  # the run line's own text, which the runner's shell expands
assert_ok "verify runs the export check" contains 'bash tools/export-client.sh "$(mktemp -d)"' "$text"
# The escape lets the export check pass before the first release image exists.
# Once release.image is committed, a release.image that went missing must fail
# CI, so the escape goes in the same commit.
if [ -e "$REPO/server/workspace/release.image" ]; then
  assert_fail "with release.image committed, the export check sets no DEVBOX_EXPORT_ALLOW_NO_IMAGE" \
    grep -q 'DEVBOX_EXPORT_ALLOW_NO_IMAGE' "$VERIFY"
else
  assert_ok "with no release.image yet, the export check sets DEVBOX_EXPORT_ALLOW_NO_IMAGE" \
    has_lines "$VERIFY" "      - name: Export check" "        env:" '          DEVBOX_EXPORT_ALLOW_NO_IMAGE: "1"'
fi
assert_ok "verify installs the pinned shellcheck 0.9.0 release" contains "shellcheck-v0.9.0.linux.x86_64.tar.xz" "$text"
assert_ok "checked against its sha256" contains "700324c6dd0ebea0117591c6cc9d7350d9c7c5c287acbad7630fa17b1d4d9e2f" "$text"
# shellcheck disable=SC2016  # the literal text of a workflow expression
assert_fail "verify reads no secret" grep -qF '${{ secrets.' "$VERIFY"
assert_fail "and names no deployment environment" grep -qE '^[[:space:]]+environment:' "$VERIFY"

# Every shell file outside the AGENTS.md globs is named in that command. infra/
# has no glob, because template/ and README.md are not all shell, and a script
# added there once went unchecked until somebody compared the list with the files.
words=" $agents_sc "
while IFS= read -r f; do
  rel="${f#"$REPO"/}"
  if head -n 1 "$f" | grep -q '^#!' || grep -q '^# shellcheck shell=bash' "$f"; then
    assert_ok "$rel is named in the shellcheck command" contains " $rel " "$words"
  fi
done < <(find "$REPO/infra" -type f | sort)
# server/workspace/ has no glob either: its Dockerfiles and probes are not shell.
while IFS= read -r f; do
  rel="${f#"$REPO"/}"
  assert_ok "$rel is named in the shellcheck command" contains " $rel " "$words"
done < <(find "$REPO/server/workspace" -maxdepth 1 -name '*.sh' -type f | sort)

# ── the workspace image workflow ─────────────────────────────────────────────
#
# It holds the only write grant in this repository, packages: write, to push
# the release image every rental pulls. The image key it labels the image with
# is the one tools/export-client.sh compares, so the workflow computes it with
# server/workspace/image-key.sh and nothing else. Its two steps then run here
# against a fake docker, as the runner would run them.
IMAGE_WF="$W/workspace-image.yml"
assert_ok "the workspace image workflow exists" test -f "$IMAGE_WF"
iw="$(cat "$IMAGE_WF" 2>/dev/null)"
itext="$(run_text "$IMAGE_WF" 2>/dev/null)"
assert_ok "it runs on workflow_dispatch" has_line "  workflow_dispatch:" "$iw"
assert_ok "with a required string input, version" \
  has_lines "$IMAGE_WF" "      version:" "*" "        required: true" "        type: string"
assert_fail "and on no push, schedule or pull request, so only a release builds it" \
  grep -qE '^  (push|schedule|pull_request|pull_request_target|workflow_run):' "$IMAGE_WF"
assert_ok "its job has a 120-minute limit" has_line "    timeout-minutes: 120" "$iw"
assert_ok "its job reads contents and writes packages, and nothing more" \
  has_lines "$IMAGE_WF" "    permissions:" "      contents: read" "      packages: write" ""
assert_eq "GITHUB_TOKEN" "$(grep -oE 'secrets\.[A-Za-z_]+' "$IMAGE_WF" | sort -u | sed 's/^secrets\.//')" \
  "the one secret it reads is the job's own GITHUB_TOKEN"
# shellcheck disable=SC2016  # the literal text of a workflow expression
assert_ok "the version input reaches the script through env" \
  has_line '          VERSION: ${{ inputs.version }}' "$iw"
# shellcheck disable=SC2016  # the run line's own text, which the runner's shell expands
assert_ok "it renders and keys the image with image-key.sh" \
  contains 'bash server/workspace/image-key.sh release "$RUNNER_TEMP/image"' "$itext"
assert_fail "and hashes nothing itself, so no second copy of the key exists" contains 'sha256sum' "$itext"
assert_ok "the token reaches docker login on stdin, never in an argv" contains '--password-stdin' "$itext"

# The text of one named step's run block, into a file of its own.
step_script() {
  awk -v want="      - name: $2" '
    $0 == want { on = 1; next }
    on && /^      - (name|uses):/ { exit }
    on { print }
  ' "$1" >"$3.yml"
  run_text "$3.yml" >"$3"
}
IW_TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
mkdir -p "$IW_TMP/bin" "$IW_TMP/runner"
cat >"$IW_TMP/bin/docker" <<'STUB'
#!/bin/bash
printf 'docker %s\n' "$*" >>"$DOCKER_LOG"
case "$1" in
  login) printf 'stdin %s\n' "$(cat)" >>"$DOCKER_LOG" ;;
  image) [ "$2 $3 $4" = "inspect --format {{.Size}}" ] || exit 1
         printf '%s\n' "${IMAGE_BYTES-2200000001}" ;;
  push)  printf 'The push refers to repository [ghcr.io/launchwrighthq/devbox-workspace]\n'
         [ -z "${NO_DIGEST-}" ] || exit 0
         printf '%s: digest: sha256:%s size: 4321\n' "${2##*:}" "$(printf 'ab%.0s' $(seq 32))" ;;
esac
exit 0
STUB
chmod +x "$IW_TMP/bin/docker"
step_script "$IMAGE_WF" "Render and key" "$IW_TMP/key.sh"
step_script "$IMAGE_WF" "Build and push" "$IW_TMP/push.sh"
assert_ok "the Render and key step has a script" test -s "$IW_TMP/key.sh"
assert_ok "the Build and push step has a script" test -s "$IW_TMP/push.sh"
iw_env=(RUNNER_TEMP="$IW_TMP/runner" GITHUB_OUTPUT="$IW_TMP/output" GITHUB_STEP_SUMMARY="$IW_TMP/summary"
  GITHUB_ACTOR=fixture-actor DOCKER_LOG="$IW_TMP/docker.log" PATH="$IW_TMP/bin:$PATH")
: >"$IW_TMP/output"; : >"$IW_TMP/docker.log"
iw_rc=0
(cd "$REPO" && env "${iw_env[@]}" bash "$IW_TMP/key.sh") >/dev/null 2>"$IW_TMP/err" || iw_rc=$?
assert_eq "0" "$iw_rc" "the Render and key step exits 0 on this checkout's release files"
[ "$iw_rc" = 0 ] || cat "$IW_TMP/err"
iw_key="$(sed -n 's/^key=//p' "$IW_TMP/output")"
assert_eq "$(bash "$REPO/server/workspace/image-key.sh" release "$IW_TMP/again" 2>/dev/null)" "$iw_key" \
  "and its key output is image-key.sh's release key"
iw_rc=0
iw_out="$(cd "$REPO" && env "${iw_env[@]}" VERSION=4.11.0 IMAGE_KEY="$iw_key" GITHUB_TOKEN=fixture-token \
  bash "$IW_TMP/push.sh" 2>"$IW_TMP/err")" || iw_rc=$?
assert_eq "0" "$iw_rc" "the Build and push step exits 0 against a fake docker"
[ "$iw_rc" = 0 ] || cat "$IW_TMP/err"
iw_ref="ghcr.io/launchwrighthq/devbox-workspace@sha256:$(printf 'ab%.0s' $(seq 32))"
assert_eq "release.image: $iw_ref $iw_key 3" "$(tail -n 1 <<<"$iw_out")" \
  "it prints the line release.image takes, the digest, the key and 2200000001 bytes rounded up to 3 GB"
assert_ok "and writes it into the job summary" grep -qxF "$iw_ref $iw_key 3" "$IW_TMP/summary"
assert_ok "it reads the size of the image it built" \
  grep -qxF "docker image inspect --format {{.Size}} ghcr.io/launchwrighthq/devbox-workspace:4.11.0" "$IW_TMP/docker.log"
assert_ok "it builds with the key as the devbox.dockerfile label" \
  grep -qF -- "--label devbox.dockerfile=$iw_key" "$IW_TMP/docker.log"
assert_ok "and with each pin of release.args as a build argument" \
  grep -qF -- "--build-arg $(head -n 1 "$REPO/server/workspace/release.args")" "$IW_TMP/docker.log"
assert_ok "it pushes the version tag" grep -qxF "docker push ghcr.io/launchwrighthq/devbox-workspace:4.11.0" "$IW_TMP/docker.log"
assert_ok "the token went to docker login on stdin" grep -qxF "stdin fixture-token" "$IW_TMP/docker.log"
assert_eq "1" "$(grep -c 'fixture-token' "$IW_TMP/docker.log")" "and into no docker argv"
iw_rc=0
iw_out="$(cd "$REPO" && env "${iw_env[@]}" VERSION=4.11.0 IMAGE_KEY="$iw_key" GITHUB_TOKEN=fixture-token \
  IMAGE_BYTES=2000000000 bash "$IW_TMP/push.sh" 2>"$IW_TMP/err")" || iw_rc=$?
assert_eq "0" "$iw_rc" "an image of exactly 2000000000 bytes passes the step"
assert_eq "release.image: $iw_ref $iw_key 2" "$(tail -n 1 <<<"$iw_out")" \
  "a size of exactly 2 GB stays 2, with no rounding up"
for bad in '' '0' '2.2GB'; do
  iw_rc=0
  (cd "$REPO" && env "${iw_env[@]}" VERSION=4.11.0 IMAGE_KEY="$iw_key" GITHUB_TOKEN=fixture-token IMAGE_BYTES="$bad" \
    bash "$IW_TMP/push.sh") >/dev/null 2>"$IW_TMP/err" || iw_rc=$?
  assert_eq "1" "$iw_rc" "a size '$bad' that is no byte count fails the step"
  assert_ok "and says so" grep -q 'which is no byte count' "$IW_TMP/err"
done
iw_rc=0
(cd "$REPO" && env "${iw_env[@]}" VERSION=4.11.0 IMAGE_KEY="$iw_key" GITHUB_TOKEN=fixture-token NO_DIGEST=1 \
  bash "$IW_TMP/push.sh") >/dev/null 2>"$IW_TMP/err" || iw_rc=$?
assert_eq "1" "$iw_rc" "a push that prints no digest fails the step"
assert_ok "and says so" grep -q 'printed no digest' "$IW_TMP/err"
for bad in '4.11' '4.11.0;id' ''; do
  iw_rc=0
  (cd "$REPO" && env "${iw_env[@]}" VERSION="$bad" IMAGE_KEY="$iw_key" GITHUB_TOKEN=fixture-token \
    bash "$IW_TMP/push.sh") >/dev/null 2>&1 || iw_rc=$?
  assert_eq "2" "$iw_rc" "a version '$bad' that is not X.Y.Z exits 2 before any docker call"
done
rm -rf "$IW_TMP"

# ── the shared gate workflow ─────────────────────────────────────────────────
#
# client/ci/gate.yml runs in every project that calls it, and no runner is here.
# So this reads its shape, and runs the shell of its plan job against fixtures
# with a fake devbox on PATH, as GitHub would run each step.
g="$(cat "$GATE")"
if python3 -I -c 'import yaml' 2>/dev/null; then
  assert_ok "gate.yml parses as YAML" python3 -I -c 'import sys, yaml; yaml.safe_load(open(sys.argv[1]))' "$GATE"
else
  echo "  skip gate.yml YAML parse: no python3 with the yaml module here"
fi
assert_ok "gate.yml is a reusable workflow" has_lines "$GATE" "on:" "  workflow_call:" "    inputs:"
for input in client-from prepare runs-on runners skip-steps timeout-minutes; do
  assert_ok "gate.yml takes the input $input" grep -qx "      $input:" "$GATE"
done
assert_eq "6" "$(sed -n '/^    inputs:$/,/^[a-z]/p' "$GATE" | grep -c '^      [a-z-]*:$')" "gate.yml takes those six inputs and no other"
assert_ok "its client major is the placeholder the export fills" has_line '  DEVBOX_WORKFLOW_MAJOR: "@MAJOR@"' "$g"
assert_fail "it names no client release" grep -qE '(devbox-client[#@]v?|devbox )[0-9]+\.[0-9]+\.[0-9]+' "$GATE"
assert_ok "the step jobs wait for a setup that passed or was skipped" \
  has_line "    if: \${{ !cancelled() && needs.plan.result == 'success' && (needs.setup.result == 'success' || needs.setup.result == 'skipped') }}" "$g"
# shellcheck disable=SC2016  # the literal text of a workflow expression
assert_ok "a step job runs on its runners entry, else on runs-on" \
  has_line '    runs-on: ${{ fromJSON(inputs.runners)[matrix.step] || inputs.runs-on }}' "$g"
# shellcheck disable=SC2016  # the run line's own text, which the runner's shell expands
assert_ok "and runs its one step and shard" has_line 'devbox verify --local --step "$STEP" --shard "$SHARD"' "$(run_text "$GATE")"
assert_ok "the setup job runs devbox setup" has_line "devbox setup" "$(run_text "$GATE")"
# shellcheck disable=SC2016  # the literal text of a workflow expression
assert_eq "3" "$(grep -c '^          key: ${{ needs.plan.outputs.cache-key }}-${{ runner.os }}-${{ runner.arch }}$' "$GATE")" \
  "the lookup, the save and the restore read one key, with the runner OS and architecture"
assert_fail "and no near match: no restore-keys" grep -qE '^[[:space:]]+restore-keys:' "$GATE"

# step_text JOB NAME: the run text of the step NAME in the job JOB.
step_text() {
  run_text <(awk -v job="  $1:" -v name="$2" '
    $0 == job { injob = 1; next }
    injob && /^  [a-z-]+:$/ { injob = 0 }
    !injob { next }
    /^      - / { instep = ($0 == "      - name: " name) }
    instep { print }
  ' "$GATE")
}
# A step written into several jobs is the same text in each, so a fix to one
# copy cannot leave another behind.
for name in "Install the devbox client" "Package manager" "uv Python" "Prepare"; do
  first=""
  for job in plan setup step; do
    t="$(step_text "$job" "$name")"
    [ -n "$t" ] || continue
    if [ -z "$first" ]; then first="$t"; firstjob="$job"; continue; fi
    assert_eq "$first" "$t" "the step \"$name\" of the $job job is the text of the $firstjob job's"
  done
  assert_ok "the step \"$name\" was found" test -n "$first"
done

GATE_TMP="$STEP_TMP/gate"
mkdir -p "$GATE_TMP/bin"
cat >"$GATE_TMP/bin/devbox" <<'EOF'
#!/bin/bash
case "$*" in
  version) printf 'devbox %s\nprotocol 4\n' "$FAKE_VERSION" ;;
  "ci matrix") if [ -n "${FAKE_CI-}" ]; then exec bash "$FAKE_CI" matrix; fi; printf '%s\n' "$FAKE_MATRIX" ;;
  "ci cache") [ -n "${FAKE_CACHE-}" ] || exit 2; printf '%s\n' "$FAKE_CACHE" ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$GATE_TMP/bin/devbox"
gate_rc=0; gate_out=""
# run_gate_step JOB NAME DIR NAME=VALUE...: the step in DIR, as a runner runs it,
# with only those variables, the fake devbox and a fresh GITHUB_OUTPUT.
run_gate_step() {
  local text dir="$3"
  text="$(step_text "$1" "$2")"
  shift 3
  : >"$GATE_TMP/output"
  gate_rc=0
  gate_out="$(cd "$dir" && env -i PATH="$GATE_TMP/bin:$PATH" GITHUB_OUTPUT="$GATE_TMP/output" \
    DEVBOX_WORKFLOW_MAJOR=4 "$@" bash -c "$text" 2>&1)" || gate_rc=$?
}
output() { sed -n "s/^$1=//p" "$GATE_TMP/output"; }
cache_paths() { sed -n '/^paths<<DEVBOX_CACHE_PATHS$/,/^DEVBOX_CACHE_PATHS$/p' "$GATE_TMP/output" | sed '1d;$d'; }
# fixture NAME FILE=CONTENT...: a git checkout with those files tracked.
fixture() {
  local d="$GATE_TMP/$1" kv; shift
  mkdir -p "$d"
  git -C "$d" init -q
  for kv in "$@"; do
    mkdir -p "$(dirname "$d/${kv%%=*}")"
    printf '%s\n' "${kv#*=}" >"$d/${kv%%=*}"
  done
  git -C "$d" add -A
  printf '%s' "$d"
}

T="Read the toolchain"
d="$(fixture pnpm package.json='{"name": "a",
  "packageManager": "pnpm@9.15.0+sha512.abc"}' .nvmrc=22 pnpm-lock.yaml=x)"
run_gate_step plan "$T" "$d" CLIENT_FROM=
assert_eq "0" "$gate_rc" "a package.json project reads its toolchain: $gate_out"
assert_eq "package.json|npm|true|.nvmrc||pnpm@9.15.0+sha512.abc|false" \
  "$(output client-from)|$(output client-kind)|$(output node)|$(output node-version-file)|$(output node-version)|$(output package-manager)|$(output uv)" \
  "the pin in package.json, Node from .nvmrc, pnpm from packageManager, no uv"
d="$(fixture engines package.json='{"engines": {
  "node": ">=22"}}')"
run_gate_step plan "$T" "$d" CLIENT_FROM=
assert_eq "package.json|" "$(output node-version-file)|$(output node-version)" "with no .nvmrc, Node comes from engines.node"
d="$(fixture lts package.json='{"name": "a"}')"
run_gate_step plan "$T" "$d" CLIENT_FROM=
assert_eq "|lts/*" "$(output node-version-file)|$(output node-version)" "with no version anywhere, Node is the LTS"
d="$(fixture py pyproject.toml='[project]' app/uv.lock=x web/package-lock.json=x)"
run_gate_step plan "$T" "$d" CLIENT_FROM=
assert_eq "pyproject.toml|uv|true|true" "$(output client-from)|$(output client-kind)|$(output uv)|$(output node)" \
  "a pyproject.toml project: the pin there, uv, and Node for a tracked lock in a subfolder"
d="$(fixture none README=x)"
run_gate_step plan "$T" "$d" CLIENT_FROM=
assert_eq "1" "$gate_rc" "a checkout with neither package file fails"
assert_ok "with an ::error that says so" contains "::error title=devbox gate::no client-from input" "$gate_out"
run_gate_step plan "$T" "$d" CLIENT_FROM=README
assert_eq "1" "$gate_rc" "a client-from that is no package file fails"
d="$(fixture bun package.json='{"packageManager": "bun@1.2.0"}')"
run_gate_step plan "$T" "$d" CLIENT_FROM=
assert_eq "1" "$gate_rc" "a packageManager this workflow does not install fails"

T="Find the client pin"
d="$(fixture pin pyproject.toml='devbox = ["devbox-client @ git+https://github.com/launchwrighthq/devbox-client@v4.1.0"]')"
run_gate_step plan "$T" "$d" CLIENT_FROM=pyproject.toml CLIENT_KIND=uv
assert_eq "0|devbox-client @ git+https://github.com/launchwrighthq/devbox-client@v4.1.0" "$gate_rc|$(output client-spec)" \
  "the pin of a pyproject.toml is its devbox-client requirement"
d="$(fixture twopins pyproject.toml='a = ["devbox-client @ git+https://x.invalid/c@v4.1.0"]
b = ["devbox-client @ git+https://x.invalid/c@v4.0.0"]')"
run_gate_step plan "$T" "$d" CLIENT_FROM=pyproject.toml CLIENT_KIND=uv
assert_eq "1" "$gate_rc" "two different pins fail: one pin per project"
d="$(fixture nopin pyproject.toml='[project]')"
run_gate_step plan "$T" "$d" CLIENT_FROM=pyproject.toml CLIENT_KIND=uv
assert_eq "1" "$gate_rc" "no pin fails"
assert_ok "and names the file" contains "pyproject.toml holds no" "$gate_out"
if command -v node >/dev/null 2>&1; then
  d="$(fixture npmpin package.json='{"devDependencies": {"@launchwrighthq/devbox-client": "github:launchwrighthq/devbox-client#v4.1.0"}}')"
  run_gate_step plan "$T" "$d" CLIENT_FROM=package.json CLIENT_KIND=npm
  assert_eq "0|github:launchwrighthq/devbox-client#v4.1.0" "$gate_rc|$(output client-spec)" \
    "the pin of a package.json is its devDependencies entry"
  d="$(fixture npmws package.json='{"dependencies": {"@launchwrighthq/devbox-client": "workspace:*"}}')"
  run_gate_step plan "$T" "$d" CLIENT_FROM=package.json CLIENT_KIND=npm
  assert_eq "1" "$gate_rc" "a workspace pin fails, because the client installs outside the project"
  d="$(fixture npmnone package.json='{"dependencies": {}}')"
  run_gate_step plan "$T" "$d" CLIENT_FROM=package.json CLIENT_KIND=npm
  assert_eq "1" "$gate_rc" "a package.json with no client entry fails"
else
  echo "  skip the package.json pin lookup: no node here"
fi

T="Check the client major"
run_gate_step plan "$T" "$GATE_TMP" CLIENT_FROM=package.json FAKE_VERSION=4.1.0
assert_eq "0" "$gate_rc" "a 4.x client passes the workflow of major 4"
run_gate_step plan "$T" "$GATE_TMP" CLIENT_FROM=package.json FAKE_VERSION=3.6.0
assert_eq "1" "$gate_rc" "a 3.x client fails it"
assert_ok "with an ::error that names the branch to call" contains "pins devbox 3.6.0, and this is the gate workflow of major 4; call gate.yml@v3" "$gate_out"
run_gate_step plan "$T" "$GATE_TMP" CLIENT_FROM=package.json FAKE_VERSION=4.1.0 DEVBOX_WORKFLOW_MAJOR=@MAJOR@
assert_eq "1" "$gate_rc" "the unexported workflow, with its placeholder, refuses to run"

T="Matrix"
M='{"include":[{"step":"lint","shard":"1/1"},{"step":"e2e","shard":"1/1"},{"step":"test:unit","shard":"1/2"},{"step":"test:unit","shard":"2/2"}]}'
run_gate_step plan "$T" "$GATE_TMP" FAKE_MATRIX="$M" SKIP_STEPS= RUNNERS="{}"
assert_eq "0|$M" "$gate_rc|$(output matrix)" "with no skip-steps the matrix is devbox ci matrix"
run_gate_step plan "$T" "$GATE_TMP" FAKE_MATRIX="$M" SKIP_STEPS="e2e test:unit"
assert_eq '{"include":[{"step":"lint","shard":"1/1"}]}' "$(output matrix)" "skip-steps leaves out every entry of each step it names"
run_gate_step plan "$T" "$GATE_TMP" FAKE_MATRIX="$M" SKIP_STEPS="lint e2e test:unit"
assert_eq "1" "$gate_rc" "a matrix of no entry fails, never a green run over no step"
assert_eq "" "$(output matrix)" "and writes no matrix"
run_gate_step plan "$T" "$GATE_TMP" FAKE_MATRIX="$M" SKIP_STEPS="eee2"
assert_eq "1" "$gate_rc" "a skip-steps name that no step holds fails"
assert_ok "and names it" contains "skip-steps names eee2" "$gate_out"
run_gate_step plan "$T" "$GATE_TMP" FAKE_MATRIX='{"include":[{"step":"lint","shard":"1/1"}]}' SKIP_STEPS=
assert_eq '{"include":[{"step":"lint","shard":"1/1"}]}' "$(output matrix)" "a matrix of one entry passes as it is"
# The real `devbox ci matrix`, because the workflow and the client share the
# rule for a group that loses a step.
steps_dir="$(fixture groups .devbox/steps='types:a -- x
types:b -- x
types:c -- x
lint -- x')"
git -C "$steps_dir" init -q
matrix_of() { # matrix_of <skip-steps> <runners>
  run_gate_step plan "$T" "$steps_dir" FAKE_CI="$REPO/client/libexec/devbox-ci" SKIP_STEPS="$1" RUNNERS="$2"
  printf '%s|%s' "$gate_rc" "$(output matrix | grep -oE '"step":"[^"]*"' | cut -d'"' -f4 | tr '\n' ' ' | sed 's/ $//')"
}
assert_eq '0|types:* lint' "$(matrix_of "" '{}')" "the steps of one prefix are one entry"
assert_eq '0|types:a types:c lint' "$(matrix_of "types:b" '{}')" "a skipped step of a group leaves the others, each on its own"
assert_eq '0|types:a types:b types:c lint' "$(matrix_of "" '{ "types:c" : "big", "lint": "small" }')" "a step with a runner label of its own gets a job of its own"
assert_eq '0|types:* lint' "$(matrix_of "" '{"types:*": "big"}')" "a runner label may name the group"
assert_eq '0|lint' "$(matrix_of "types:*" '{}')" "skip-steps may name the group"
assert_eq '0|lint' "$(matrix_of "types:*" '{"types:c": "big"}')" "also when a runner label split it"
assert_eq '1|' "$(matrix_of "types:z" '{}')" "a skipped name that no step has still fails"

T="Cache key and paths"
K="devbox-setup-$(printf '%064d' 7)"
run_gate_step plan "$T" "$GATE_TMP" NODE_USED=false UV_USED=true \
  FAKE_CACHE="{\"key\":\"$K\",\"paths\":[\"app/.venv\",\"web/node_modules\",\".git/devbox/setup\"]}"
assert_eq "0|$K" "$gate_rc|$(output key)" "the cache key is the client's"
assert_eq "$(printf '%s\n' app/.venv web/node_modules .git/devbox/setup .git/devbox/uv-python)" "$(cache_paths)" \
  "the paths are the client's, one per line, and uv's Python with a .venv"
run_gate_step plan "$T" "$GATE_TMP" NODE_USED=false UV_USED=true FAKE_CACHE="{\"key\":\"$K\",\"paths\":[]}"
assert_eq "0|" "$gate_rc|$(cache_paths)" "no paths from the client are no paths, and no uv Python alone"
run_gate_step plan "$T" "$GATE_TMP" NODE_USED=false UV_USED=false FAKE_CACHE="{\"key\":\"$K\",\"paths\":[\"node_modules\"]}"
assert_eq "node_modules" "$(cache_paths)" "one path is one line"
run_gate_step plan "$T" "$GATE_TMP" NODE_USED=false UV_USED=false FAKE_CACHE='{"paths":[]}'
assert_eq "1" "$gate_rc" "a cache answer with no key fails"
run_gate_step plan "$T" "$GATE_TMP" NODE_USED=false UV_USED=false
assert_eq "1" "$gate_rc" "a client with no devbox ci cache fails"
assert_ok "and the error names the release that added it" contains "arrived in 4.1.0" "$gate_out"

# The export places the workflow where GitHub serves it, with the major of
# VERSION, and keeps no copy of the placeholder in the client tree. The escape
# is the CI export check's: before the first release image exists, the export
# refuses a checkout with no release.image, and this check is about gate.yml.
if command -v jq >/dev/null 2>&1; then
  DEVBOX_EXPORT_ALLOW_NO_IMAGE=1 bash "$REPO/tools/export-client.sh" "$GATE_TMP/export" >/dev/null 2>&1
  assert_ok "the export writes .github/workflows/gate.yml" test -f "$GATE_TMP/export/.github/workflows/gate.yml"
  read -r release <"$REPO/VERSION"
  assert_eq "$(sed "s/@MAJOR@/${release%%.*}/g" "$GATE")" "$(cat "$GATE_TMP/export/.github/workflows/gate.yml")" \
    "it is client/ci/gate.yml with every major from VERSION"
  assert_fail "and the client tree holds no client/ci/" test -e "$GATE_TMP/export/client/ci"
else
  echo "  skip the gate.yml export check: tools/export-client.sh needs jq"
fi
read -r release <"$REPO/VERSION"
assert_ok "the README's caller names the branch of VERSION's major" \
  grep -qxF "    uses: launchwrighthq/devbox-client/.github/workflows/gate.yml@v${release%%.*}" "$REPO/README.md"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
