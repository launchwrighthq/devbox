#!/bin/bash
# The kernel forward: ensure-workspace's nftables table in the workspace's own
# network namespace, which takes a connect to 127.0.0.1:<port> straight to the
# service container, with the socat forwarders kept as the fallback.
#
# MEASURED through socat, a Postgres round trip cost about 1.6 times the direct
# path on a host with dedicated cores and about 2 times on hosts with shared
# virtual CPUs. The forward removes that process from the path. Every miss
# must leave the workspace exactly as socat served it before, because a gate
# that cannot reach its database fails every test it runs.
#
# Hermetic. docker, nsenter, nft and sysctl are stubs first on PATH, and each
# records its argv, and nft its stdin, in one call log, so the order of the
# table and the sysctl can be read. The runner is driven as a copy with its
# absolute host paths moved into one mktemp -d, on
# tests/test-workspace-memory.sh's rule, /proc/<pid>/ns/net included.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
LOOPBACK_NET=127.0.0.0/8  # publish-audit: allow (the loopback network, not a host)
REPO="$(cd .. && pwd)"

TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/fwd" "$TMP/locks" "$TMP/nft"
contains() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }

FAKE="$TMP/fake"
mkdir -p "$FAKE/server/bin" "$FAKE/lib"
cp "$REPO/lib/devbox-lib.sh" "$FAKE/lib/devbox-lib.sh"
CONFIG="$TMP/etc-config"
: >"$CONFIG"
sed -e "s#/etc/devbox/config#$CONFIG#g" -e "s#/run/devbox-locks#$TMP/locks#g" \
  -e "s#readlink \"/proc/#readlink \"$TMP/proc/#g" -e "s#readlink /proc/1/#readlink $TMP/proc/1/#g" \
  "$REPO/server/bin/devbox-runner" >"$FAKE/server/bin/devbox-runner"
RUNNER="$FAKE/server/bin/devbox-runner"
assert_fail "the copy under test reads no real /etc/devbox/config" grep -q "/etc/devbox/config" "$RUNNER"
assert_ok "and reads the workspace's network namespace from the fixture" \
  grep -q "readlink \"$TMP/proc/\$ws_pid/ns/net\"" "$RUNNER"
assert_ok "and the host's as well" grep -q "readlink $TMP/proc/1/ns/net" "$RUNNER"

# Two namespaces: pid 4242 is the workspace's, pid 1 the host's.
mkdir -p "$TMP/proc/4242/ns" "$TMP/proc/1/ns"
ln -s 'net:[4026532001]' "$TMP/proc/4242/ns/net"
ln -s 'net:[4026531840]' "$TMP/proc/1/ns/net"

SLUG="laptop-app-main-a1b2c3"
WS="ws-$SLUG"
MACHINE_ID="0123456789abcdef0123456789abcdef"
CALLS="$TMP/calls.log"
export CALLS WS

# The fake docker answers from FAKE_* variables:
#   FAKE_PID         the workspace's pid in the forward's one inspect
#   FAKE_PG_IP       devbox-postgres's address on the devbox network, empty for none
#   FAKE_MQ_IP       devbox-rabbitmq's address, empty when the broker does not exist
#   FAKE_CONNECT_RC  the exit of the verification connect inside the workspace
# The workspace exists and root owns its /etc/passwd, so ensure-workspace
# keeps it and creates nothing. Every pgrep fails, so every socat forwarder is
# started, and the log shows them kept.
cat >"$TMP/bin/docker" <<'STUB'
#!/bin/bash
printf 'docker %s\n' "$*" >>"$CALLS"
case "$*" in
  "exec -i "*) cat >/dev/null; exit 0 ;;
  "inspect -f {{.Name}} {{.State.Pid}} "*)
    printf '/%s %s 192.0.2.30\n' "$WS" "${FAKE_PID-4242}"
    rc=0
    if [ -n "${FAKE_PG_IP-}" ]; then printf '/devbox-postgres 11 %s\n' "$FAKE_PG_IP"; else rc=1; fi
    if [ -n "${FAKE_MQ_IP-}" ]; then printf '/devbox-rabbitmq 12 %s\n' "$FAKE_MQ_IP"; else rc=1; fi
    exit "$rc" ;;
  "inspect "*) exit 0 ;;
  "exec $WS timeout 5 bash -c "*)
    [ "${FAKE_CONNECT_RC:-0}" = 0 ] && : >"$CALLS.connected"
    exit "${FAKE_CONNECT_RC:-0}" ;;
  "exec $WS cat /home/dev/.devbox-pgpassword") printf 'fixturepw\n'; exit 0 ;;
  "exec $WS stat -c %u /etc/passwd") printf '0\n'; exit 0 ;;
  "exec $WS sh -c command -v redis-server") exit 1 ;;
  "exec "*" pgrep "*) exit 1 ;;
