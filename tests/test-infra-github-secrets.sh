#!/bin/bash
# infra/github-secrets.sh, behind `infra/deploy secrets`, driven against a fake gh.
#
# Every key of .env.production that has a value must reach
# `gh secret set --env production` on its stdin and never in an argv, against
# the repository the deployment directory's git origin names. A missing required
# value is refused by name before anything is sent, and --dry-run calls nothing
# and prints names and API paths only. Before the first secret, the production
# environment gets custom deployment branch policies with main, added only when
# the listing lacks it. After the last secret, a key the file leaves empty loses
# its environment secret, and every repository-level copy is deleted. A 404 is
# no failure. The alert URL is optional: an empty one sets nothing and prints
# that alerts are off. The fake gh records each argv in one log, each
# secret's stdin in a file named after the secret, and each `--input -` body in
# a file named after the method and the last path part.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT

T="$TMP/checkout"
D="$TMP/deployment"
mkdir -p "$T/infra" "$T/client/libexec" "$TMP/bin" "$TMP/stdin" "$D"
cp "$REPO/infra/github-secrets.sh" "$REPO/infra/read.sh" "$REPO/infra/deploy" "$T/infra/"
cp "$REPO/client/libexec/devbox-config" "$T/client/libexec/"
cp "$REPO/infra/template/.env.example" "$D/"
git -C "$D" init -q
SCP_ORIGIN=git@github.com:example-org/deployment.git
SSH_ORIGIN=ssh://git@github.com/example-org/deployment.git
git -C "$D" remote add origin "$SCP_ORIGIN"
export DEVBOX_DEPLOY_DIR="$D"
GH_LOG="$TMP/gh.log"
STDIN_DIR="$TMP/stdin"
export GH_LOG STDIN_DIR

# FAKE_GH_POLICIES is what the policy listing prints after its --jq filter:
# "<type> <name>" lines. FAKE_GH_REPO_SECRETS and FAKE_GH_ENV_SECRETS name the
# repository-level and environment secrets that exist; deleting any other one
# answers gh's 404 message.
cat >"$TMP/bin/gh" <<'STUB'
#!/bin/bash
printf 'gh %s\n' "$*" >>"$GH_LOG"
case "$1 $2" in
  "secret set")
    cat >"$STDIN_DIR/$3"
    [ "$3" != "${FAKE_GH_FAIL_ON-}" ] || { echo "HTTP 403" >&2; exit 1; }
    exit 0 ;;
  "secret delete")
    [ "$3" != "${FAKE_GH_DELETE_FAIL_ON-}" ] || { echo "failed to delete secret $3: HTTP 403: Forbidden" >&2; exit 1; }
    case " $* " in
      *" --env "*) case " ${FAKE_GH_ENV_SECRETS-} " in *" $3 "*) exit 0 ;; esac ;;
      *) case " ${FAKE_GH_REPO_SECRETS-} " in *" $3 "*) exit 0 ;; esac ;;
    esac
    echo "failed to delete secret $3: HTTP 404: Not Found (https://api.github.com/repos/example-org/deployment/actions/secrets/$3)" >&2
    exit 1 ;;
  "api --method")
    method="$3" path="${4%%\?*}"
    case " $* " in *" --input - "*) cat >"$STDIN_DIR/api.$method.${path##*/}" ;; esac
    [ "$method $path" != "${FAKE_GH_API_FAIL_ON-}" ] || { echo "HTTP 403" >&2; exit 1; }
    case "$method $path" in
      "GET "*/deployment-branch-policies)
        case " $* " in
          *'| .id'*) printf '%s' "${FAKE_GH_TAG_POLICY_IDS-}" ;;
          *) printf '%s' "${FAKE_GH_POLICIES-}" ;;
        esac ;;
      GET*) echo "fake gh: unexpected [$*]" >&2; exit 99 ;;
      *) echo '{}' ;;
    esac
    exit 0 ;;
esac
echo "fake gh: unexpected [$*]" >&2
exit 99
STUB
chmod +x "$TMP/bin/gh"

ssh-keygen -q -t ed25519 -N '' -C gh-secrets-test -f "$TMP/deploy_key" >/dev/null 2>&1
KEY_B64="$(base64 -w0 <"$TMP/deploy_key")"
TSKEY='tskey-auth-NeverInAnArgv0001'
PW='Zq8LgateTestPasswordNeverInAnArgv0123456789'
URL='https://alerts.invalid/devbox-alerts-topic-secret'
OWN='OperatorOwnValueNeverInAnArgv'

