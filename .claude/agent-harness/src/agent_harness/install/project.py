"""The per-project install, its check, and the plan of an installed project."""

from __future__ import annotations

import dataclasses
import json
import re
import subprocess
from collections.abc import Collection, Mapping, Sequence
from dataclasses import dataclass
from pathlib import Path, PurePosixPath

from agent_harness import HarnessError, __version__, hookio
from agent_harness.config import CONFIG_FILE, Config
from agent_harness.install import registry
from agent_harness.install.lock import (
    Content,
    Lock,
    Out,
    apply_files,
    file_differences,
    link_state,
    merge,
    read_all,
    read_lock,
    remove,
    retired_expired,
    sha256,
    write_text,
)
from agent_harness.install.plan import (
    ENGINE_DIR,
    ENGINE_PARTS,
    EXTRA_DIR,
    GITHOOK_DIR,
    INTERPRETERS,
    LOCK_FILE,
    MANIFEST_FILE,
    PACKAGE_NAME,
    RULE_DIR,
    SKILL_DIR,
    Plan,
    PlannedHook,
    build_plan,
    dispatcher_files,
    engine_files,
    extra_manifest_files,
    files_under,
    interpreter_for,
    is_always_loaded,
    order,
)
from agent_harness.manifest import Manifest, read_manifest

STARTER_CONFIG = """\
# The project facts of agent-harness. Every key has a default, so this file can stay as it is.
# `ah install` writes this file only when none exists. It never rewrites it.
# `python3 .claude/agent-harness/bin/ah config get <key>` prints a value, for example
# harness.baseBranch. The agent-harness README lists every key.

[harness]
# baseBranch = "main"                 # the origin HEAD branch, else main
# gateCommand = ""                    # the command that gates a landing; empty means none
# testCommand = ""                    # the command that runs the tests; empty means none
# disable = []                        # ids of hooks, rules, skills and git hooks to leave out
# enable = []                         # ids of items that are off by default
# manifests = []                      # extra manifests of the project, relative to the root

[specs]
# dirs = ["docs/specs"]               # add a folder named plans for implementation plans
# A QA report folder (docs/spec.md): add "docs/qa" to dirs, then:
# [specs.kinds."docs/qa"]
# kind = "qa"

[deploy]
# docs/deploy.md has examples, one for a workstation deploy with Kamal nodes
"""


def list_skill_dirs(root: Path) -> list[str]:
    """The skill folders in `.claude/skills/` that hold a SKILL.md and git keeps, sorted.

    A folder that git ignores is local to one checkout, so the tracked links and the AGENTS.md
    block never name it.
    """
    folder = root / SKILL_DIR
    if not folder.is_dir():
        return []
    found = sorted(
        p.name
        for p in folder.iterdir()
        if p.is_dir() and not p.name.startswith(".") and (p / "SKILL.md").is_file()
    )
    ignored = _ignored(root, [f"{SKILL_DIR}/{name}" for name in found])
    return [name for name in found if f"{SKILL_DIR}/{name}" not in ignored]


def _ignored(root: Path, paths: Sequence[str]) -> set[str]:
    """The paths of `paths`, relative to `root`, that git ignores. None outside a repository."""
    if not paths or _git(root, "rev-parse", "--git-dir").returncode != 0:
        return set()
    done = subprocess.run(
        ["git", "-C", str(root), "check-ignore", "--stdin", "-z"],
        input="".join(f"{p}\0" for p in paths),
        capture_output=True,
        text=True,
        check=False,
    )
    # check-ignore exits 0 when it ignores a path, 1 when it ignores none.
    if done.returncode not in (0, 1):
        raise HarnessError(f"git check-ignore failed: {done.stderr.strip()}")
    return {p for p in done.stdout.split("\0") if p}


def _texts(cfg: Config, key: str) -> list[str]:
    value = cfg.get(key)
    if not isinstance(value, list) or not all(isinstance(v, str) for v in value):
        raise HarnessError(f"config key {key} must be a list of strings")
    return list(value)


def manifest_files(root: Path, cfg: Config, named: Sequence[Path]) -> list[Path]:
    """The extra manifests: each of `harness.manifests`, then each of `named`, once each."""
    out: list[Path] = []
    for rel in _texts(cfg, "harness.manifests"):
        path = (root / rel).resolve()
        if not path.is_file():
            raise HarnessError(f"harness.manifests names {rel}, which is no file under {root}")
        out.append(path)
    for path in named:
        if path.resolve() not in out:
            out.append(path.resolve())
    return out


@dataclass
class Registries:
    """What the registries hold for one plan."""

    plan: Plan
    skills: list[str]
    links: dict[str, str]
    agents_block: str


def registries(
    root: Path, cfg: Config, plan: Plan, previous: Lock | None, *, from_lock: bool = False
) -> Registries:
    """The skills, links and AGENTS.md block of `plan` and of the project's own skills.

    A skill folder that the previous lock names was installed, so it is no project skill. An
    install reads the project skills from `.claude/skills/`. A check (`from_lock`) reads them
    from the links of the lock, so a project skill added after the install changes nothing.
    """
    planned = {s.id for s in plan.skills}
    installed_before = set(previous.skills) if previous else set()
    disabled = set(_texts(cfg, "harness.disable"))
    if from_lock:
        found = sorted(Path(rel).name for rel in previous.links) if previous else []
    else:
        found = list_skill_dirs(root)
    own = [s for s in found if s not in planned and s not in installed_before and s not in disabled]
    skills = [*(s.id for s in plan.skills), *own]
    links = {f"{registry.LINK_DIR}/{s}": registry.link_target(s) for s in sorted(skills)}
    adapter_dir = cfg.get("harness.adapterDir")
    listed = skills if cfg.get("harness.agentsSkills") == "all" else [s.id for s in plan.skills]
    block = registry.agents_block(plan, listed, str(adapter_dir))
    return Registries(plan, skills, links, block)


