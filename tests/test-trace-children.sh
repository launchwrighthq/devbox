#!/bin/bash
# The node children of a test under devbox-trace-hook.mjs: through a shell, a
# .bin shim, a package runner and a grandchild, each reports its reads to the
# test file that started it.
#
# The risk is a file that looks complete with a read missing: a later change to
# that path then skips the test. So each case that the hook cannot prove must
# leave its file partial, and those are the larger half here. A fake vitest
# worker drives the hook, and a missing node fails this file.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit
# shellcheck source=tests/lib.sh
source ./lib.sh
unset DEVBOX_TRACE_DIR DEVBOX_TRACE_ROOT DEVBOX_TRACE_OWNER DEVBOX_TRACE_TOKEN DEVBOX_TRACE_PARENT NODE_OPTIONS BASH_ENV
REPO="$(cd .. && pwd)"
HOOK="$REPO/client/share/ledger/devbox-trace-hook.mjs"
TMP="$(mktemp -d)" || { echo "mktemp -d failed" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
assert_ok "node is on PATH" command -v node

P="$TMP/app"
mkdir -p "$P/.devbox" "$P/src" "$P/lib/deep" "$P/data/tree/sub" "$P/bin" "$P/node_modules/.bin" "$P/node_modules/tool"
: >"$P/.devbox/config.env"
P="$(cd "$P" && pwd -P)"
echo '{"type":"module"}' >"$P/package.json"
echo '{"type":"commonjs"}' >"$P/lib/deep/package.json"
mkdir "$P/node_modules/vitest"
: >"$P/node_modules/vitest/suppress-warnings.cjs"
echo '{"name":"tool"}' >"$P/node_modules/tool/package.json"
for f in one two; do echo "data/$f.txt" >"$P/data/$f.txt"; done
echo t >"$P/data/tree/top.txt"; echo s >"$P/data/tree/sub/low.txt"
echo 'A=1' >"$P/data/conf.txt"

# cli.mjs reads the file of its first argument, through a module graph of its
# own: a static import, a CommonJS require and a dynamic import.
cat >"$P/src/cli.mjs" <<'JS'
import { read } from '../lib/read.mjs';
import { createRequire } from 'node:module';
createRequire(import.meta.url)('../lib/deep/part.js');
await import('../lib/late.mjs');
read(process.argv[2] ?? 'data/one.txt');
JS
echo "import fs from 'node:fs'; export const read = (f) => fs.readFileSync(f);" >"$P/lib/read.mjs"
echo 'module.exports = 1;' >"$P/lib/deep/part.js"
echo 'export default 1;' >"$P/lib/late.mjs"
echo "import fs from 'node:fs'; fs.readFileSync('data/two.txt');" >"$P/node_modules/tool/cli.mjs"
# A child that starts the next command of its arguments through a shell.
cat >"$P/src/mid.mjs" <<'JS'
import { execSync } from 'node:child_process';
execSync(process.argv.slice(2).join(' '), { stdio: 'inherit' });
JS
cat >"$P/src/act.mjs" <<'JS'
import fs from 'node:fs';
import nodeModule from 'node:module';
import os from 'node:os';
import path from 'node:path';
const out = fs.mkdtempSync(path.join(os.tmpdir(), 'act-'));
const act = process.argv[2];
if (act === 'copy') fs.cpSync('data/tree', path.join(out, 'x'), { recursive: true });
if (act === 'copyfile') fs.copyFileSync('data/two.txt', path.join(out, 'y'));
if (act === 'env') process.loadEnvFile('data/conf.txt');
if (act === 'addon') try { process.dlopen({ exports: {} }, path.resolve('data/none.node')); } catch { process.exitCode = 0; }
if (act === 'loader') nodeModule.register('data:text/javascript,import%20%22node:fs%22');
if (act === 'execve') process.execve(process.execPath, [process.execPath, '-e', '0'], {});
if (act === 'absent') await import('../lib/none.mjs').catch(() => {});
fs.rmSync(out, { recursive: true });
JS

# The shim pnpm writes for a bin whose program is node.
shim() {
  cat <<SHIM
#!/bin/sh
basedir=\$(dirname "\$(echo "\$0" | sed -e 's,\\\\,/,g')")
basedir_win="\$basedir"
exe=""
msys=""

case \`uname -a\` in
  *CYGWIN*|*MINGW*|*MSYS*)
    if command -v cygpath > /dev/null 2>&1; then
      basedir_win=\`cygpath -w "\$basedir"\`
    fi
    exe=".exe"
    msys="true"
  ;;
  *WSL2*)
    if command -v wslpath > /dev/null 2>&1; then
      basedir_win="\$(wslpath -w "\$basedir" 2> /dev/null)"
      if [ \$? -ne 0 ] || [ -z "\$basedir_win" ]; then
        basedir_win="\$basedir"
      else
        exe=".exe"
      fi
    fi
  ;;
esac

if [ -z "\$NODE_PATH" ]; then
  export NODE_PATH="$P/node_modules/.pnpm/node_modules"
else
  export NODE_PATH="$P/node_modules/.pnpm/node_modules:\$NODE_PATH"
fi
if [ -n "\$exe" ] && [ -x "\$basedir/$1.exe" ]; then
  exec "\$basedir/$1.exe"  "\$basedir_win/../tool/cli.mjs" "\$@"
elif [ -x "\$basedir/$1" ]; then
  exec "\$basedir/$1"  "\$basedir/../tool/cli.mjs" "\$@"
elif command -v $1 >/dev/null 2>&1; then
  exec $1  "\$basedir/../tool/cli.mjs" "\$@"
elif [ -n "\$exe" ] && command -v $1.exe >/dev/null 2>&1; then
  exec $1.exe  "\$basedir_win/../tool/cli.mjs" "\$@"
else
  exec $1  "\$basedir/../tool/cli.mjs" "\$@"
fi
# cmd-shim-target=$P/node_modules/tool/cli.mjs
SHIM
}
shim node >"$P/node_modules/.bin/tool"
shim /bin/true >"$P/node_modules/.bin/tool-other"
{ shim node; echo 'cat data/one.txt'; } >"$P/node_modules/.bin/tool-more"
# shellcheck disable=SC2016  # the script expands its own variables
printf '#!/bin/sh\nbasedir=`dirname "$0"`\n\ncase `uname` in\n    *CYGWIN*|*MINGW*|*MSYS*) basedir=`cygpath -w "$basedir"`;;\nesac\n\nif [ -x "$basedir/node" ]; then\n  exec "$basedir/node"  "$basedir/../tool/cli.mjs" "$@"\nelse\n  exec node  "$basedir/../tool/cli.mjs" "$@"\nfi\n' \
  | sed "2s/.*/basedir=\$(dirname \"\$(echo \"\$0\" | sed -e 's,\\\\\\\\,\/,g')\")/" >"$P/node_modules/.bin/tool-old"
# shellcheck disable=SC2016  # the scripts expand their own variables
{
  printf '#!/usr/bin/env bash\nset -eu\n# starts the program\nexec node "$(dirname "$0")/../src/cli.mjs" "$@"\n' >"$P/bin/start"
  printf '#!/bin/sh\ncat data/one.txt\nexec node src/cli.mjs\n' >"$P/bin/reads"
  printf '#!/bin/sh\nexec node src/cli.mjs <data/one.txt\n' >"$P/bin/redirect"
  printf '#!/bin/sh\nexec node src/cli.mjs $(cat data/one.txt)\n' >"$P/bin/expands"
  printf '#!/bin/sh\nnode src/cli.mjs\n' >"$P/bin/forks"
}
# A package runner is a node script that starts the tool through a shell.
mkdir -p "$TMP/runner"
printf '#!/usr/bin/env node\nrequire("node:child_process").spawnSync("sh", ["-c", process.argv.slice(2).join(" ")], { stdio: "inherit" });\n' >"$TMP/runner/npx"
chmod +x "$P/bin/"start "$P/bin/"reads "$P/bin/"redirect "$P/bin/"expands "$P/bin/"forks "$TMP/runner/npx" \
  "$P/node_modules/.bin/"tool "$P/node_modules/.bin/"tool-other "$P/node_modules/.bin/"tool-more "$P/node_modules/.bin/"tool-old

cat >"$TMP/driver.mjs" <<'JS'
import path from 'node:path';
import { exec, execSync, execFileSync, spawnSync } from 'node:child_process';
const [proj, runner] = process.argv.slice(2);
process.chdir(proj);
const state = { filepath: '', config: { root: proj } };
globalThis.__vitest_worker__ = state;
process.env.PATH = `${runner}:${process.env.PATH}`;
const at = async (name, run) => {
  state.filepath = path.join(proj, `t/${name}.test.mjs`);
  try {
    await run();
  } catch (err) {
    console.log(`${name}: ${String(err.message).split('\n')[0]}`);
  }
};
const bash = { shell: '/bin/bash' };
const { NODE_OPTIONS, DEVBOX_TRACE_DIR, ...bare } = process.env;
await at('direct', () => execFileSync('node', ['src/cli.mjs', 'data/two.txt']));
await at('sh', () => execSync('node src/cli.mjs data/two.txt'));
await at('bash', () => execSync('node src/cli.mjs data/two.txt', bash));
await at('exec', () => new Promise((ok, no) => exec('node src/cli.mjs data/two.txt', (err) => (err ? no(err) : ok()))));
await at('shell-option', () => spawnSync('node', ['src/cli.mjs', 'data/two.txt'], { shell: true }));
await at('quoted', () => execSync(`node "src/cli.mjs" 'data/two.txt'`));
await at('assigned', () => execSync('MODE=test exec node src/cli.mjs data/two.txt'));
await at('shim', () => execFileSync('node_modules/.bin/tool'));
await at('shim-sh', () => execSync('node_modules/.bin/tool --flag'));
await at('shim-old', () => execFileSync('node_modules/.bin/tool-old'));
await at('start', () => execFileSync('bin/start', ['data/two.txt']));
await at('runner', () => execFileSync('npx', ['node', 'src/cli.mjs', 'data/two.txt']));
await at('runner-shim', () => execSync('npx node_modules/.bin/tool'));
await at('grand', () => execFileSync('node', ['src/mid.mjs', 'node src/mid.mjs node src/cli.mjs data/two.txt']));
await at('worker-options', () => execFileSync('node', ['--require', path.resolve('node_modules/vitest/suppress-warnings.cjs'), 'src/cli.mjs', 'data/two.txt']));
await at('cleared', () => execSync('node src/cli.mjs data/two.txt', { env: bare }));
await at('emptied', () => execFileSync('node', ['src/cli.mjs', 'data/two.txt'], { env: { ...process.env, NODE_OPTIONS: '' } }));
await at('own-options', () => execFileSync('node', ['src/cli.mjs', 'data/two.txt'], { env: { ...bare, NODE_OPTIONS: '--no-warnings' } }));
await at('grand-bare', () => {
  const { NODE_OPTIONS: options, DEVBOX_TRACE_DIR: dir } = process.env;
  delete process.env.NODE_OPTIONS;
  delete process.env.DEVBOX_TRACE_DIR;
  execFileSync('node', ['src/mid.mjs', 'node src/cli.mjs data/two.txt']);
  Object.assign(process.env, { NODE_OPTIONS: options, DEVBOX_TRACE_DIR: dir });
});
await at('killed', () => {
  const r = spawnSync('node', ['-e', 'fs.readFileSync("data/two.txt"); process.kill(process.pid, "SIGKILL")']);
  if (r.signal !== 'SIGKILL') throw new Error(`the child ended with ${r.signal ?? r.status}`);
});
await at('copy', () => execFileSync('node', ['src/act.mjs', 'copy']));
await at('copyfile', () => execFileSync('node', ['src/act.mjs', 'copyfile']));
await at('env', () => execFileSync('node', ['src/act.mjs', 'env']));
await at('absent', () => execFileSync('node', ['src/act.mjs', 'absent']));

await at('p-shell-cleared', () => execSync('NODE_OPTIONS= node src/cli.mjs'));
await at('p-grand-cleared', () => execFileSync('node', ['src/mid.mjs', 'NODE_OPTIONS= node src/cli.mjs']));
await at('p-grand-other', () => execFileSync('node', ['src/mid.mjs', 'cat data/one.txt']));
await at('p-shim-other', () => execFileSync('node_modules/.bin/tool-other'));
await at('p-shim-more', () => execFileSync('node_modules/.bin/tool-more'));
await at('p-reads', () => execFileSync('bin/reads'));
await at('p-redirect', () => execFileSync('bin/redirect'));
await at('p-expands', () => execFileSync('bin/expands'));
await at('p-forks', () => execFileSync('bin/forks'));
await at('p-two', () => execSync('node src/cli.mjs && cat data/one.txt'));
await at('p-variable', () => execSync('node "$PWD/src/cli.mjs"'));
await at('p-path', () => execSync('PATH=/usr/bin:/bin:$PATH node src/cli.mjs'));
await at('p-bash-env', () => execSync('node src/cli.mjs', { ...bash, env: { ...process.env, BASH_ENV: 'data/conf.txt' } }));
await at('p-require', () => execFileSync('node', ['-r', './lib/deep/part.js', 'src/cli.mjs']));
await at('p-env-file', () => execFileSync('node', ['--env-file=data/conf.txt', 'src/cli.mjs']));
await at('p-addon', () => execFileSync('node', ['src/act.mjs', 'addon']));
await at('p-loader', () => execFileSync('node', ['src/act.mjs', 'loader']));
await at('p-execve', () => execFileSync('node', ['src/act.mjs', 'execve']));
JS

mkdir "$TMP/trace"
# Node 24 warns with DEP0190 about the arguments of the shell-option case.
out="$(DEVBOX_TRACE_DIR="$TMP/trace" NODE_OPTIONS="--import=\"$HOOK\"" node --disable-warning=DEP0190 "$TMP/driver.mjs" "$P" "$TMP/runner" 2>&1)"
rc=$?
assert_eq "0 " "$rc $out" "the driver runs every case"
# The rule of devbox-steps: a token that a covered line confirms drops its
# partial line.
cat "$TMP/trace/"vitest-*.trace >"$TMP/all"
awk -F'\t' '
  NR == FNR { if ($1 == "covered") ok[$2 FS $3] = 1; next }
  $1 == "covered" || ($1 == "partial" && NF == 4 && (($2 FS $4) in ok)) { next }
  { print $1 "\t" $2 "\t" $3 }' "$TMP/all" "$TMP/all" | sort -u >"$TMP/lines"
has() { grep -qxF -- "$(printf '%s\tt/%s.test.mjs\t%s' "$1" "$2" "$3")" "$TMP/lines"; }
partial() { grep -cF -- "$(printf 'partial\tt/%s.test.mjs\t' "$1")" "$TMP/lines"; }

for c in direct sh bash exec shell-option quoted assigned start runner grand worker-options cleared emptied own-options grand-bare; do
  assert_eq 0 "$(partial "$c")" "$c: the test file is complete"
  for f in src/cli.mjs lib/read.mjs lib/late.mjs lib/deep/part.js data/two.txt package.json lib/package.json lib/deep/package.json; do
    has read "$c" "$f" || _fail "$c: the read of $f reaches the test file" "no such line"
  done
done
for c in shim shim-sh shim-old runner-shim; do
  assert_eq 0 "$(partial "$c")" "$c: a .bin shim that only starts node leaves the test file complete"
  assert_ok "$c: with the read of its node" has read "$c" data/two.txt
  assert_ok "$c: and the package of the bin" has setup "$c" node_modules/tool/
done
assert_ok "start: the script itself is a read" has read start bin/start
assert_eq 0 "$(partial killed)" "killed: a child that dies has confirmed at its start"
assert_ok "killed: and each read is on disk before the child goes on" has read killed data/two.txt
assert_ok "copy: a recursive copy reads each file" has read copy data/tree/sub/low.txt
assert_ok "copy: and lists each folder" has list copy data/tree/sub/
assert_ok "copyfile: a copied file is a read" has read copyfile data/two.txt
assert_ok "env: an env file is a read" has read env data/conf.txt
assert_ok "absent: a module that is not there is a read" has read absent lib/none.mjs
assert_eq "0 0 0 0" "$(partial copy) $(partial copyfile) $(partial env) $(partial absent)" "and those four are complete"

for c in shell-cleared grand-cleared grand-other shim-other shim-more reads redirect expands forks two variable path \
  bash-env require env-file addon loader execve; do
  assert_ok "$c: the test file stays partial" test "$(partial "p-$c")" -ge 1
done

echo "$TESTS_RUN $TESTS_FAILED"
[ "$TESTS_FAILED" -eq 0 ]
