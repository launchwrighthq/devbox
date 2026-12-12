#!/bin/bash
# run-tests.sh --shard <i>/<n>: the n shards run every file once and no file twice, a bad shard
# is refused with exit 2, and no option still runs every file. CI runs the suite as parallel
# shards, so a shard that skipped a file would leave that file out of every CI run in silence.
#
# run-tests.sh runs the test-*.sh beside itself, so a copy of it runs here among five fake test
# files, each of which prints its own name and one passing assertion.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh

D="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "${D:?}"' EXIT
cp run-tests.sh "$D/run-tests.sh"
for n in 1 2 3 4 5; do
  printf '#!/bin/bash\necho "ran %s"\necho "1 0"\n' "$n" >"$D/test-f$n.sh"
done

ran() { bash "$D/run-tests.sh" "$@" 2>&1 | sed -n 's/^ran //p' | tr '\n' ' '; }

assert_eq "1 2 3 4 5 " "$(ran)" "no option runs every file"
assert_eq "1 3 5 " "$(ran --shard 1/2)" "shard 1/2 runs the first, third and fifth file"
assert_eq "2 4 " "$(ran --shard 2/2)" "shard 2/2 runs the second and fourth file"
assert_eq "1 2 3 4 5 " "$(ran --shard 1/1)" "shard 1/1 runs every file"
assert_eq "4 " "$(ran --shard 4/5)" "shard 4/5 runs the fourth file alone"

# Every file in exactly one shard of four.
all=""
for i in 1 2 3 4; do all="$all$(ran --shard "$i/4")"; done
assert_eq "1 2 3 4 5" "$(tr ' ' '\n' <<<"$all" | sed '/^$/d' | sort -n | tr '\n' ' ' | sed 's/ $//')" \
  "the four shards of four together run each file once"

out="$(bash "$D/run-tests.sh" --shard 2/2 2>&1)"
assert_ok "a shard's summary names the shard and the whole count" grep -qxF \
  "2 assertions, 0 failed, 2 files (shard 2/2 of 5 files)" <<<"$out"

# A shard past the file count runs nothing, and a run of no file fails.
bash "$D/run-tests.sh" --shard 6/6 >/dev/null 2>&1
assert_eq "1" "$?" "a shard that selects no file exits 1"

for bad in 0/2 3/2 2 a/b 1/0 -1/2; do
  bash "$D/run-tests.sh" --shard "$bad" >/dev/null 2>&1
  assert_eq "2" "$?" "--shard $bad is refused with exit 2"
done
bash "$D/run-tests.sh" --shard >/dev/null 2>&1
assert_eq "2" "$?" "--shard with no value is refused with exit 2"
bash "$D/run-tests.sh" --verbose >/dev/null 2>&1
assert_eq "2" "$?" "an unknown argument is refused with exit 2"
bash "$D/run-tests.sh" --shard 1/2 extra >/dev/null 2>&1
assert_eq "2" "$?" "a word after the shard is refused with exit 2"

printf '%d %d\n' "$TESTS_RUN" "$TESTS_FAILED"