# The rule that states which env files an agent may read.
SECRETS_RULE = "secrets"
GUARD_KEYS = ("harness.guardedFiles", "harness.secretFiles")


def plain_env_files(cfg: Config) -> list[str]:
    """`harness.plainEnvFiles`: exact file names.

    An entry with `*` or `?`, and an entry that a pattern of a guard key matches as the hooks
    match it, is a config error.
    """
    plain = _texts(cfg, "harness.plainEnvFiles")
    for entry in plain:
        if not hookio.is_exact_name(entry):
            raise HarnessError(
                f"harness.plainEnvFiles names {entry!r}, which is no exact file name; write each"
                " file name in full, with no * and no ?"
            )
    for key in GUARD_KEYS:
        for guard in hookio.patterns(cfg.get(key), "ah"):
            matches = hookio.name_pattern(guard["pattern"])
            for entry in plain:
                if matches.fullmatch(entry):
                    raise HarnessError(
                        f"harness.plainEnvFiles names {entry}, which the entry {guard['pattern']}"
                        f" of {key} matches, so the guards still refuse it; remove it from one"
                        " of the two lists"
                    )
    return plain


def rule_lines(cfg: Config) -> dict[str, str]:
    """The generated line of each rule id: the plain env files in the secrets rule."""
    plain = plain_env_files(cfg)
    if not plain:
        return {}
    names = ", ".join(f"`{name}`" for name in plain)
    return {SECRETS_RULE: f"This project lets an agent read these env files: {names}."}


def rule_paths(cfg: Config) -> dict[str, list[str]]:
    """`[harness.rules.paths]`: the globs of the `paths:` block of a rule, by rule id."""
    value = cfg.get("harness.rules.paths")
    if not isinstance(value, Mapping):
        raise HarnessError("config key harness.rules.paths must be a table of <rule id> = [globs]")
    for rule_id, globs in value.items():
        if (
            not isinstance(globs, list)
            or not globs
            or not all(isinstance(g, str) and g and not set(g) & set('"\\\n') for g in globs)
        ):
            raise HarnessError(
                f"config key harness.rules.paths.{rule_id} must be a list of one or more globs,"
                " each with no double quote, backslash or line break"
            )
    return {str(rule_id): list(globs) for rule_id, globs in value.items()}


def rule_cap(cfg: Config) -> int:
    """`harness.rules.maxChars`: the cap on the always-loaded rule text, 0 for none."""
    value = cfg.get("harness.rules.maxChars")
    if isinstance(value, bool) or not isinstance(value, int) or value < 0:
        raise HarnessError(
            f"config key harness.rules.maxChars must be 0 or a positive integer, not {value!r}"
        )
    return value


GLOBAL_HOOKS_KEY = "harness.globalHooks"
GLOBAL_HOOK_MODES = ("run", "skip")


def global_hooks(cfg: Config) -> str:
    """`harness.githooks.global`: whether the dispatcher runs the global git hooks."""
    value = cfg.get("harness.githooks.global")
    if value not in GLOBAL_HOOK_MODES:
        raise HarnessError(
            f'config key harness.githooks.global must be "run" or "skip", not {value!r}'
        )
    return str(value)


def plan_for(root: Path, cfg: Config, manifests: Sequence[Manifest]) -> Plan:
    return build_plan(
        manifests,
        disable=_texts(cfg, "harness.disable"),
        enable=_texts(cfg, "harness.enable"),
        project_skills=list_skill_dirs(root),
        rule_notes=root / str(cfg.get("harness.adapterDir")) / "rules",
        rule_paths=rule_paths(cfg),
        rule_lines=rule_lines(cfg),
    )


def scoped_hashes(cfg: Config, plan: Plan) -> dict[str, str]:
    """A sha256 per installed rule whose paths or generated line come from the config."""
    paths, lines = rule_paths(cfg), rule_lines(cfg)
    return {
        rule.target: sha256(json.dumps([paths.get(rule.id), lines.get(rule.id)]).encode())
        for rule in plan.rules
        if rule.id in paths or rule.id in lines
    }


def adapter_hashes(root: Path, plan: Plan) -> dict[str, str]:
    """A sha256 per rule adapter that the plan applies, by its path relative to `root`."""
    return {
        f.notes.relative_to(root).as_posix(): sha256(f.notes.read_bytes())
        for f in plan.files
        if f.notes is not None
    }


def _read(path: Path) -> str | None:
    return path.read_text(encoding="utf-8") if path.is_file() else None


def _git(root: Path, *args: str) -> subprocess.CompletedProcess[str]:
    try:
        return subprocess.run(
            ["git", "-C", str(root), *args], capture_output=True, text=True, check=False
        )
    except FileNotFoundError as error:
        raise HarnessError("git is not installed; the installer needs it") from error


def hooks_path(root: Path) -> str | None:
    """The `core.hooksPath` of the repository config, or None when it is unset.

    A value in the global config does not count: the repository value overrides it.
    """
    done = _git(root, "config", "--local", "--get", "core.hooksPath")
    return done.stdout.strip() if done.returncode == 0 else None