prod() { rm -f "$D/.env.production"; printf '%s\n' "$@" >"$D/.env.production"; chmod 600 "$D/.env.production"; }
full() {
  prod '# Gate' "DEVBOX_GATE_PASSWORD=$PW" '' '# Alerts' "DEVBOX_ALERT_URL=$URL" '' '# Hetzner' 'HCLOUD_TOKEN=' \
    '' '# CI' "DEVBOX_DEPLOY_SSH_KEY=$KEY_B64" "TAILSCALE_AUTHKEY=$TSKEY"
}
PUSHED="DEVBOX_GATE_PASSWORD DEVBOX_ALERT_URL DEVBOX_DEPLOY_SSH_KEY TAILSCALE_AUTHKEY"

out=""; err=""; rc=0; log=""
run() {
  : >"$GH_LOG"; rm -f "$STDIN_DIR"/*
  out="$(env PATH="$TMP/bin:$PATH" bash "$T/infra/deploy" secrets "$@" 2>"$TMP/err")"
  rc=$?
  err="$(cat "$TMP/err")"
  log="$(cat "$GH_LOG")"
  return 0
}
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
has_line() { grep -qxF -- "$1" <<<"$2"; }
gh_ran() { [ -s "$GH_LOG" ]; }
# The line number in the gh log $1 of the first or the last line holding $2.
first_at() { grep -nF -- "$2" <<<"$1" | head -n 1 | cut -d: -f1; }
last_at() { grep -nF -- "$2" <<<"$1" | tail -n 1 | cut -d: -f1; }
GH_REPO=example-org/deployment
ENV_PATH=repos/$GH_REPO/environments/production
POL_PATH="$ENV_PATH/deployment-branch-policies"
no_value_in() {
  ! grep -qF -e "$KEY_B64" -e "$TSKEY" -e "$PW" -e "$URL" -e "$OWN" <<<"$1"
}

# ── --dry-run ────────────────────────────────────────────────────────────────
full
run --dry-run
assert_eq "0" "$rc" "--dry-run exits 0"
for name in $PUSHED; do
  assert_ok "--dry-run names $name on the production environment of the origin's repository" \
    contains "would set $name on environment production of $GH_REPO" "$out"
  assert_ok "and the PUT that sets it" contains "PUT $ENV_PATH/secrets/$name" "$out"
  assert_ok "--dry-run names the delete of the repository-level $name" \
    contains "would delete the repository-level secret $name on $GH_REPO: gh secret delete $name --repo $GH_REPO" "$out"
done
assert_ok "--dry-run names the delete of the empty HCLOUD_TOKEN's environment secret" \
  contains "would delete the production environment secret HCLOUD_TOKEN on $GH_REPO: gh secret delete HCLOUD_TOKEN --env production --repo $GH_REPO" "$out"
assert_fail "and never sets it" contains "would set HCLOUD_TOKEN" "$out"
assert_ok "--dry-run prints the environment PUT" contains "would call PUT $ENV_PATH (" "$out"
assert_ok "--dry-run prints the policy listing" has_line "would call GET $POL_PATH" "$out"
assert_ok "--dry-run prints the main policy" contains "would call POST $POL_PATH (name main, type branch" "$out"
assert_fail "and no tag policy" contains "type tag" "$out"
assert_ok "--dry-run says nothing was sent" has_line "dry run: nothing was sent" "$out"
assert_fail "--dry-run calls no gh" gh_ran
assert_eq "" "$(ls "$STDIN_DIR")" "--dry-run hands gh no body and no value"
assert_ok "--dry-run prints no value" no_value_in "$out$err"

# ── a real run ───────────────────────────────────────────────────────────────
FAKE_GH_REPO_SECRETS="DEVBOX_DEPLOY_SSH_KEY DEVBOX_GATE_PASSWORD" FAKE_GH_ENV_SECRETS="HCLOUD_TOKEN" run
assert_eq "0" "$rc" "a run with every value exits 0"
assert_ok "the environment is created or updated with custom branch policies" \
  has_line "gh api --method PUT $ENV_PATH --input -" "$log"
assert_eq "false true" \
  "$(jq -r '.deployment_branch_policy | "\(.protected_branches) \(.custom_branch_policies)"' "$STDIN_DIR/api.PUT.production")" \
  "protected_branches false, custom_branch_policies true"
assert_ok "the policies are listed first" contains "gh api --method GET $POL_PATH --paginate --jq " "$log"
assert_ok "main is added as a branch policy" has_line "gh api --method POST $POL_PATH -f name=main -f type=branch" "$log"
assert_eq "1" "$(grep -c "^gh api --method POST $POL_PATH" <<<"$log")" "and it is the one policy added"
assert_fail "no ruleset is written" grep -q 'rulesets' <<<"$log"
assert_eq "1" "$(first_at "$log" "gh api --method PUT $ENV_PATH ")" "the environment comes before anything else"
for name in $PUSHED; do
  assert_ok "gh secret set $name names the production environment" \
    has_line "gh secret set $name --env production --repo $GH_REPO" "$log"
  assert_ok "and its repository-level copy is deleted" has_line "gh secret delete $name --repo $GH_REPO" "$log"
done
assert_eq "4" "$(grep -c '^gh secret set .* --env production ' <<<"$log")" "every gh secret set carries --env production"
assert_eq "4" "$(grep -c '^gh secret set ' <<<"$log")" "four secrets set, the keys with a value, and nothing else"
assert_ok "the empty HCLOUD_TOKEN leaves the environment" \
  has_line "gh secret delete HCLOUD_TOKEN --env production --repo $GH_REPO" "$log"
assert_ok "and the run says so" has_line "deleted the production environment secret HCLOUD_TOKEN on $GH_REPO" "$out"
assert_ok "and its repository-level copy is deleted too" has_line "gh secret delete HCLOUD_TOKEN --repo $GH_REPO" "$log"
assert_eq "6" "$(grep -c '^gh secret delete ' <<<"$log")" "one environment delete and five repository-level deletes"
assert_ok "every API call comes before the first secret" \
  test "$(last_at "$log" "gh api ")" -lt "$(first_at "$log" "gh secret set ")"
assert_ok "every delete comes after the last secret" \
  test "$(last_at "$log" "gh secret set ")" -lt "$(first_at "$log" "gh secret delete ")"
assert_ok "a deleted copy is reported" contains "deleted the repository-level secret DEVBOX_GATE_PASSWORD" "$out"
assert_ok "a 404 is reported as no copy" has_line "no repository-level secret TAILSCALE_AUTHKEY on $GH_REPO" "$out"
assert_eq "$KEY_B64" "$(cat "$STDIN_DIR/DEVBOX_DEPLOY_SSH_KEY")" "the deploy key crosses on stdin"
assert_eq "$TSKEY" "$(cat "$STDIN_DIR/TAILSCALE_AUTHKEY")" "the Tailscale auth key crosses on stdin"
assert_eq "$PW" "$(cat "$STDIN_DIR/DEVBOX_GATE_PASSWORD")" "the gate password crosses on stdin"
assert_eq "$URL" "$(cat "$STDIN_DIR/DEVBOX_ALERT_URL")" "the alert URL crosses on stdin"
assert_ok "no value is in any gh argv" no_value_in "$log"
assert_ok "no value is printed" no_value_in "$out$err"
assert_fail "a filled alert URL prints no alerts-off line" contains "alerts are off" "$out"
# The parser strips one pair of outer quotes, as the client does, so CI sends
# the value a laptop deploy sends.
prod '# Gate' "DEVBOX_GATE_PASSWORD='$PW'" '' '# CI' "DEVBOX_DEPLOY_SSH_KEY=$KEY_B64"
run
assert_eq "$PW" "$(cat "$STDIN_DIR/DEVBOX_GATE_PASSWORD")" "a quoted gate password is pushed as infra/deploy reads it"
assert_ok "and a key the file leaves out loses its environment secret too" \
  has_line "gh secret delete DEVBOX_ALERT_URL --env production --repo $GH_REPO" "$log"

# ── a block the operator added to the master ─────────────────────────────────
cp "$D/.env.example" "$TMP/master.orig"
printf '\n# Own\nOPERATOR_OWN_KEY=\n' >>"$D/.env.example"
full
printf '\n# Own\nOPERATOR_OWN_KEY=%s\n' "$OWN" >>"$D/.env.production"
run
assert_eq "0" "$rc" "a key of the operator's own block is accepted"
assert_eq "$OWN" "$(cat "$STDIN_DIR/OPERATOR_OWN_KEY" 2>/dev/null)" "and pushed on stdin, as every key with a value is"
assert_ok "and in no argv" no_value_in "$log"
cp "$TMP/master.orig" "$D/.env.example"
full
printf '\n# Own\nOPERATOR_OWN_KEY=%s\n' "$OWN" >>"$D/.env.production"
run
assert_eq "2" "$rc" "a key the master does not hold exits 2"
assert_ok "and the refusal names it" contains "unknown key OPERATOR_OWN_KEY" "$err"
assert_fail "and nothing was sent" gh_ran

# ── a second run adds nothing that exists ───────────────────────────────────
full
FAKE_GH_POLICIES=$'branch main\n' run
assert_eq "0" "$rc" "a run against a configured repository exits 0"
assert_fail "no branch policy is added twice" grep -qF "gh api --method POST $POL_PATH" <<<"$log"
assert_ok "and says main is allowed" has_line "the production environment already allows the branch main" "$out"
assert_ok "the environment PUT still runs" has_line "gh api --method PUT $ENV_PATH --input -" "$log"
assert_eq "4" "$(grep -c '^gh secret set ' <<<"$log")" "and the four secrets are set"
FAKE_GH_POLICIES=$'tag main\n' run
assert_ok "a main tag policy is not the main branch policy" has_line "gh api --method POST $POL_PATH -f name=main -f type=branch" "$log"

# ── the origin ───────────────────────────────────────────────────────────────
for origin in https://github.com/example-org/deployment "$SSH_ORIGIN" \
              git@github-work:example-org/deployment.git; do
  git -C "$D" remote set-url origin "$origin"
  run --dry-run
  assert_ok "an origin of $origin names $GH_REPO" contains "would set DEVBOX_GATE_PASSWORD on environment production of $GH_REPO:" "$out"
done
git -C "$D" remote set-url origin /srv/git/deployment
run --dry-run
assert_eq "2" "$rc" "an origin that ends in no <owner>/<repo> of GitHub's shape exits 2"
git -C "$D" remote remove origin
run
assert_eq "2" "$rc" "a deployment directory with no origin exits 2"
assert_ok "and the refusal says to push it first" contains "has no git remote origin" "$err"
assert_fail "and nothing was sent" gh_ran
git -C "$D" remote add origin "$SCP_ORIGIN"

# ── an API failure stops the run before any secret ───────────────────────────
FAKE_GH_API_FAIL_ON="PUT $ENV_PATH" run
assert_eq "1" "$rc" "a failed environment PUT exits 1"
assert_fail "and no secret is set" grep -q '^gh secret ' <<<"$log"
FAKE_GH_API_FAIL_ON="POST $POL_PATH" run
assert_eq "1" "$rc" "a failed policy POST exits 1"
assert_fail "and no secret is set" grep -q '^gh secret ' <<<"$log"
FAKE_GH_API_FAIL_ON="GET $POL_PATH" run
assert_eq "1" "$rc" "a failed policy listing exits 1"
assert_fail "and no secret is set" grep -q '^gh secret ' <<<"$log"

# ── a tag policy an earlier setup left: deleted, main alone deploys ──────────
# No ruleset protects a tag here, so a tag policy would hand the secrets to a
# job on any commit a writer tags.
FAKE_GH_POLICIES=$'branch main\ntag v*\n' FAKE_GH_TAG_POLICY_IDS=$'31\n' run
assert_eq "0" "$rc" "a run over a leftover tag policy exits 0"
assert_ok "the tag policy is deleted" has_line "gh api --method DELETE $POL_PATH/31" "$log"
assert_ok "and the run says a pushed tag deploys nothing" contains "a pushed tag deploys nothing" "$err"
assert_fail "and no tag policy is added" grep -qF -- "type=tag" <<<"$log"
assert_ok "every API call still comes before the first secret" \
  test "$(last_at "$log" "gh api ")" -lt "$(first_at "$log" "gh secret set ")"
assert_ok "and the secrets are set on the environment" grep -q '^gh secret set DEVBOX_GATE_PASSWORD --env production' <<<"$log"
FAKE_GH_TAG_POLICY_IDS=$'not-a-number\n' run
assert_eq "1" "$rc" "a tag policy id that is not a number exits 1"
assert_fail "and no secret is set" grep -q '^gh secret ' <<<"$log"
FAKE_GH_TAG_POLICY_IDS=$'31\n' FAKE_GH_API_FAIL_ON="DELETE $POL_PATH/31" run
assert_eq "1" "$rc" "a failed tag policy delete exits 1"
assert_fail "and no secret is set" grep -q '^gh secret ' <<<"$log"
FAKE_GH_TAG_POLICY_IDS=$'31\n' run --dry-run
assert_eq "0" "$rc" "the dry run over a tag policy exits 0"
assert_fail "and calls no gh" test -s "$GH_LOG"

# ── no alert URL: alerts off, the environment secret deleted ─────────────────
# Alerts are optional. An empty value means no alerts on every host, so neither
# the environment nor the repository may hold a URL that an earlier run set, and
# the run says alerts are off rather than skipping quietly.
no_alert_line() { ! grep -q "would set DEVBOX_ALERT_URL" <<<"$1"; }
prod '# Gate' "DEVBOX_GATE_PASSWORD=$PW" '' '# Alerts' 'DEVBOX_ALERT_URL=' '' '# Hetzner' 'HCLOUD_TOKEN=' \
  '' '# CI' "DEVBOX_DEPLOY_SSH_KEY=$KEY_B64" "TAILSCALE_AUTHKEY=$TSKEY"
run --dry-run
assert_eq "0" "$rc" "--dry-run with an empty alert URL exits 0"
assert_ok "and plans no set of it" no_alert_line "$out"
assert_eq "3" "$(grep -c '^would set ' <<<"$out")" "and plans the three secrets that have a value"
assert_ok "and plans the delete of the environment secret" \
  contains "would delete the production environment secret DEVBOX_ALERT_URL on $GH_REPO: gh secret delete DEVBOX_ALERT_URL --env production --repo $GH_REPO" "$out"
assert_ok "and the delete of the repository-level copy" \
  contains "would delete the repository-level secret DEVBOX_ALERT_URL on $GH_REPO: gh secret delete DEVBOX_ALERT_URL --repo $GH_REPO" "$out"
assert_eq "1" "$(grep -c '^alerts are off: ' <<<"$out")" "and prints one line that says alerts are off"
assert_fail "and calls no gh" gh_ran
assert_eq "" "$(ls "$STDIN_DIR")" "and hands gh no value"

FAKE_GH_ENV_SECRETS=DEVBOX_ALERT_URL FAKE_GH_REPO_SECRETS=DEVBOX_ALERT_URL run
assert_eq "0" "$rc" "a run with an empty alert URL exits 0"
assert_fail "it sets no DEVBOX_ALERT_URL" grep -q '^gh secret set DEVBOX_ALERT_URL ' <<<"$log"
assert_ok "and nothing crossed for it" test ! -e "$STDIN_DIR/DEVBOX_ALERT_URL"
assert_eq "3" "$(grep -c '^gh secret set .* --env production ' <<<"$log")" "the three secrets that have a value are set"
assert_ok "the environment secret is deleted" \
  has_line "gh secret delete DEVBOX_ALERT_URL --env production --repo $GH_REPO" "$log"
assert_ok "and the delete is reported" has_line "deleted the production environment secret DEVBOX_ALERT_URL on $GH_REPO" "$out"
# With the environment secret gone, the deploy job reads a repository secret of
# the same name, so a cleared URL would come back from there.
assert_ok "the repository-level copy is deleted too" \
  has_line "gh secret delete DEVBOX_ALERT_URL --repo $GH_REPO" "$log"
assert_ok "and that delete is reported" has_line "deleted the repository-level secret DEVBOX_ALERT_URL on $GH_REPO" "$out"
assert_eq "5" "$(grep -c "^gh secret delete [A-Z_]* --repo $GH_REPO\$" <<<"$log")" \
  "a repository-level delete for each of the five keys of the template"
assert_eq "1" "$(grep -c '^alerts are off: ' <<<"$out")" "one line says alerts are off"
run
assert_eq "0" "$rc" "an environment with no alert URL to delete exits 0"
assert_ok "and the 404 is reported as none" has_line "no production environment secret DEVBOX_ALERT_URL on $GH_REPO" "$out"
prod '# Gate' "DEVBOX_GATE_PASSWORD=$PW" '' '# CI' "DEVBOX_DEPLOY_SSH_KEY=$KEY_B64"
run
assert_eq "0" "$rc" "a file with no DEVBOX_ALERT_URL line at all exits 0"
assert_ok "and deletes the environment secret too" \
  has_line "gh secret delete DEVBOX_ALERT_URL --env production --repo $GH_REPO" "$log"
assert_eq "1" "$(grep -c '^alerts are off: ' <<<"$out")" "and says alerts are off"
FAKE_GH_DELETE_FAIL_ON=DEVBOX_ALERT_URL run
assert_eq "1" "$rc" "an environment delete that fails with anything but 404 exits 1"
assert_ok "and names it" contains "gh secret delete DEVBOX_ALERT_URL failed" "$err"

# ── missing values, refused by name before anything is sent ─────────────────
prod '# Gate' "DEVBOX_GATE_PASSWORD=$PW"
run
assert_eq "2" "$rc" "no DEVBOX_DEPLOY_SSH_KEY exits 2"
assert_ok "and the refusal names it" contains "sets no DEVBOX_DEPLOY_SSH_KEY" "$err"
assert_fail "and nothing was sent" gh_ran
run --dry-run
assert_eq "2" "$rc" "--dry-run refuses it too"
prod '# Gate' 'DEVBOX_GATE_PASSWORD=' '' '# CI' "DEVBOX_DEPLOY_SSH_KEY=$KEY_B64"
run
assert_eq "2" "$rc" "an empty DEVBOX_GATE_PASSWORD exits 2"
assert_ok "and the refusal names it" contains "sets no DEVBOX_GATE_PASSWORD" "$err"
assert_fail "and nothing was sent" gh_ran
run --dry-run
assert_eq "2" "$rc" "--dry-run refuses an empty gate password too"
prod '# Gate' 'DEVBOX_GATE_PASSWORD=shortButSecret123' '' '# CI' "DEVBOX_DEPLOY_SSH_KEY=$KEY_B64"  # gitleaks:allow
run
assert_eq "2" "$rc" "a gate password under 32 characters exits 2, by infra/deploy's own rule"
assert_fail "without printing it" contains "shortButSecret123" "$out$err"
assert_fail "and nothing was sent" gh_ran
prod '# Gate' "DEVBOX_GATE_PASSWORD=$PW" '' '# Alerts' 'DEVBOX_ALERT_URL=http://alerts.invalid/x' '' '# CI' "DEVBOX_DEPLOY_SSH_KEY=$KEY_B64"
run
assert_eq "2" "$rc" "an alert URL the watchdog would refuse exits 2"
prod '# Gate' "DEVBOX_GATE_PASSWORD=$PW" '' '# CI' "DEVBOX_DEPLOY_SSH_KEY=$(printf 'not a key\n' | base64 -w0)"
run
assert_eq "2" "$rc" "a deploy key that does not decode to an OpenSSH private key exits 2"
assert_ok "and the refusal says how to write it" contains "base64 -w0" "$err"
assert_fail "and nothing was sent" gh_ran
full
chmod 644 "$D/.env.production"
run
assert_eq "2" "$rc" "a .env.production other users can read exits 2"
assert_fail "and nothing was sent" gh_ran
full
run --bogus
assert_eq "2" "$rc" "an unknown argument exits 2"

# ── gh fails ─────────────────────────────────────────────────────────────────
FAKE_GH_FAIL_ON=DEVBOX_GATE_PASSWORD run
assert_eq "1" "$rc" "a gh failure exits 1"
assert_ok "and names the secret" contains "gh secret set DEVBOX_GATE_PASSWORD --env production failed" "$err"
assert_fail "and deletes nothing" grep -q '^gh secret delete ' <<<"$log"
FAKE_GH_DELETE_FAIL_ON=TAILSCALE_AUTHKEY run
assert_eq "1" "$rc" "a delete that fails with anything but 404 exits 1"
assert_ok "and names the secret" contains "gh secret delete TAILSCALE_AUTHKEY failed" "$err"
assert_ok "and shows gh's message" contains "HTTP 403: Forbidden" "$err"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
