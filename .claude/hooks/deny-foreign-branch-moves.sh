#!/usr/bin/env bash
# Refuses a command that moves a branch ANOTHER checkout has checked out, and points at the one
# that does it properly: `git -C <that checkout> merge --ff-only <your branch>`.
set -uo pipefail

payload=$(cat)

deny() {
  printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"%s"}}\n' "$1"
  exit 0
}

command -v jq >/dev/null 2>&1 || exit 0
[[ $(printf '%s' "$payload" | jq -r '.tool_name // ""') == "Bash" ]] || exit 0
text=$(printf '%s' "$payload" | jq -r '.tool_input.command // ""')

# The forms that move a ref alone. devbox has no push-to-checkout hook, so a push into this
# repository has no safe form here. The push is matched by its `.` remote rather than by
# position: `--force` slipped through a pattern that wanted `push` and `.` adjacent.
moves_a_ref=0
[[ $text =~ git[[:space:]]+update-ref ]] && moves_a_ref=1
[[ $text =~ git[[:space:]]+branch[[:space:]]+(-f|-M|--force) ]] && moves_a_ref=1
[[ $text =~ git[[:space:]]+push ]] && [[ $text =~ [[:space:]]\.([[:space:]]|$) ]] && moves_a_ref=1
[[ $moves_a_ref == 1 ]] || exit 0

# Which branches are checked out somewhere OTHER than here, as `git worktree list` reports them.
here=$(git rev-parse --show-toplevel 2>/dev/null) || exit 0
elsewhere=$(git worktree list --porcelain 2>/dev/null |
  awk -v here="$here" '/^worktree /{w=substr($0,10)} /^branch /{sub("refs/heads/","",$2); if (w != here) print $2}')
[[ -n $elsewhere ]] || exit 0

while read -r branch; do
  [[ -n $branch ]] || continue
  if [[ $text =~ (^|[^A-Za-z0-9._/-])(refs/heads/)?"$branch"([^A-Za-z0-9._/-]|$) ]]; then
    deny "$branch is checked out in another worktree, and this form moves the ref ALONE: that checkout keeps its old index and files, its git status then shows the move INVERTED, and a peer committing there reverts the work. Land with /land instead. Its single call is 'git -C <the checkout holding $branch> merge --ff-only <your branch>', run after you merge $branch into your branch and the gate is green. It writes that checkout's ref, index and files in one operation, and it refuses by naming a dirty file rather than touching it. A peer's file in the way means wait, never restore it."
  fi
done <<<"$elsewhere"

exit 0