def _hooks_dir(root: Path) -> str:
    """The `.githooks` folder of the main checkout, as an absolute path.

    Git runs a push hook in the git directory, where a relative `core.hooksPath` does not
    resolve, so `push-to-checkout` would not run.
    """
    common = _git(root, "rev-parse", "--path-format=absolute", "--git-common-dir")
    if common.returncode != 0:
        raise HarnessError(f"git rev-parse --git-common-dir failed: {common.stderr.strip()}")
    return str((Path(common.stdout.strip()) / ".." / GITHOOK_DIR).resolve())


def _set_hooks_path(root: Path, out: Out) -> int:
    if _git(root, "rev-parse", "--git-dir").returncode != 0:
        out(f"{root} is no git repository, so core.hooksPath stays unset")
        return 0
    current = hooks_path(root)
    wanted = _hooks_dir(root)
    if current is None or current.rstrip("/") in (GITHOOK_DIR, f"./{GITHOOK_DIR}"):
        done = _git(root, "config", "core.hooksPath", wanted)
        if done.returncode != 0:
            raise HarnessError(f"git config core.hooksPath failed: {done.stderr.strip()}")
        out(f"set core.hooksPath {wanted}")
        return 1
    if current.rstrip("/") not in (wanted, str(root / GITHOOK_DIR)):
        out(f"core.hooksPath is {current}, so the git hooks in {GITHOOK_DIR}/ do not run")
    return 0


def _set_receive(root: Path, out: Out) -> int:
    """Let a push to the base branch update its checkout, which `push-to-checkout` needs."""
    if _git(root, "rev-parse", "--git-dir").returncode != 0:
        return 0
    key = "receive.denyCurrentBranch"
    done = _git(root, "config", "--local", "--get", key)
    current = done.stdout.strip() if done.returncode == 0 else None
    if current is None:
        done = _git(root, "config", key, "updateInstead")
        if done.returncode != 0:
            raise HarnessError(f"git config {key} failed: {done.stderr.strip()}")
        out(f"set {key} updateInstead")
        return 1
    if current != "updateInstead":
        out(f"{key} is {current}, so the lw-land push cannot update the base checkout")
    return 0


def _stored_global_hooks(root: Path) -> str | None:
    done = _git(root, "config", "--local", "--get", GLOBAL_HOOKS_KEY)
    return done.stdout.strip() if done.returncode == 0 else None


def _set_global_hooks(root: Path, mode: str, out: Out) -> int:
    """Write the choice where the dispatcher reads it: the git config of the repository."""
    if _git(root, "rev-parse", "--git-dir").returncode != 0 or _stored_global_hooks(root) == mode:
        return 0
    done = _git(root, "config", GLOBAL_HOOKS_KEY, mode)
    if done.returncode != 0:
        raise HarnessError(f"git config {GLOBAL_HOOKS_KEY} failed: {done.stderr.strip()}")
    out(f"set {GLOBAL_HOOKS_KEY} {mode}")
    return 1


def project_copies(
    root: Path, contents: Mapping[str, Content], previous: Lock | None, plan: Plan
) -> list[tuple[str, str]]:
    """The files of a project copy that an install would replace or leave behind, as (path,
    kind), sorted by path.

    A kind is `differs` (a planned file that the previous lock does not list holds other bytes)
    or `extra` (a file in a folder that the install owns, which neither the plan nor the
    previous lock lists). The check reports an extra file, so an install must not leave one.
    """
    locked = set(previous.files) if previous else set()
    found: list[tuple[str, str]] = []
    for rel, content in contents.items():
        path = root / rel
        if rel in locked or not path.is_file() or path.is_symlink():
            continue
        if path.read_bytes() != content.data:
            found.append((rel, "differs"))
    owned = [ENGINE_DIR, RULE_DIR, *(f"{SKILL_DIR}/{s.id}" for s in plan.skills)]
    for folder in owned:
        for name in files_under(root / folder):
            rel = f"{folder}/{name}"
            if rel not in contents and rel not in locked and rel != LOCK_FILE:
                found.append((rel, "extra"))
    return sorted(found)


def _is_dispatcher(rel: str) -> bool:
    """True for `.githooks/<name>`, the path of a dispatcher, which a project git hook can hold."""
    folder, _, name = rel.rpartition("/")
    return folder == GITHOOK_DIR and bool(name)


def _githook_advice(hooks: Sequence[str]) -> str:
    return (
        f"\nproject git hooks that the dispatcher would replace: {', '.join(hooks)}.\n"
        "Such a hook can hold a rule of the project, such as a landing rule in"
        " push-to-checkout. To keep one, keep it in .git/hooks/<name>, which the dispatcher runs"
        " (git does not version that folder, so each clone needs its own copy), or declare it as"
        " a [[githook]] of a project manifest that harness.manifests names (with the harness"
        " git hook of the same name in harness.disable)."
    )


def _take_over(root: Path, copies: Sequence[tuple[str, str]], replace: bool, out: Out) -> int:
    """Refuse a project copy, or with `replace` remove its extra files. Returns the changes."""
    if not copies:
        return 0
    hooks = [rel for rel, kind in copies if kind == "differs" and _is_dispatcher(rel)]
    if not replace:
        lines = [f"  {rel} {kind}" for rel, kind in copies]
        raise HarnessError(
            "these files hold a project copy that the install would replace or leave behind:\n"
            + "\n".join(lines)
            + "\nMove each file you still need out of these folders, then install again. Or run"
            " ah install --project --replace to replace the copy and remove its extra files."
            + (_githook_advice(hooks) if hooks else "")
        )
    changes = 0
    for rel, kind in copies:
        if kind == "differs" and rel in hooks:
            name = rel.rsplit("/", 1)[-1]
            out(
                f"replaced {rel}: a project git hook; its own rule no longer runs."
                f" Keep it in .git/hooks/{name} or as a [[githook]] of a project manifest."
            )
        elif kind == "differs":
            out(f"replaced {rel}: a project copy")
        elif remove(root, rel):
            out(f"removed {rel}: a file of a project copy")
            changes += 1
    return changes


