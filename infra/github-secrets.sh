#!/bin/bash
# Push every key of .env.production that has a value to the production
# environment secrets of the deployment directory's GitHub repository, the one
# its git origin names. Run it as `./deploy secrets [--dry-run]`.
#
# The deploy workflow of the template reads DEVBOX_GATE_PASSWORD,
# DEVBOX_ALERT_URL, DEVBOX_DEPLOY_SSH_KEY and TAILSCALE_AUTHKEY from there. A key
# of a block the operator added to .env.example is pushed too, for a workflow of
# their own.
#
# First it makes the environment allow the branch main and nothing else. A key
# the file leaves empty has its environment secret and any repository-level copy
# deleted, so a CI deploy never sends a value a laptop deploy has dropped: an
# alert URL the operator cleared came back with the next CI deploy, and the
# watchdog posted to it again. The alert URL is optional, and an empty one
# prints that alerts are off.
# --dry-run prints every API call and every secret name, and calls nothing.
#
# Every value is checked before the first one is sent, and a missing required
# value is refused by name, so a run never leaves the repository with half the
# set. A secret that reaches the runner empty fails inside ssh as "Permission
# denied (publickey)", which names authentication rather than the empty secret
# behind it.
#
# Each value goes on the stdin of `gh secret set`, never in an argument, because
# ps shows every argument to every account on the machine. `--body -` is not
# stdin: gh stores a literal `-`. Nothing printed here is a value.
#
# Exit: 0 every secret set and every stale copy gone (or, with --dry-run, every
# required value present), 1 gh failed, 2 a refusal before anything was sent.
set -euo pipefail

ROOT="$(dirname "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")")"

die() { local rc="$1"; shift; echo "infra/github-secrets.sh: $*" >&2; exit "$rc"; }

DRY_RUN=0
case "${1-}" in
  "") ;;
  --dry-run) DRY_RUN=1 ;;
  -h|--help) sed -n '2,17p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) die 2 "unknown argument '$1'. The one option is --dry-run." ;;
esac
[ "$#" -le 1 ] || die 2 "takes at most one argument, --dry-run"

# shellcheck source=client/libexec/devbox-config
source "$ROOT/client/libexec/devbox-config"
# shellcheck source=infra/read.sh
source "$ROOT/infra/read.sh"
infra_deploy_dir

# ── the repository ───────────────────────────────────────────────────────────
#
# The repository is the one the deployment directory pushes to, never a name
# written here: the tool knows nothing about who deploys it. git prints the URL
# of origin in one of three shapes, and each ends in <owner>/<repo>:
#   git@<host or ssh alias>:<owner>/<repo>.git
#   ssh://git@<host>/<owner>/<repo>.git
#   https://<host>/<owner>/<repo>.git
# gh resolves <owner>/<repo> against github.com, so an ssh alias for a second
# account still names the right repository.
# git's own message is dropped: the refusal names the cause and the fix.
url="$(git -C "$INFRA_DEPLOY_DIR" remote get-url origin 2>/dev/null)" \
  || die 2 "$INFRA_DEPLOY_DIR has no git remote origin. Push the deployment directory to a private GitHub repository first, then run this again."
path="${url%.git}"
path="${path%/}"
case "$path" in
  *://*) path="${path#*://}"; path="${path#*/}" ;;
  *:*) path="${path#*:}" ;;
  *) die 2 "the origin of $INFRA_DEPLOY_DIR is '$url', which names no GitHub repository" ;;
esac
[[ "$path" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] \
  || die 2 "the origin of $INFRA_DEPLOY_DIR is '$url', which does not end in <owner>/<repo>"
REPO="$path"

# ── the values ───────────────────────────────────────────────────────────────
#
# .env.production, through the reader infra/deploy uses, so CI deploys with the
# value a laptop deploy sends: the same quote rule, the same length rule, the
# same alert URL rule.
infra_env_read
infra_env_require_gate_password

NAMES=()
EMPTY=()
for name in "${INFRA_ENV_ORDER[@]}"; do
  if [ -n "${INFRA_ENV[$name]}" ]; then NAMES+=("$name"); else EMPTY+=("$name"); fi
done
# A key of the master that the file leaves out is empty too.
master_keys=""
[ ! -f "$INFRA_ENV_MASTER" ] || master_keys="$(sed -nE 's/^([A-Z_][A-Z0-9_]*)=.*/\1/p' "$INFRA_ENV_MASTER")"
for name in $INFRA_ENV_TOOL_KEYS $master_keys; do
  [ -z "${INFRA_ENV[$name]+x}" ] || continue
  case " ${EMPTY[*]-} " in *" $name "*) continue ;; esac
  EMPTY+=("$name")