esac
exit 0
STUB

# nsenter checks its words and runs the rest, so sysctl and nft below are
# reached through it, as on a host.
cat >"$TMP/fwd/nsenter" <<'STUB'
#!/bin/bash
printf 'nsenter %s\n' "$*" >>"$CALLS"
[ "$1 $3" = "-t -n" ] || { echo "nsenter stub: unexpected words: $*" >&2; exit 64; }
shift 3
exec "$@"
STUB

# nft: a script on stdin is kept whole as $TMP/nft/<n>.in. FAKE_NFT_RC is the
# exit of a script that writes the nat rules, so a refused install still lets
# the delete of the teardown through. `list chain` prints the output chain
# with FAKE_COUNT as the 5435 rule's counter, or 1 once a connect happened.
cat >"$TMP/fwd/nft" <<'STUB'
#!/bin/bash
case "$*" in
  "-f -")
    n=$(( $(find "$NFT_DIR" -name '*.in' | wc -l) + 1 ))
    cat >"$NFT_DIR/$n.in"
    printf 'nft -f - (%s)\n' "$n" >>"$CALLS"
    if grep -q 'chain output' "$NFT_DIR/$n.in"; then exit "${FAKE_NFT_RC:-0}"; fi
    exit 0 ;;
  "list chain ip devbox_forward output")
    printf 'nft %s\n' "$*" >>"$CALLS"
    count="${FAKE_COUNT-}"
    [ -n "$count" ] || { [ -e "$CALLS.connected" ] && count=1 || count=0; }
    printf 'table ip devbox_forward {\n\tchain output {\n\t\ttype nat hook output priority dstnat; policy accept;\n'
    printf '\t\tip daddr 127.0.0.1 tcp dport 5435 counter packets %s bytes 60 dnat to 192.0.2.10:5432\n' "$count"
    printf '\t}\n}\n'
    exit 0 ;;
esac
printf 'nft %s\n' "$*" >>"$CALLS"
exit 0
STUB

# sysctl: FAKE_SYSCTL_ON_RC is the exit of the write of 1, FAKE_SYSCTL_OFF_RC
# the exit of the write of 0.
cat >"$TMP/fwd/sysctl" <<'STUB'
#!/bin/bash
printf 'sysctl %s\n' "$*" >>"$CALLS"
case "$*" in
  *route_localnet=1*) exit "${FAKE_SYSCTL_ON_RC:-0}" ;;
  *route_localnet=0*) exit "${FAKE_SYSCTL_OFF_RC:-0}" ;;
esac
exit 0
STUB
chmod +x "$TMP/bin/docker" "$TMP/fwd/nsenter" "$TMP/fwd/nft" "$TMP/fwd/sysctl"

# A PATH with neither nft nor nsenter, for the hosts that lack one: this
# machine's own directories, mirrored without those two names.
mkdir -p "$TMP/sys"
for d in /usr/local/bin /usr/bin /bin /usr/sbin /sbin; do
  [ -d "$d" ] || continue
  for f in "$d"/*; do
    b="${f##*/}"
    case "$b" in nft|nsenter) continue ;; esac
    [ -e "$TMP/sys/$b" ] || ln -s "$f" "$TMP/sys/$b"
  done