def stale_hooks(
    root: Path, called: set[str], previous: Lock | None, contents: Mapping[str, Content]
) -> list[str]:
    """The hook scripts that this install no longer holds, sorted. Read before the install writes.

    Each one is a file of the previous lock that a hook file of the project calls (`called`) and
    that the new install does not hold.
    """
    locked = previous.files if previous else {}
    return sorted(
        rel for rel in locked if rel in called and rel not in contents and (root / rel).is_file()
    )


RETIRED_NOTE = (
    "A retired hook. ah install keeps this file so that an older settings file does not fail."
    " A later install removes it."
)
HASH_SUFFIXES = (".py", ".sh", ".bash")
NODE_SUFFIXES = (".js", ".mjs", ".cjs")


def no_op_bodies(note: str) -> dict[str, str]:
    """A no-op by suffix: a file that the interpreter of the old hook command runs with exit 0 and
    no output."""
    return {
        **dict.fromkeys(HASH_SUFFIXES, f"# {note}\n"),
        **dict.fromkeys(NODE_SUFFIXES, f"// {note}\n"),
    }


RETIRED_BODIES = no_op_bodies(RETIRED_NOTE)


def retired_hooks(
    root: Path, called: set[str], previous: Lock | None, contents: Mapping[str, Content]
) -> tuple[dict[str, str], list[str]]:
    """The retired hooks of this install as {path: version that retired it}, and the paths that
    this install retires, sorted. Read before the install writes.

    A retired hook of the previous lock stays until it expires or the install holds a file at
    its path again. A stale hook becomes a retired hook when its suffix has a no-op.
    """
    if previous is None:
        return {}, []
    kept = {
        rel: at
        for rel, at in previous.retired.items()
        if rel in previous.files
        and rel not in contents
        and Path(rel).suffix in RETIRED_BODIES
        and not retired_expired(at, __version__)
    }
    retiring = [
        rel
        for rel in stale_hooks(root, called, previous, contents)
        if rel not in kept and Path(rel).suffix in RETIRED_BODIES
    ]
    return {**kept, **dict.fromkeys(retiring, __version__)}, retiring


def retired_contents(retired: Mapping[str, str], previous: Lock | None) -> dict[str, Content]:
    """The no-op of each retired hook, executable when the lock of the old file says so."""
    executable = set(previous.executable) if previous else set()
    return {
        rel: Content(RETIRED_BODIES[Path(rel).suffix].encode(), rel in executable)
        for rel in retired
    }


def _retire(root: Path, contents: Mapping[str, Content], retiring: Sequence[str], out: Out) -> int:
    """Write the no-op over each hook script of `retiring`. Returns the changes."""
    for rel in retiring:
        path = root / rel
        if path.is_symlink():
            path.unlink()
        path.write_bytes(contents[rel].data)
        out(f"retired {rel}")
    return len(retiring)


def retired_hooks_line(retired: Sequence[str]) -> str:
    return (
        f"warning: this install retired {len(retired)} hook files: {', '.join(retired)}."
        " A no-op stays at each path until the release line after the next, so an older"
        " settings file still passes. Restart each running agent session to load the new hooks."
    )


LEGACY_KEY = "harness.legacyHooks"
LEGACY_NOTE = f"A legacy hook path of [{LEGACY_KEY}] in {CONFIG_FILE.as_posix()}."
LEGACY_NO_OPS = no_op_bodies(f"{LEGACY_NOTE} ah install keeps this no-op for an old settings file.")

# The shim of a legacy hook path by suffix. It runs the named hook as a settings file that names
# the hook runs it: with the event of the payload as its argument and the payload on stdin.
PY_SHIM = """\
#!/usr/bin/env python3
# @NOTE@
import json
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).absolute().parents[@DEPTH@]
payload = sys.stdin.buffer.read()
try:
    event = str(json.loads(payload)["hook_event_name"])
except (ValueError, TypeError, KeyError) as error:
    sys.exit(f"@REL@: the payload holds no hook_event_name ({error!r}), so @HOOK@ did not run")
done = subprocess.run([@INTERPRETER@, str(ROOT / @SCRIPT@), event], input=payload, check=False)
sys.exit(done.returncode)
"""
SH_SHIM = """\
#!/usr/bin/env bash
# @NOTE@
set -u
root=$(cd "$(dirname "${BASH_SOURCE[0]}")@UP@" && pwd)
payload=$(cat; printf x)
payload=${payload%x}
read_event='import json, sys; print(json.load(sys.stdin)["hook_event_name"])'
event=$(printf '%s' "$payload" | python3 -c "$read_event" 2>/dev/null) || {
  echo "@REL@: the payload holds no hook_event_name, so @HOOK@ did not run" >&2
  exit 1
}
printf '%s' "$payload" | @INTERPRETER@ "$root/@SCRIPT@" "$event"
"""
# Dynamic imports and `process.argv`, so one body runs as a CommonJS and as an ES module.
NODE_SHIM = """\
#!/usr/bin/env node
// @NOTE@
const parts = [import("node:fs"), import("node:path"), import("node:child_process")];
Promise.all(parts).then(([fs, path, child]) => {
  const payload = fs.readFileSync(0);
  let event = null;
  try {
    event = JSON.parse(payload.toString("utf8")).hook_event_name;
  } catch (error) {
    console.error(`@REL@: the payload is no JSON (${error.message})`);
  }
  if (typeof event !== "string") {
    console.error("@REL@: the payload holds no hook_event_name, so @HOOK@ did not run");
    process.exit(1);
  }
  const root = path.resolve(path.dirname(process.argv[1]), @UP_JS@);
  const done = child.spawnSync(@INTERPRETER@, [path.join(root, @SCRIPT@), event], {
    input: payload,
    stdio: ["pipe", "inherit", "inherit"],
  });
  if (done.error) {
    console.error(`@REL@: ${done.error.message}, so @HOOK@ did not run`);
    process.exit(1);
  }
  process.exit(done.status === null ? 1 : done.status);
});
"""


