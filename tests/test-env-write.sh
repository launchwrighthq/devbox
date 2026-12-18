#!/bin/bash
# client/libexec/devbox-env-write: the writer `devbox rent` and infra/devbox-env
# share. It adds and removes the lines of one target in a .devbox.env, keeps
# every other line in its place, proves the new file with the client's own
# loader before the rename, and never prints a value.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
REPO="$(cd .. && pwd)"
# shellcheck source=client/libexec/devbox-config
source "$REPO/client/libexec/devbox-config"
# shellcheck source=client/libexec/devbox-env-write
source "$REPO/client/libexec/devbox-env-write"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

F="$TMP/.devbox.env"
PWF="$TMP/pw"
# A password with a quote at each end, a dollar, a backquote and a space: the
# parser strips one pair of outer quotes, so the writer must quote it again.
# shellcheck disable=SC2016  # the dollar and backquote are data under test
VMPW="'vm \$pw\`x NeverPrinted'"
printf '%s\n' "$VMPW" >"$PWF"
out=""; rc=0
call() { rc=0; out="$("$@" 2>&1)" || rc=$?; }
# The client's loader, in a subshell, prints KEY=value for the keys asked.
reads() {
  ( devbox_env_load "$F" >/dev/null 2>&1 || exit 2
    for k in "$@"; do printf '%s=%s\n' "$k" "${!k-}"; done )
}
no_temp() { [ -z "$(find "$TMP" -maxdepth 1 -name '.devbox.env.*')" ]; }

# ── a new file ───────────────────────────────────────────────────────────────
call devbox_env_set_target "$F" do1 203.0.113.7 "$GATE_STUB_PIN" "$PWF"
assert_eq 0 "$rc" "a target is written into a file that does not exist"
assert_eq "600" "$(stat -c %a "$F")" "at mode 0600"
assert_eq "# Targets
DEVBOX_TARGETS=do1
DEVBOX_TARGET_DO1=203.0.113.7
DEVBOX_TARGET_DO1_HOSTKEY=$GATE_STUB_PIN
DEVBOX_TARGET_DO1_PASSWORD='$VMPW'" "$(cat "$F")" "as one Targets block"
assert_eq "DEVBOX_TARGET_DO1_PASSWORD=$VMPW" "$(reads DEVBOX_TARGET_DO1_PASSWORD)" \
  "the client reads the password back exactly, quotes, dollar and backquote included"
assert_eq "" "$out" "and nothing is printed"
assert_ok "no temporary file is left" no_temp

# ── an existing file keeps every other line in its place ─────────────────────
cat >"$F" <<EOF
# Targets
DEVBOX_TARGETS=lan1
DEVBOX_TARGET_LAN1=192.0.2.10
DEVBOX_TARGET_LAN1_HOSTKEY=$GATE_STUB_PIN
DEVBOX_GATE_PASSWORD=fleet-NeverPrinted

# Rented
DIGITALOCEAN_TOKEN=token-NeverPrinted

# Queue
DEVBOX_MAX_QUEUE_WAIT=600
EOF
call devbox_env_set_target "$F" do1 203.0.113.7 "$GATE_STUB_OTHER_PIN" "$PWF"
assert_eq 0 "$rc" "a target is added to a file with a deployed target"
assert_eq "# Targets
DEVBOX_TARGETS=lan1,do1
DEVBOX_TARGET_LAN1=192.0.2.10
DEVBOX_TARGET_LAN1_HOSTKEY=$GATE_STUB_PIN
DEVBOX_TARGET_DO1=203.0.113.7
DEVBOX_TARGET_DO1_HOSTKEY=$GATE_STUB_OTHER_PIN
DEVBOX_TARGET_DO1_PASSWORD='$VMPW'
DEVBOX_GATE_PASSWORD=fleet-NeverPrinted

# Rented
DIGITALOCEAN_TOKEN=token-NeverPrinted

# Queue
DEVBOX_MAX_QUEUE_WAIT=600" "$(cat "$F")" \
  "the name goes at the end of DEVBOX_TARGETS, the keys after the last target line, the rest stays"
assert_eq "" "$out" "and nothing is printed"
printf 'new\n' >"$PWF"
call devbox_env_set_target "$F" do1 203.0.113.7 "$GATE_STUB_PIN" "$PWF"
assert_eq 0 "$rc" "a target written again at its address is replaced"
assert_eq "DEVBOX_TARGETS=lan1,do1
DEVBOX_TARGET_DO1=203.0.113.7
DEVBOX_TARGET_DO1_HOSTKEY=$GATE_STUB_PIN
DEVBOX_TARGET_DO1_PASSWORD=new" "$(reads DEVBOX_TARGETS DEVBOX_TARGET_DO1 DEVBOX_TARGET_DO1_HOSTKEY DEVBOX_TARGET_DO1_PASSWORD)" \
  "in place, with no second name in DEVBOX_TARGETS"
assert_eq 1 "$(grep -c '^DEVBOX_TARGET_DO1=' "$F")" "and one address line"
assert_eq 14 "$(wc -l <"$F")" "and the file keeps its length"