done

# The deploy workflow cannot reach a host without the key. Caught here, rather
# than on the runner mid-deploy. The decoded key stays in a variable of this
# shell and is dropped at once. base64's own error is dropped because the
# refusal below names the cause.
deploy_key="${INFRA_ENV[DEVBOX_DEPLOY_SSH_KEY]-}"
[ -n "$deploy_key" ] \
  || die 2 "$INFRA_ENV_FILE sets no DEVBOX_DEPLOY_SSH_KEY, and the deploy workflow reaches no host without it. Write it as: base64 -w0 <the deploy private key>"
decoded="$(printf '%s' "$deploy_key" | base64 -d 2>/dev/null)" || decoded=""
[[ "$decoded" == "-----BEGIN OPENSSH PRIVATE KEY-----"$'\n'* ]] || # publish-audit: allow (the header the check compares, not a key)
  die 2 "DEVBOX_DEPLOY_SSH_KEY in $INFRA_ENV_FILE does not decode to an OpenSSH private key. Write it as: base64 -w0 <the deploy private key>"
unset -v decoded deploy_key

# Under --dry-run every call below prints its method and path on fd 3, and gh
# never runs. fd 3 is stdout, so a line printed inside a $( ) still reaches it.
exec 3>&1
if [ "$DRY_RUN" = 0 ]; then
  command -v gh >/dev/null 2>&1 || die 2 "gh is not installed"
fi

# api NOTE METHOD PATH [gh api option...]
api() {
  local note="$1" method="$2" path="$3"
  shift 3
  if [ "$DRY_RUN" = 1 ]; then
    echo "would call $method $path${note:+ ($note)}" >&3
    return 0
  fi
  gh api --method "$method" "$path" "$@"
}

# ── the production environment ───────────────────────────────────────────────
# Repository secrets reach every workflow run on every branch. The deploy job's
# `if:` on github.ref lives in the workflow file, so a branch that edits the file
# drops it and reads every secret. An environment secret reaches only a job that
# names the environment, and GitHub refuses that job unless its ref matches one
# of the environment's deployment branch policies, a rule held in the
# repository settings that no branch can edit.
#
# REST shapes, from docs.github.com:
#   PUT  /repos/{owner}/{repo}/environments/{environment_name}
#        "Create or update an environment" (rest/deployments/environments).
#        deployment_branch_policy {protected_branches, custom_branch_policies}
#        takes two opposite booleans; equal ones answer 422. The page does not
#        say whether a PUT without reviewers or wait_timer keeps ones set in the
#        settings page, and this body sets neither.
#   GET  .../environments/{environment_name}/deployment-branch-policies
#        answers {total_count, branch_policies: [{id, node_id, name, type}]},
#        type branch or tag, 30 to a page (rest/deployments/branch-policies).
#   POST .../environments/{environment_name}/deployment-branch-policies
#        body {name, type}. It answers 404 while custom_branch_policies is
#        false, which is why the PUT runs first, and 303 for a name that exists,
#        which is why the list runs first.
ENVIRONMENT=production
ENV_PATH="repos/$REPO/environments/$ENVIRONMENT"
POLICIES_PATH="$ENV_PATH/deployment-branch-policies"

api "protected_branches false, custom_branch_policies true" PUT "$ENV_PATH" --input - >/dev/null <<'JSON' \
  || die 1 "gh api PUT $ENV_PATH failed (its message is above). No secret was sent."
{"deployment_branch_policy": {"protected_branches": false, "custom_branch_policies": true}}
JSON
[ "$DRY_RUN" = 1 ] || echo "the $ENVIRONMENT environment exists on $REPO, with custom deployment branch policies"

have="$(api "" GET "$POLICIES_PATH" --paginate --jq '.branch_policies[] | .type + " " + .name')" \
  || die 1 "gh api GET $POLICIES_PATH failed (its message is above). No secret was sent."
if grep -qxF -- "branch main" <<<"$have"; then
  echo "the $ENVIRONMENT environment already allows the branch main"
else
  api "name main, type branch, unless it exists" POST "$POLICIES_PATH" -f "name=main" -f "type=branch" >/dev/null \
    || die 1 "gh api POST $POLICIES_PATH for the branch main failed (its message is above). No secret was sent."
  [ "$DRY_RUN" = 1 ] || echo "the $ENVIRONMENT environment now allows the branch main"