def legacy_hooks(cfg: Config) -> dict[str, str]:
    """`[harness.legacyHooks]`: a hook id, or "" for a no-op, by a path from the project root."""
    value = cfg.get(LEGACY_KEY)
    if not isinstance(value, Mapping):
        raise HarnessError(f'config key {LEGACY_KEY} must be a table of "<path>" = "<hook id>"')
    for rel, hook in value.items():
        if not isinstance(hook, str):
            raise HarnessError(
                f'config key {LEGACY_KEY} "{rel}" must be a hook id or "", not {hook!r}'
            )
        pure = PurePosixPath(rel)
        plain = registry.SAFE_FOLDER.fullmatch(rel) and pure.as_posix() == rel
        if not plain or pure.is_absolute() or ".." in pure.parts:
            raise HarnessError(
                f'config key {LEGACY_KEY} names "{rel}", which is no plain path inside the'
                " project; write it from the project root with A-Z, a-z, 0-9, '.', '_', '/'"
                " and '-', and with no leading /, no .. and no ./"
            )
        if pure.suffix not in RETIRED_BODIES:
            raise HarnessError(
                f'config key {LEGACY_KEY} names "{rel}", which has no hook suffix; use one of'
                f" {', '.join(RETIRED_BODIES)}"
            )
    return dict(value)


def shim_body(rel: str, hook: PlannedHook | None) -> str:
    """The file at the legacy path `rel`: a shim that runs `hook`, or a no-op without one."""
    suffix = PurePosixPath(rel).suffix
    if hook is None:
        return LEGACY_NO_OPS[suffix]
    depth = len(PurePosixPath(rel).parts) - 1
    fields = {
        "@NOTE@": f"{LEGACY_NOTE} ah install writes this shim: it runs the hook {hook.id}.",
        "@DEPTH@": str(depth),
        "@UP@": "/.." * depth,
        "@UP_JS@": json.dumps("/".join([".."] * depth) or "."),
        "@REL@": rel,
        "@HOOK@": f"the hook {hook.id}",
        "@INTERPRETER@": interpreter_for(hook.script),
        "@SCRIPT@": hook.script,
    }
    if suffix in (".sh", ".bash"):
        template = SH_SHIM
    else:
        template = PY_SHIM if suffix == ".py" else NODE_SHIM
        # A JSON string is a string literal of Python and of JavaScript alike.
        for key in ("@INTERPRETER@", "@SCRIPT@"):
            fields[key] = json.dumps(fields[key])
    for key, text in fields.items():
        template = template.replace(key, text)
    return template


def legacy_contents(
    legacy: Mapping[str, str], plan: Plan, written: Collection[str]
) -> dict[str, Content]:
    """The shim or no-op of each legacy path. `written` holds every other path of the install.

    A path that the install writes or a folder that it owns, and a hook id that the plan does not
    hold, fail.
    """
    hooks = {h.id: h for h in plan.hooks}
    owned = (ENGINE_DIR, RULE_DIR, GITHOOK_DIR, registry.LINK_DIR, *(s.target for s in plan.skills))
    out: dict[str, Content] = {}
    for rel, name in legacy.items():
        if rel in written or any(rel.startswith(f"{folder}/") for folder in owned):
            raise HarnessError(
                f'config key {LEGACY_KEY} names "{rel}", a path that ah install writes itself;'
                " name an old hook path of the project"
            )
        if name and name not in hooks:
            raise HarnessError(
                f'config key {LEGACY_KEY} "{rel}" names the hook {name}, which the install plan'
                f" does not hold; the hooks are: {', '.join(hooks)}"
            )
        out[rel] = Content(shim_body(rel, hooks.get(name)).encode(), True)
    return out


def _drop_legacy(
    root: Path, legacy: Mapping[str, str], previous: Lock | None, out: Out
) -> tuple[int, Lock | None]:
    """Remove each legacy path of `previous` that `legacy` no longer names, when the file is still
    the one that the lock hashed. Returns the changes and `previous` without those paths."""
    if previous is None:
        return 0, None
    dropped = [rel for rel in sorted(previous.legacy) if rel not in legacy]
    changes = 0
    for rel in dropped:
        path = root / rel
        if path.is_symlink() or not path.is_file():
            continue
        if sha256(path.read_bytes()) == previous.files.get(rel):
            remove(root, rel)
            out(f"removed {rel}")
            changes += 1
        else:
            out(f"kept {rel}: it changed after the install, so it is no shim of {LEGACY_KEY}")
    files = {rel: digest for rel, digest in previous.files.items() if rel not in dropped}
    return changes, dataclasses.replace(previous, files=files)