# ── one name, two VMs ────────────────────────────────────────────────────────
# Project A rents do1 with --into project B while B rents its own do1. The
# second writer of B's file must not replace the first one's lines, and a drop
# for one VM must not remove the other's.
before="$(cat "$F")"
printf 'other-NeverPrinted\n' >"$TMP/pw-other"
call devbox_env_set_target "$F" do1 203.0.113.8 "$GATE_STUB_OTHER_PIN" "$TMP/pw-other"
assert_eq 3 "$rc" "a name the file holds at another address is refused with 3"
assert_eq "$before" "$(cat "$F")" "and the first VM's lines stay as they were"
assert_ok "and the refusal names the file" contains "$F already holds the target do1 at another address" "$out"
assert_fail "and prints no password" contains "NeverPrinted" "$out"
call devbox_env_drop_target "$F" --address 203.0.113.8 do1
assert_eq 3 "$rc" "a drop for the VM at another address is refused with 3"
assert_eq "$before" "$(cat "$F")" "and the lines of the VM the file names stay"
call devbox_env_drop_target "$F" --address 203.0.113.8 do1 lan1
assert_eq 2 "$rc" "--address names one target"
call devbox_env_drop_target "$F" --address 203.0.113.7 do1
assert_eq 0 "$rc" "a drop at the file's own address removes the lines"
assert_eq "DEVBOX_TARGETS=lan1
DEVBOX_TARGET_DO1=" "$(reads DEVBOX_TARGETS DEVBOX_TARGET_DO1)" "of that VM alone"
call devbox_env_set_target "$F" do1 203.0.113.8 "$GATE_STUB_OTHER_PIN" "$TMP/pw-other"
assert_eq 0 "$rc" "and the name is free for the other VM"
assert_eq "DEVBOX_TARGET_DO1=203.0.113.8" "$(reads DEVBOX_TARGET_DO1)" "at its own address"

# ── a file with no target line gets a Targets block on top ───────────────────
printf '# Rented\nHCLOUD_TOKEN=token-NeverPrinted\n' >"$F"
call devbox_env_set_target "$F" hz1 203.0.113.9 "$GATE_STUB_PIN" "$PWF"
assert_eq 0 "$rc" "a target is added to a file with no target"
assert_eq "# Targets
DEVBOX_TARGETS=hz1
DEVBOX_TARGET_HZ1=203.0.113.9
DEVBOX_TARGET_HZ1_HOSTKEY=$GATE_STUB_PIN
DEVBOX_TARGET_HZ1_PASSWORD=new

# Rented
HCLOUD_TOKEN=token-NeverPrinted" "$(cat "$F")" "in a new block, one blank line above the old one"

# ── refusals leave the file whole ────────────────────────────────────────────
printf '# Targets\nDEVBOX_RENT=hetzner\n' >"$F"
before="$(cat "$F")"
call devbox_env_set_target "$F" hz1 203.0.113.9 "$GATE_STUB_PIN" "$PWF"
assert_eq 2 "$rc" "a file the client's loader refuses returns 2"
assert_eq "$before" "$(cat "$F")" "and the old file stays whole"
assert_ok "and the loader names the reason" contains "DEVBOX_RENT is no longer read" "$out"
assert_ok "and no temporary file is left" no_temp
printf '# none\n' >"$F"
before="$(cat "$F")"
for bad in 'Do1' 'do-1' '' 'do1,lan1'; do
  call devbox_env_set_target "$F" "$bad" 203.0.113.9 "$GATE_STUB_PIN" "$PWF"
  assert_eq 2 "$rc" "the target name '$bad' is refused"
done
call devbox_env_set_target "$F" runpod 203.0.113.9 "$GATE_STUB_PIN" "$PWF"
assert_eq 2 "$rc" "a target named like a provider is refused by the loader"
call devbox_env_set_target "$F" do1 203.0.113.9 'SHA256:short' "$PWF"
assert_eq 2 "$rc" "a pin that is no fingerprint is refused"
call devbox_env_set_target "$F" do1 '203.0.113.9 x' "$GATE_STUB_PIN" "$PWF"
assert_eq 2 "$rc" "an address with a space is refused"
printf 'one\ntwo\n' >"$TMP/pw2"
call devbox_env_set_target "$F" do1 203.0.113.9 "$GATE_STUB_PIN" "$TMP/pw2"
assert_eq 2 "$rc" "a password file of two lines is refused"
assert_fail "and its text is not printed" contains "two" "$out"
: >"$TMP/pw3"
call devbox_env_set_target "$F" do1 203.0.113.9 "$GATE_STUB_PIN" "$TMP/pw3"
assert_eq 2 "$rc" "an empty password file is refused"
call devbox_env_set_target "$F" do1 203.0.113.9 "$GATE_STUB_PIN" "$TMP/missing"
assert_eq 2 "$rc" "a missing password file is refused"
assert_eq "$before" "$(cat "$F")" "and none of these changed the file"
ln -s "$F" "$TMP/link.env"
call devbox_env_set_target "$TMP/link.env" do1 203.0.113.9 "$GATE_STUB_PIN" "$PWF"
assert_eq 2 "$rc" "a symlinked file is refused by set"
call devbox_env_drop_target "$TMP/link.env" do1
assert_eq 2 "$rc" "and by drop"
assert_ok "and the link stays a link" test -L "$TMP/link.env"