fi
# The environment allows the branch main alone, so a tag policy an earlier setup
# left is deleted. No ruleset here protects a tag, and GitHub offers rulesets on
# a private repository only on a paid plan, so any writer could create a tag on
# an unreviewed commit whose own deploy.yml drops every guard, and a tag policy
# would hand that job the secrets. A security review refused an earlier fallback
# that kept the tag policy with only a warning. A release deploys by a dispatch
# of deploy.yml from main, or by a push to main.
tag_ids="$(api "" GET "$POLICIES_PATH" --paginate --jq '.branch_policies[] | select(.type == "tag") | .id')" \
  || die 1 "gh api GET $POLICIES_PATH failed (its message is above). No secret was sent."
for tag_id in $tag_ids; do
  [[ "$tag_id" =~ ^[0-9]+$ ]] || die 1 "gh api GET $POLICIES_PATH gave a tag policy the id '$tag_id', which is not a number. No secret was sent."
  api "the tag policy (id $tag_id), because no ruleset protects a tag" DELETE "$POLICIES_PATH/$tag_id" >/dev/null \
    || die 1 "gh api DELETE $POLICIES_PATH/$tag_id failed (its message is above). No secret was sent."
  [ "$DRY_RUN" = 1 ] || echo "the $ENVIRONMENT environment no longer allows a tag (policy $tag_id deleted): no ruleset protects tags, so a pushed tag deploys nothing" >&2
done

# ── the secrets, on the environment ──────────────────────────────────────────
for name in ${NAMES[@]+"${NAMES[@]}"}; do
  if [ "$DRY_RUN" = 1 ]; then
    echo "would set $name on environment $ENVIRONMENT of $REPO: gh secret set $name --env $ENVIRONMENT --repo $REPO calls GET $ENV_PATH/secrets/public-key and PUT $ENV_PATH/secrets/$name"
    continue
  fi
  # printf is a builtin: the value reaches the pipe and never an argv.
  printf '%s' "${INFRA_ENV[$name]}" | gh secret set "$name" --env "$ENVIRONMENT" --repo "$REPO" \
    || die 1 "gh secret set $name --env $ENVIRONMENT failed on $REPO (its message is above)"
  echo "set $name on environment $ENVIRONMENT of $REPO"
done

# delete_secret LABEL GH-OPTIONS... : one delete, where a 404 means there was
# none. Every other failure stops the run.
delete_secret() {
  local label="$1" name="$2" err
  shift 2
  if [ "$DRY_RUN" = 1 ]; then
    echo "would delete the $label $name on $REPO: gh secret delete $name $*, and a 404 means there is none"
    return 0
  fi
  if err="$(gh secret delete "$name" "$@" 2>&1 >/dev/null)"; then
    echo "deleted the $label $name on $REPO"
  elif [[ "$err" == *"HTTP 404"* ]]; then
    echo "no $label $name on $REPO"
  else
    printf '%s\n' "$err" >&2
    die 1 "gh secret delete $name failed on $REPO (its message is above)"
  fi
}

# ── the stale copies, deleted ────────────────────────────────────────────────
# A key with no value leaves the environment, so CI deploys what a laptop
# deploys. A repository secret of a pushed name stays readable by every branch,
# and a job with the environment would still see the environment's value first,
# so a leftover copy is never noticed. A repository secret of an empty name is
# worse: with the environment secret gone, the job reads the repository copy,
# and a cleared alert URL comes back from there. Deleted only after every
# environment secret is set, so a failed run never leaves the deploy job with
# neither.
for name in ${EMPTY[@]+"${EMPTY[@]}"}; do
  delete_secret "$ENVIRONMENT environment secret" "$name" --env "$ENVIRONMENT" --repo "$REPO"
done
for name in ${NAMES[@]+"${NAMES[@]}"} ${EMPTY[@]+"${EMPTY[@]}"}; do
  delete_secret "repository-level secret" "$name" --repo "$REPO"
done
# Alerts are optional, and an empty URL means no alerts on every host. That is
# never a silent skip: this line says so, and infra/deploy says it for each host.
case " ${EMPTY[*]-} " in
  *" DEVBOX_ALERT_URL "*)
    echo "alerts are off: $INFRA_ENV_FILE sets no DEVBOX_ALERT_URL, so a CI deploy writes an empty one and infra/deploy removes /etc/devbox/alert-url on each host" ;;
esac

if [ "$DRY_RUN" = 1 ]; then
  echo "dry run: nothing was sent"
fi