def legacy_lines(root: Path) -> list[str]:
    """One line per legacy path of the lock that no settings file of the checkout or of its
    worktrees names."""
    lock = require_lock(root)
    settings = [root / registry.SETTINGS_FILE]
    settings += sorted((root / ".claude" / "worktrees").glob(f"*/{registry.SETTINGS_FILE}"))
    texts = [path.read_text(encoding="utf-8") for path in settings if path.is_file()]
    lines = []
    for rel in sorted(lock.legacy):
        # The path alone or at the end of a longer path, such as `"$CLAUDE_PROJECT_DIR"/<rel>` or
        # an absolute one. A match too many keeps the entry, which is the safe side.
        word = re.compile(r"(?<![\w.-])" + re.escape(rel) + r"(?![\w./-])")
        if not any(word.search(text) for text in texts):
            lines.append(f"legacy hook {rel} is named by no settings file")
    return lines


def install_project(
    root: Path,
    cfg: Config,
    package_root: Path,
    manifest_files: Sequence[Path],
    out: Out,
    *,
    replace: bool = False,
) -> int:
    """Install the package and each extra manifest into the project at `root`.

    Returns the number of changes. A second install with no change returns 0. An install over
    a project copy of a harness file refuses and writes nothing, unless `replace` is set.
    """
    package = read_manifest(package_root / MANIFEST_FILE, name=PACKAGE_NAME, extra=False)
    extras = [read_manifest(f, extra=True) for f in manifest_files]
    manifests = order([package, *extras])
    previous = read_lock(root / LOCK_FILE)
    plan = plan_for(root, cfg, manifests)
    mode, cap = global_hooks(cfg), rule_cap(cfg)
    # Read before the first write, so another value refuses the install with no file written.
    cfg.get("harness.agentsSkills")
    legacy = legacy_hooks(cfg)
    files = merge(
        engine_files(package_root, ENGINE_PARTS),
        plan.files,
        dispatcher_files(package_root, plan),
        extra_manifest_files(extras),
    )
    contents = read_all(files)
    # Built before the first write: they refuse a project folder that the Codex command cannot
    # name, and a hook file that is not valid JSON.
    codex_before = _read(root / registry.CODEX_FILE)
    settings_before = _read(root / registry.SETTINGS_FILE)
    codex_text = registry.codex_file(codex_before, plan, root)
    settings_text = registry.settings_file(settings_before, plan)
    called = registry.hook_scripts(settings_before) | registry.hook_scripts(codex_before)
    retired, retiring = retired_hooks(root, called, previous, contents)
    # A retired hook is a locked file like every other one from here on.
    contents.update(retired_contents(retired, previous))
    fixed = (*HOOK_FILES, registry.AGENTS_FILE, registry.GITIGNORE_FILE, CONFIG_FILE.as_posix())
    shims = legacy_contents(legacy, plan, {*contents, *fixed, LOCK_FILE})
    changes = _take_over(root, project_copies(root, contents, previous, plan), replace, out)
    # The config table is the consent to write over the old hook file at each legacy path.
    contents.update(shims)
    changes += _retire(root, contents, retiring, out)
    dropped, kept = _drop_legacy(root, legacy, previous, out)
    changes += dropped + apply_files(root, contents, kept, out)

    regs = registries(root, cfg, plan, previous)
    for rel in sorted(set(previous.links) - set(regs.links) if previous else ()):
        if remove(root, rel):
            out(f"removed {rel}")
            changes += 1
    for rel, target in regs.links.items():
        changes += _link(root, rel, target, out)

    texts = {
        registry.SETTINGS_FILE: settings_text,
        registry.CODEX_FILE: codex_text,
        registry.AGENTS_FILE: registry.with_agents_block(
            _read(root / registry.AGENTS_FILE), regs.agents_block
        ),
        registry.GITIGNORE_FILE: registry.with_ignored(_read(root / registry.GITIGNORE_FILE)),
    }
    for rel, text in texts.items():
        changes += write_text(root, rel, text, out)
    if not (root / CONFIG_FILE).exists():
        changes += write_text(root, CONFIG_FILE.as_posix(), STARTER_CONFIG, out)
    if plan.githooks:
        changes += _set_hooks_path(root, out)
        changes += _set_receive(root, out)
        changes += _set_global_hooks(root, mode, out)

    lock = Lock(
        version=__version__,
        mode="project",
        manifests=[{"name": m.name, "file": installed_manifest(m)} for m in manifests],
        files={rel: sha256(c.data) for rel, c in contents.items()},
        executable=[rel for rel, c in contents.items() if c.executable],
        skills=[s.id for s in plan.skills],
        links=list(regs.links),
        adapters=adapter_hashes(root, plan),
        scoped=scoped_hashes(cfg, plan),
        retired=retired,
        legacy=legacy,
        always_loaded=always_loaded(root)[2],
    )
    if write_text(root, LOCK_FILE, lock.to_text(), lambda _line: None):
        changes += 1
    # Information only: the project removes an old copy itself (docs/install.md).
    for line in [*likely_duplicates(root, plan), *machine_paths(cfg)]:
        out(line)
    if retiring:
        out(retired_hooks_line(retiring))
    out(always_loaded_line(root, cap, previous.always_loaded if previous else None))
    out(
        f"ah install: {len(plan.hooks)} hooks, {len(plan.rules)} rules, {len(plan.skills)} skills,"
        f" {len(plan.githooks)} git hooks; "
        + ("nothing changed" if changes == 0 else f"{changes} changes")
    )
    return changes