# ── drop ─────────────────────────────────────────────────────────────────────
printf 'fleet\n' >"$TMP/fleet"
cat >"$F" <<EOF
# Targets
DEVBOX_TARGETS=lan1
DEVBOX_TARGET_LAN1=192.0.2.10
DEVBOX_TARGET_LAN1_HOSTKEY=$GATE_STUB_PIN
DEVBOX_GATE_PASSWORD=fleet-NeverPrinted

# Queue
DEVBOX_MAX_QUEUE_WAIT=600
EOF
start="$(cat "$F")"
printf 'pw-one\n' >"$PWF"
devbox_env_set_target "$F" do1 203.0.113.7 "$GATE_STUB_PIN" "$PWF"
devbox_env_set_target "$F" do2 203.0.113.8 "$GATE_STUB_OTHER_PIN" "$PWF"
assert_eq "DEVBOX_TARGETS=lan1,do1,do2" "$(reads DEVBOX_TARGETS)" "two VMs are added after the deployed target"
call devbox_env_drop_target "$F" do1 do2
assert_eq 0 "$rc" "both are dropped in one call"
assert_eq "$start" "$(cat "$F")" "and the file is as it was before them"
assert_eq "" "$out" "and nothing is printed"
before="$(cat "$F")"
call devbox_env_drop_target "$F" nosuch
assert_eq 0 "$rc" "a name the file does not hold changes nothing"
assert_eq "$before" "$(cat "$F")" "and the file is the same"
call devbox_env_drop_target "$TMP/none.env" do1
assert_eq 0 "$rc" "a file that does not exist has nothing to drop"
assert_fail "and is not created" test -e "$TMP/none.env"

# The last target goes with its DEVBOX_TARGETS line and its empty block.
printf '# Rented\nHCLOUD_TOKEN=t\n' >"$F"
devbox_env_set_target "$F" hz1 203.0.113.9 "$GATE_STUB_PIN" "$PWF"
call devbox_env_drop_target "$F" hz1
assert_eq 0 "$rc" "the only target is dropped"
assert_eq $'# Rented\nHCLOUD_TOKEN=t' "$(cat "$F")" "with DEVBOX_TARGETS and the Targets block"
printf '# Queue\nDEVBOX_MAX_QUEUE_WAIT=600\n' >"$F"
devbox_env_set_target "$F" hz1 203.0.113.9 "$GATE_STUB_PIN" "$PWF"
printf '\n# Rented\nHCLOUD_TOKEN=t\n' >>"$F"
devbox_env_drop_target "$F" hz1
assert_eq $'# Queue\nDEVBOX_MAX_QUEUE_WAIT=600\n\n# Rented\nHCLOUD_TOKEN=t' "$(cat "$F")" \
  "the blocks around a dropped Targets block stay one blank line apart"
: >"$TMP/only"
devbox_env_set_target "$TMP/only" hz1 203.0.113.9 "$GATE_STUB_PIN" "$PWF"
devbox_env_drop_target "$TMP/only" hz1
assert_eq "" "$(cat "$TMP/only")" "a file of one target is empty after the drop"
assert_eq "600" "$(stat -c %a "$TMP/only")" "and stays at mode 0600"

# A drop the loader refuses leaves the file whole.
cat >"$F" <<EOF
DEVBOX_TARGETS=lan1,do1
DEVBOX_TARGET_LAN1=192.0.2.10
DEVBOX_TARGET_LAN1_HOSTKEY=$GATE_STUB_PIN
DEVBOX_TARGET_DO1=203.0.113.7
DEVBOX_TARGET_DO1_HOSTKEY=$GATE_STUB_PIN
DEVBOX_TARGET_DO1_PASSWORD=pw-one
EOF
before="$(cat "$F")"
call devbox_env_drop_target "$F" do1
assert_eq 2 "$rc" "a drop that leaves a deployed target with no password is refused with 2"
assert_eq "$before" "$(cat "$F")" "and the file stays whole"
assert_fail "and no password is printed" contains "pw-one" "$out"

# ── the ignore rule ──────────────────────────────────────────────────────────
# A .devbox.env holds gate passwords, so a checkout whose git would commit it
# is refused before any writer runs.
G="$TMP/checkout"
mkdir -p "$G"
git -C "$G" init -q >/dev/null 2>&1
call devbox_env_ignored "$G"
assert_eq 2 "$rc" "a checkout whose git does not ignore .devbox.env is refused with 2"
assert_ok "and the line names the file and the repair" \
  contains "does not ignore $G/.devbox.env, so the gate password would be committed. Add .devbox.env to its .gitignore first." "$out"
printf '.devbox.env\n' >"$G/.gitignore"
call devbox_env_ignored "$G"
assert_eq 0 "$rc" "a checkout that ignores it passes"
mkdir -p "$TMP/plain"
call devbox_env_ignored "$TMP/plain"
assert_eq 3 "$rc" "a directory outside git is 3, for the caller to decide"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