done
assert_fail "the mirrored PATH holds no nft" test -e "$TMP/sys/nft"
assert_fail "and no nsenter" test -e "$TMP/sys/nsenter"

run_out=""; run_err=""; run_rc=0
# run_with_path <PATH>: one ensure-workspace. run_runner: with every stub.
run_with_path() {
  : >"$CALLS"; rm -f "$CALLS.connected" "$TMP"/nft/*.in
  run_out="$(env PATH="$1" NFT_DIR="$TMP/nft" bash "$RUNNER" ensure-workspace "$SLUG" "$MACHINE_ID" 2>"$TMP/run.err")"
  run_rc=$?
  run_err="$(cat "$TMP/run.err")"
  return 0
}
run_runner() { run_with_path "$TMP/bin:$TMP/fwd:$TMP/sys"; }
nft_in() { cat "$TMP/nft/$1.in" 2>/dev/null; }
called() { grep -qF -- "$1" "$CALLS"; }
line_of() { grep -nF -- "$1" "$CALLS" | head -1 | cut -d: -f1; }
warned() { printf '%s\n' "$run_err" | grep -q "^devbox-runner: warning: $WS keeps its socat forwarders, with no kernel forward: .*$1"; }
# grep -c prints 0 and exits 1 when no line matches, and 0 is the answer.
warnings() { printf '%s\n' "$run_err" | grep -c 'keeps its socat forwarders' || :; }
dsn_only() { [ "$(printf '%s\n' "$run_out" | wc -l | tr -d ' ')" = 1 ] && contains postgresql "$run_out"; }
socat_kept() {
  called "docker exec -d $WS socat TCP-LISTEN:5435,fork,reuseaddr,bind=127.0.0.1 TCP:devbox-postgres:5432" \
    && called "docker exec -d $WS socat TCP-LISTEN:5672,fork,reuseaddr,bind=127.0.0.1 TCP:devbox-rabbitmq:5672"
}
# The sysctl back to 0, and the last script nft read deletes the table.
torn_down() {
  local n
  n="$(find "$TMP/nft" -name '*.in' | wc -l | tr -d ' ')"
  called "nsenter -t 4242 -n sysctl -q -w net.ipv4.conf.all.route_localnet=0 net.ipv4.conf.lo.route_localnet=0" \
    && [ "$(nft_in "$n")" = "$(printf 'table ip devbox_forward\ndelete table ip devbox_forward')" ]
}

# ═══ the rule text, for each service ═════════════════════════════════════════
FAKE_PG_IP=192.0.2.10 FAKE_MQ_IP=192.0.2.11 run_runner
T="$(nft_in 1)"
assert_eq "0" "$run_rc" "ensure-workspace completes with the forward in place"
assert_ok "stdout still carries the DSN alone" dsn_only
assert_eq "" "$run_err" "and nothing is said on stderr"
assert_ok "the table is written through the workspace's namespace" called "nsenter -t 4242 -n nft -f -"
assert_eq "table ip devbox_forward" "$(sed -n 1p <<<"$T")" "the script opens by making sure the table exists"
assert_eq "delete table ip devbox_forward" "$(sed -n 2p <<<"$T")" "then deletes it, so a second run replaces it"
assert_ok "Postgres: 127.0.0.1:5435 goes to devbox-postgres:5432" \
  grep -qxF $'\t\tip daddr 127.0.0.1 tcp dport 5435 counter dnat to 192.0.2.10:5432' <<<"$T"
assert_ok "AMQP: 127.0.0.1:5672 goes to devbox-rabbitmq:5672" \
  grep -qxF $'\t\tip daddr 127.0.0.1 tcp dport 5672 counter dnat to 192.0.2.11:5672' <<<"$T"
assert_ok "the management API: 127.0.0.1:15672 goes to devbox-rabbitmq:15672" \
  grep -qxF $'\t\tip daddr 127.0.0.1 tcp dport 15672 counter dnat to 192.0.2.11:15672' <<<"$T"
assert_ok "in a nat output chain" grep -qF 'type nat hook output priority dstnat; policy accept;' <<<"$T"
assert_ok "replies come back through one masquerade towards both service addresses" \
  grep -qxF $'\t\tip saddr 127.0.0.1 ip daddr { 192.0.2.10, 192.0.2.11 } masquerade' <<<"$T"
assert_ok "in a nat postrouting chain" grep -qF 'type nat hook postrouting priority srcnat; policy accept;' <<<"$T"
# route_localnet makes eth0 accept a packet for the loopback range 127/8. MEASURED on a host:
# without this chain a peer container on the devbox network read a listener a
# workspace had bound to 127.0.0.1.
assert_ok "a packet for the loopback that arrives on any other interface is dropped" \
  grep -qxF $'\t\tiifname != "lo" ip daddr '"$LOOPBACK_NET"' counter drop' <<<"$T"
assert_ok "at priority raw, before conntrack undoes a masquerade" \
  grep -qF 'type filter hook prerouting priority raw; policy accept;' <<<"$T"
assert_eq "3 3" "$(grep -c 'table ' <<<"$T") $(grep -c 'table ip devbox_forward' <<<"$T")" "the script names no table but devbox's own"
assert_fail "and flushes nothing: the namespace holds docker's DNS rules" grep -q 'flush' <<<"$T"
assert_ok "route_localnet is set on all and lo, inside the workspace's namespace" \
  called "nsenter -t 4242 -n sysctl -q -w net.ipv4.conf.all.route_localnet=1 net.ipv4.conf.lo.route_localnet=1"
assert_ok "and only after the table with its drop chain is in place" \
  test "$(line_of 'nft -f - (1)')" -lt "$(line_of 'route_localnet=1')"
assert_ok "a connect from inside the workspace proves it" \
  called "docker exec $WS timeout 5 bash -c exec 3<>/dev/tcp/127.0.0.1/5435"
assert_ok "and the rule's counter is read after it" \
  test "$(line_of "timeout 5 bash -c")" -lt "$(line_of 'nft list chain ip devbox_forward output')"
assert_fail "a forward that works is not torn down" called "route_localnet=0"
assert_ok "and socat still starts beside it, as the fallback" socat_kept
assert_ok "the forward comes after every socat forwarder" \
  test "$(line_of 'TCP-LISTEN:15672')" -lt "$(line_of 'nft -f - (1)')"

# ═══ a service that does not exist ═══════════════════════════════════════════
FAKE_PG_IP=192.0.2.10 FAKE_MQ_IP="" run_runner
T="$(nft_in 1)"
assert_eq "0" "$run_rc" "ensure-workspace completes on a host with no broker"
assert_eq "" "$run_err" "and says nothing"
assert_ok "Postgres is forwarded" grep -qF 'tcp dport 5435 counter dnat to 192.0.2.10:5432' <<<"$T"
assert_fail "the broker that does not exist gets no AMQP rule" grep -qF 'dport 5672 ' <<<"$T"
assert_fail "and no management rule" grep -qF 'dport 15672 ' <<<"$T"
assert_ok "the masquerade names Postgres alone" \
  grep -qxF $'\t\tip saddr 127.0.0.1 ip daddr { 192.0.2.10 } masquerade' <<<"$T"
assert_ok "and the broker's socat forwarders start as before" socat_kept

# ═══ a second ensure-workspace, after a service moved ════════════════════════
FAKE_PG_IP=192.0.2.10 FAKE_MQ_IP=192.0.2.11 run_runner
FAKE_PG_IP=192.0.2.20 FAKE_MQ_IP=192.0.2.11 run_runner
T="$(nft_in 1)"
assert_eq "0" "$run_rc" "a second ensure-workspace completes"
assert_eq "delete table ip devbox_forward" "$(sed -n 2p <<<"$T")" "it replaces the table in one transaction"
assert_ok "with the address the service has now" \
  grep -qF 'tcp dport 5435 counter dnat to 192.0.2.20:5432' <<<"$T"
assert_fail "and none of the address it had" grep -qF '192.0.2.10' <<<"$T"
assert_eq "1" "$(grep -c 'dport 5435' <<<"$T")" "with one rule per port, never a second copy"
assert_ok "resolved by docker at this call" called "docker inspect -f {{.Name}} {{.State.Pid}}"

# ═══ the misses: each keeps socat, drops the table, warns and exits 0 ════════
run_with_path "$TMP/bin:$TMP/sys"
assert_eq "0" "$run_rc" "a host with no nft: ensure-workspace still completes"
assert_ok "  and prints its DSN" dsn_only
assert_ok "  with one warning naming nft and the package" warned "this host has no nft, which server/install.sh installs with the nftables package"
assert_eq "1" "$(warnings)" "  and one only"
assert_fail "  and nothing is entered" called "nsenter "
assert_ok "  and socat serves" socat_kept

cp "$TMP/fwd/nft" "$TMP/bin/nft"
run_with_path "$TMP/bin:$TMP/sys"
rm -f "$TMP/bin/nft"
assert_eq "0" "$run_rc" "a host with no nsenter: ensure-workspace still completes"
assert_ok "  and prints its DSN" dsn_only
assert_ok "  with the warning naming nsenter" warned "this host has no nsenter, which server/install.sh installs with util-linux"
assert_fail "  and no table is written" called "nft -f -"
assert_ok "  and socat serves" socat_kept

FAKE_PG_IP=192.0.2.10 FAKE_MQ_IP=192.0.2.11 FAKE_NFT_RC=1 run_runner
assert_eq "0" "$run_rc" "nft refuses the table: ensure-workspace still completes"
assert_ok "  and prints its DSN" dsn_only
assert_ok "  with the warning naming nft's refusal" warned "nft refused the table ip devbox_forward"
assert_fail "  route_localnet is never set" called "route_localnet=1"
assert_ok "  and the table is deleted, route_localnet reset first" torn_down
assert_ok "  and socat serves" socat_kept

FAKE_PG_IP=192.0.2.10 FAKE_MQ_IP=192.0.2.11 FAKE_COUNT=0 run_runner
assert_eq "0" "$run_rc" "a counter that did not rise: ensure-workspace still completes"
assert_ok "  and prints its DSN" dsn_only
assert_ok "  with the warning naming the counter" warned "the counter of the 127.0.0.1:5435 rule read '0' after a connect, so the connect reached socat"
assert_eq "1" "$(warnings)" "  and one only"
assert_ok "  route_localnet goes back to 0 and the table is deleted" torn_down
assert_ok "  and socat serves" socat_kept

FAKE_PG_IP=192.0.2.10 FAKE_MQ_IP=192.0.2.11 FAKE_CONNECT_RC=1 run_runner
assert_eq "0" "$run_rc" "a connect that fails through the forward: ensure-workspace still completes"
assert_ok "  with the warning naming the connect" warned "a connect to 127.0.0.1:5435 inside it failed through the forward"
assert_ok "  and the table is deleted" torn_down

FAKE_PG_IP=192.0.2.10 FAKE_MQ_IP=192.0.2.11 FAKE_SYSCTL_ON_RC=1 run_runner
assert_eq "0" "$run_rc" "route_localnet that cannot be set: ensure-workspace still completes"
assert_ok "  with the warning naming it" warned "route_localnet could not be set"
assert_ok "  and the table is deleted" torn_down
assert_fail "  and no connect is tried" called "timeout 5 bash -c"

# The teardown cannot write route_localnet back. The nat rules go, so socat
# serves, and the drop chain stays, because route_localnet may still be 1.
FAKE_PG_IP=192.0.2.10 FAKE_MQ_IP=192.0.2.11 FAKE_COUNT=0 FAKE_SYSCTL_OFF_RC=1 run_runner
T="$(nft_in 2)"
assert_eq "0" "$run_rc" "a teardown whose sysctl fails: ensure-workspace still completes"
assert_ok "  with the warning saying the table keeps its drop chain" warned "route_localnet could not be reset (.*), so the table keeps its drop chain alone"
assert_ok "  the table is replaced" grep -qxF 'delete table ip devbox_forward' <<<"$T"
assert_ok "  by one that keeps the drop" grep -qF "iifname != \"lo\" ip daddr $LOOPBACK_NET counter drop" <<<"$T"
assert_fail "  and holds no nat rule" grep -qF 'chain output' <<<"$T"

FAKE_PG_IP=192.0.2.10 FAKE_PID="" run_runner
assert_eq "0" "$run_rc" "docker gives no pid: ensure-workspace still completes"
assert_ok "  with the warning naming it" warned "docker gave no pid for it"
assert_fail "  and nothing is entered" called "nsenter "

# The host's own namespace. route_localnet=1 there would open eth0 of the host.
FAKE_PG_IP=192.0.2.10 FAKE_PID=1 run_runner
assert_eq "0" "$run_rc" "a pid in the host's namespace: ensure-workspace still completes"
assert_ok "  with the warning naming the host's namespace" warned "pid 1 runs in the host's network namespace"
assert_fail "  and nothing is entered" called "nsenter "

FAKE_PG_IP=192.0.2.10 FAKE_PID=4343 run_runner
assert_ok "a namespace that cannot be read is refused by name" warned "the network namespace of pid 4343 or of pid 1 could not be read"
assert_fail "  and nothing is entered" called "nsenter "

FAKE_PG_IP="" FAKE_MQ_IP=192.0.2.11 run_runner
assert_eq "0" "$run_rc" "Postgres with no address: ensure-workspace still completes"
assert_ok "  with the warning naming it" warned "devbox-postgres has no address on the devbox network"
assert_fail "  and no table is written" called "nft -f -"

FAKE_PG_IP='192.0.2.10; flush ruleset' FAKE_MQ_IP=192.0.2.11 run_runner
assert_ok "an address that is not IPv4 never reaches nft" warned "which is not an IPv4 address"
assert_fail "  and no table is written" called "nft -f -"

# ═══ one list, two places ════════════════════════════════════════════════════
#
# The forward reads WORKSPACE_FORWARDS and the socat lines name their own
# ports. A forwarder added to one and not the other is a port one of the two
# paths does not serve.
RSRC="$REPO/server/bin/devbox-runner"
LIST="$(sed -n 's/^WORKSPACE_FORWARDS="\(.*\)"$/\1/p' "$RSRC" | tr ' ' '\n' | sort)"
SOCAT="$(grep -o 'socat TCP-LISTEN:[0-9]*,fork,reuseaddr,bind=127.0.0.1 TCP:[a-z-]*:[0-9]*' "$RSRC" \
  | sed 's/socat TCP-LISTEN:\([0-9]*\),fork,reuseaddr,bind=127.0.0.1 TCP:\([a-z-]*\):\([0-9]*\)/\1:\2:\3/' | sort -u)"
assert_ok "the forward list is not empty" test -n "$LIST"
assert_eq "$SOCAT" "$LIST" "WORKSPACE_FORWARDS names exactly the ports the socat forwarders serve"

# ═══ install.sh: the two host tools ══════════════════════════════════════════
INST="$(cat "$REPO/server/install.sh")"
assert_ok "install.sh checks for nft and nsenter on every host" \
  contains 'command -v nft >/dev/null && command -v nsenter >/dev/null' "$INST"
assert_ok "and installs the nftables package beside util-linux" \
  contains 'apt-get install -y -qq util-linux rsync sudo nftables' "$INST"
assert_fail "and never enables nftables.service, whose config flushes docker's rules" \
  grep -qE 'systemctl (enable|start|restart)[^#]*nftables' "$REPO/server/install.sh"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