def installed_manifest(m: Manifest) -> str:
    if not m.extra:
        return f"{ENGINE_DIR}/{MANIFEST_FILE}"
    return f"{EXTRA_DIR}/{m.name}/{MANIFEST_FILE}"


def _link(root: Path, rel: str, target: str, out: Out) -> int:
    path = root / rel
    state = link_state(path)
    if state == target:
        return 0
    if state == "":
        raise HarnessError(f"{rel} is a file or folder, not a link; move it to {target}")
    if state is not None:
        path.unlink()
    path.parent.mkdir(parents=True, exist_ok=True)
    path.symlink_to(target)
    out(f"linked {rel}")
    return 1


def installed_manifests(root: Path, lock: Lock) -> list[Manifest]:
    """The manifests that the lock names, read from their installed copies."""
    out = []
    for entry in lock.manifests:
        name, file = entry.get("name", ""), entry.get("file", "")
        out.append(
            read_manifest(root / file, name=name, extra=name != PACKAGE_NAME, check_files=False)
        )
    return out


# The folder of every rule file that Claude Code loads. The harness owns only `RULE_DIR` in it.
PROJECT_RULE_DIR = ".claude/rules"

# The hook files that a project also edits. The check reads them as JSON, so the layout of a
# hand-written project hook is no difference.
HOOK_FILES = (registry.SETTINGS_FILE, registry.CODEX_FILE)


def _same_json(current: str, expected: str) -> bool:
    try:
        return bool(json.loads(current) == json.loads(expected))
    except json.JSONDecodeError:
        return False


def project_hooks(root: Path) -> list[str]:
    """One line per project hook in the two hook files: an entry that no manifest declares."""
    lines = []
    for rel in HOOK_FILES:
        for event, groups in registry.project_entries(_read(root / rel), rel).items():
            for group in groups:
                matcher = group.get("matcher", "-") if isinstance(group, dict) else "-"
                entries = group.get("hooks") if isinstance(group, dict) else None
                for entry in entries if isinstance(entries, list) else [group]:
                    command = entry.get("command") if isinstance(entry, dict) else None
                    lines.append(
                        f"{rel} {event} {matcher}: a project hook that no manifest declares:"
                        f" {command if isinstance(command, str) else json.dumps(entry)}"
                    )
    return lines


def _script_stem(word: str) -> str | None:
    """The file name of a script word without its suffix, or None for a word that is no script."""
    name = word.strip("\"'").rsplit("/", 1)[-1]
    stem, dot, suffix = name.rpartition(".")
    return stem if dot and f".{suffix}" in INTERPRETERS and stem else None


def likely_duplicates(root: Path, plan: Plan) -> list[str]:
    """One line per project hook or skill that likely duplicates a harness one.

    A project hook entry is a likely duplicate when a word of its command is a script with the
    file name of a harness hook script, suffix aside. A project skill is one when its folder name
    is a harness skill name without the `lw-` prefix.
    """
    hooks = {_script_stem(h.script): h.id for h in plan.hooks}
    lines = []
    for rel in HOOK_FILES:
        for event, groups in registry.project_entries(_read(root / rel), rel).items():
            for group in groups:
                if not isinstance(group, dict) or not isinstance(group.get("hooks"), list):
                    continue
                for entry in group["hooks"]:
                    command = entry.get("command") if isinstance(entry, dict) else None
                    if not isinstance(command, str):
                        continue
                    for word in command.split():
                        hook_id = hooks.get(_script_stem(word))
                        if hook_id is None:
                            continue
                        name = word.strip("\"'").rsplit("/", 1)[-1]
                        lines.append(
                            f"{rel} {event} {group.get('matcher', '-')}: a likely duplicate of"
                            f" the harness hook {hook_id} (same script name {name}): {command}"
                        )
                        break
    planned = {s.id for s in plan.skills}
    for name in list_skill_dirs(root):
        if name not in planned and f"lw-{name}" in planned:
            lines.append(f"{SKILL_DIR}/{name}: a likely duplicate of the harness skill lw-{name}")
    return lines


def machine_paths(cfg: Config) -> list[str]:
    """A warning per absolute or `~/` entry of `harness.workspace.repos`: it names one machine."""
    repos = cfg.get("harness.workspace.repos")
    return [
        f"warning: {CONFIG_FILE.as_posix()} harness.workspace.repos: {entry} is a path of this"
        " machine; write it relative to the main checkout, such as ../*"
        for entry in (repos if isinstance(repos, list) else [])
        if isinstance(entry, str) and (entry.startswith("~") or Path(entry).is_absolute())
    ]


def duplicate_lines(root: Path, cfg: Config) -> list[str]:
    """The likely duplicates of an installed project, from the manifests that the lock names."""
    lock = require_lock(root)
    if any(not (root / m.get("file", "")).is_file() for m in lock.manifests):
        return []
    return likely_duplicates(root, plan_for(root, cfg, installed_manifests(root, lock)))


def rule_sizes(root: Path) -> list[tuple[str, int, int]]:
    """Each installed rule with its line count and character count, sorted by path."""
    lock = require_lock(root)
    installed = sorted(rel for rel in lock.files if rel.startswith(f"{RULE_DIR}/"))
    return [_size(root, rel) for rel in installed]


def project_rule_sizes(root: Path) -> list[tuple[str, int, int]]:
    """Each rule file of the project: a `.md` file under `.claude/rules/` outside the harness
    folder, which Claude Code loads too. Sorted by path."""
    folder = root / PROJECT_RULE_DIR
    if not folder.is_dir():
        return []
    found = (path.relative_to(root).as_posix() for path in folder.rglob("*.md") if path.is_file())
    own = sorted(rel for rel in found if not rel.startswith(f"{RULE_DIR}/"))
    return [_size(root, rel) for rel in own]


def always_loaded(root: Path) -> tuple[int, int, int]:
    """The count, the characters and the bytes of the rule files that Claude Code loads in every
    session: each `.md` file under `.claude/rules/` whose front matter holds no `paths:` key."""
    folder = root / PROJECT_RULE_DIR
    files = chars = size = 0
    for path in sorted(folder.rglob("*.md")) if folder.is_dir() else []:
        if not path.is_file():
            continue
        data = path.read_bytes()
        text = data.decode("utf-8")
        if is_always_loaded(text):
            files, chars, size = files + 1, chars + len(text), size + len(data)
    return files, chars, size


def always_loaded_line(root: Path, cap: int, since: int | None = None) -> str:
    """The size line of the always-loaded rules. `since` is the byte total of the last install:
    a change against it shows in the line."""
    files, chars, size = always_loaded(root)
    line = f"always-loaded rules: {files} files {chars} chars"
    if since is not None and size != since:
        line = f"{line} ({size - since:+d} since the last install)"
    if cap == 0:
        return line
    return f"{line}, over the cap {cap}" if chars > cap else f"{line}, cap {cap}"


def over_cap(root: Path, cap: int) -> str | None:
    """Why the always-loaded rule text fails the check, or None when it is under the cap."""
    chars = always_loaded(root)[1]
    if cap == 0 or chars <= cap:
        return None
    return (
        f"the always-loaded rules hold {chars} characters, over harness.rules.maxChars {cap}."
        " Three ways down: leave a rule out with harness.disable, scope a rule with"
        " [harness.rules.paths], or replace a rule body with a rule adapter"
    )


def _size(root: Path, rel: str) -> tuple[str, int, int]:
    text = (root / rel).read_text(encoding="utf-8")
    return rel, len(text.splitlines()), len(text)


def require_lock(root: Path) -> Lock:
    lock = read_lock(root / LOCK_FILE)
    if lock is None:
        raise HarnessError(f"{root} has no project install; run ah install --project")
    return lock


def check_project(root: Path, cfg: Config, *, git_config: bool = True) -> list[tuple[str, str]]:
    """Each installed file and registry that differs, as (path, kind), sorted by path.

    A kind is `missing`, `edited`, `extra`, `mode` (no longer executable) or `differs` (a
    registry that differs from the installed manifests). Without `git_config`, the two settings
    of the repository config are not checked: a fresh clone holds neither.
    """
    lock = require_lock(root)
    owned = [ENGINE_DIR, RULE_DIR, *(f"{SKILL_DIR}/{s}" for s in lock.skills)]
    diffs = [d for d in file_differences(root, lock, owned) if d[0] != LOCK_FILE]
    # Without every installed manifest, the registries cannot be rebuilt. The lock names the
    # missing manifest, so the file differences already report it.
    if any(not (root / m.get("file", "")).is_file() for m in lock.manifests):
        return sorted(diffs)
    plan = plan_for(root, cfg, installed_manifests(root, lock))
    mode = global_hooks(cfg)
    recorded = (
        (adapter_hashes(root, plan), lock.adapters),
        (scoped_hashes(cfg, plan), lock.scoped),
        (legacy_hooks(cfg), lock.legacy),
    )
    for now, then in recorded:
        for rel in sorted(set(now) | set(then)):
            if now.get(rel) != then.get(rel):
                diffs.append((rel, "stale"))
    regs = registries(root, cfg, plan, lock, from_lock=True)
    expected = {
        registry.SETTINGS_FILE: registry.settings_file(_read(root / registry.SETTINGS_FILE), plan),
        registry.CODEX_FILE: registry.codex_file(_read(root / registry.CODEX_FILE), plan, root),
        registry.AGENTS_FILE: registry.with_agents_block(
            _read(root / registry.AGENTS_FILE), regs.agents_block
        ),
        registry.GITIGNORE_FILE: registry.with_ignored(_read(root / registry.GITIGNORE_FILE)),
    }
    for rel, text in expected.items():
        current = _read(root / rel)
        if current is None:
            diffs.append((rel, "missing"))
        elif current != text and not (rel in HOOK_FILES and _same_json(current, text)):
            diffs.append((rel, "differs"))
    for rel, target in regs.links.items():
        state = link_state(root / rel)
        if state is None:
            diffs.append((rel, "missing"))
        elif state != target:
            diffs.append((rel, "differs"))
    for rel in lock.links:
        if rel not in regs.links and link_state(root / rel) is not None:
            diffs.append((rel, "extra"))
    if not git_config:
        return sorted(diffs)
    # The install leaves core.hooksPath unset outside a git repository, so the check does too.
    is_repo = _git(root, "rev-parse", "--git-dir").returncode == 0
    if plan.githooks and is_repo and hooks_path(root) is None:
        diffs.append(("core.hooksPath", "missing"))
    # An unset key is `run` to the dispatcher.
    if plan.githooks and is_repo and (_stored_global_hooks(root) or "run") != mode:
        diffs.append((GLOBAL_HOOKS_KEY, "differs"))
    return sorted(diffs)
