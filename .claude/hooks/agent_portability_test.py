"""Exercise every ported hook's decisions in disposable repositories.

Run: python3 .claude/hooks/agent_portability_test.py
"""

from __future__ import annotations

import json
import os
import shlex
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

# The file's own checkout, not the caller's cwd. From another directory, `git rev-parse` names
# that tree, and a worktree made before these hooks landed holds none of them.
ROOT = Path(__file__).resolve().parents[2]
HOOKS = ROOT / ".claude/hooks"
GUARD = HOOKS / "workspace-guard.py"


def run_hook(argv: list[str], payload: dict, cwd: Path, env: dict | None = None) -> subprocess.CompletedProcess:
    return subprocess.run(
        argv,
        input=json.dumps(payload),
        capture_output=True,
        text=True,
        check=False,
        cwd=cwd,
        env={**os.environ, **(env or {})},
    )


def verdict(result: subprocess.CompletedProcess) -> str:
    """A PreToolUse hook says nothing to allow, and prints a deny decision to refuse."""
    if result.returncode != 0:
        raise AssertionError(f"hook exited {result.returncode}: {result.stderr}")
    if not result.stdout.strip():
        return "allow"
    return json.loads(result.stdout)["hookSpecificOutput"]["permissionDecision"]


class Checkouts(unittest.TestCase):
    """A shared checkout on main and one worktree on `task`, the layout devbox runs."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.shared = Path(self.tmp.name) / "shared checkout"
        self.shared.mkdir()
        self.git(self.shared, "init", "-q", "-b", "main")
        self.git(self.shared, "config", "user.email", "test@example.invalid")
        self.git(self.shared, "config", "user.name", "Test")
        self.git(self.shared, "commit", "-q", "--allow-empty", "-m", "initial")
        self.own = self.shared / ".claude/worktrees/own"
        self.git(self.shared, "worktree", "add", "-q", "-b", "task", str(self.own))

    def git(self, cwd, *args):
        return subprocess.run(["git", "-C", str(cwd), *args], capture_output=True, text=True, check=True)


class WorkspaceGuard(Checkouts):
    def decision(self, command, cwd=None):
        at = cwd or self.own
        payload = {"cwd": str(at), "tool_name": "Bash", "tool_input": {"command": command}}
        env = {"WORKSPACE_GUARD_REPO": str(self.shared)}
        return verdict(run_hook([sys.executable, str(GUARD)], payload, at, env))

    def test_a_repository_that_is_not_the_protected_one_is_exempt(self):
        scratch = Path(self.tmp.name) / "scratch clone"
        scratch.mkdir()
        self.git(scratch, "init", "-q", "-b", "main")
        repo = shlex.quote(str(scratch))
        fresh = shlex.quote(str(Path(self.tmp.name) / "not yet a repository"))
        for command in (
            f"git -C {repo} add -A",
            f"git -C {repo} rm -rq .",
            f"TZ=UTC git -C {repo} -c user.name=org -c user.email=org@example.invalid commit -m release",
            f"git -C {repo} stash",
            f"git -C {repo} reset --hard",
            f"git -C {fresh} init -q",
        ):
            with self.subTest(command=command):
                self.assertEqual(self.decision(command), "allow")

    def test_skill_steps_in_the_protected_repository(self):
        shared = shlex.quote(str(self.shared))
        allowed = (
            f"TZ=UTC git -C {shared} tag -a v1.0.0 -m release HEAD",
            f"git -C {shared} worktree remove {shlex.quote(str(self.shared / '.claude/worktrees/old'))}",
            f"git -C {shared} branch -d merged-branch",
            f"git -C {shared} symbolic-ref --short HEAD",
            f"git -C {shared} cherry main task",
            f"git -C {shared} push origin main refs/tags/v1.0.0",
            "TZ=UTC git log -1",
        )
        denied = (
            f"git -C {shared} tag -f v1.0.0 HEAD",
            f"git -C {shared} tag -d v1.0.0",
            f"git -C {shared} branch -D unmerged-branch",
            f"git -C {shared} branch -d --force unmerged-branch",
            f"git -C {shared} symbolic-ref HEAD refs/heads/other",
            "TZ=UTC git stash",
            f"GIT_SSH_COMMAND='ssh -o BatchMode=yes' git -C {shared} reset --hard",
            f'A=1 B=2 bash -c "git -C {shared} commit -m bad"',
            f'bash -c "TZ=UTC git -C {shared} commit -m bad"',
        )
        for command in allowed:
            with self.subTest(command=command):
                self.assertEqual(self.decision(command), "allow")
        for command in denied:
            with self.subTest(command=command):
                self.assertEqual(self.decision(command), "deny")

    def test_shared_mutations_are_refused_with_git_options_and_shell_cwd(self):
        shared = shlex.quote(str(self.shared))
        for command in (
            f"git -C {shared} switch other",
            f"git -C {shared} reset --hard HEAD",
            f"git --no-pager -C {shared} add file",
            f"cd {shared} && git checkout other",
            f"git -C {shared} commit -m bad",
            f"git -C {shared} merge task",
            "git update-ref refs/heads/main HEAD",
            "git -c color.ui=false branch -f main HEAD",
            "git -c core.hooksPath=/dev/null commit -m bad",
            "git config core.hooksPath .githooks",
            "git stash",
            "git add -A",
            "git push . HEAD:main",
            "git push --all origin",
            "git push --mirror origin",
            "git worktree remove --force ../other",
            f'bash -c "git -C {shared} reset --hard"',
        ):
            with self.subTest(command=command):
                self.assertEqual(self.decision(command), "deny")

    def test_reads_and_own_named_changes_are_allowed(self):
        shared = shlex.quote(str(self.shared))
        for command in (
            f"git -C {shared} status --short",
            f"git -C {shared} diff",
            "git add owned.txt",
            "git commit -m fix",
            "git merge main",
            "git push origin task",
            "echo git stash",
            "bash tests/run-tests.sh",
            "git worktree list --porcelain",
            "git config --get core.hooksPath",
        ):
            with self.subTest(command=command):
                self.assertEqual(self.decision(command), "allow")

    def test_the_land_form_writes_the_shared_checkout(self):
        shared = shlex.quote(str(self.shared))
        self.assertEqual(self.decision(f"git -C {shared} merge --ff-only task"), "allow")

    def test_a_session_in_the_shared_checkout_commits_there_but_not_into_a_worktree(self):
        own = shlex.quote(str(self.own))
        self.assertEqual(self.decision("git commit -m fix", self.shared), "allow")
        self.assertEqual(self.decision(f"git -C {own} commit -m bad", self.shared), "deny")
        self.assertEqual(self.decision("git stash", self.shared), "deny")

    def test_worktree_creation_uses_the_shared_repository_location(self):
        good = shlex.quote(str(self.shared / ".claude/worktrees/second"))
        bad = shlex.quote(str(self.shared.parent / "outside"))
        self.assertEqual(self.decision(f"git worktree add -b second {good}", self.shared), "allow")
        self.assertEqual(self.decision(f"git worktree add -b second {bad}", self.shared), "deny")


class ForeignBranchMoves(Checkouts):
    def decision(self, command, cwd):
        payload = {"cwd": str(cwd), "tool_name": "Bash", "tool_input": {"command": command}}
        return verdict(run_hook(["bash", str(HOOKS / "deny-foreign-branch-moves.sh")], payload, cwd))

    def test_a_branch_checked_out_elsewhere_is_not_moved_alone(self):
        self.assertEqual(self.decision("git branch -f task HEAD", self.shared), "deny")
        self.assertEqual(self.decision("git update-ref refs/heads/main HEAD", self.own), "deny")
        self.assertEqual(self.decision("git push --force . HEAD:main", self.own), "deny")

    def test_a_branch_nobody_holds_and_a_read_pass(self):
        self.assertEqual(self.decision("git branch -f spare HEAD", self.shared), "allow")
        self.assertEqual(self.decision("git status", self.shared), "allow")


class CredentialReads(unittest.TestCase):
    def bash(self, hook, command):
        payload = {"tool_name": "Bash", "tool_input": {"command": command}}
        return verdict(run_hook(["bash", str(HOOKS / hook)], payload, ROOT))

    def test_deny_env_reads_refuses_any_command_naming_a_production_file(self):
        self.assertEqual(self.bash("deny-env-reads.sh", "cat .env.production"), "deny")
        self.assertEqual(self.bash("deny-env-reads.sh", "source deploy.secret"), "deny")
        self.assertEqual(self.bash("deny-env-reads.sh", "cat .env.production.example"), "allow")
        self.assertEqual(self.bash("deny-env-reads.sh", "ls -la"), "allow")
        payload = {"tool_name": "Read", "tool_input": {"file_path": str(ROOT / ".env.production")}}
        self.assertEqual(verdict(run_hook(["bash", str(HOOKS / "deny-env-reads.sh")], payload, ROOT)), "deny")

    def test_bash_read_guard_refuses_a_reader_on_a_credential_file(self):
        for command in (
            "cat .env.local",
            "head -5 ../consumer/.devbox.env",
            "grep KEY ~/.ssh/id_ed25519",
            "ssh devbox-host sudo cat /etc/devbox/pgpassword",
            "ssh devbox-host 'sudo cat /etc/devbox/pgpassword.new'",
            "ssh devbox-host bash <<'EOF'\nsudo head -c 4 /etc/devbox/pgpassword\nEOF",
            "scp devbox-host:/etc/devbox/pgpassword .",
            "docker exec ws cat /run/secrets/pgpassword",
        ):
            with self.subTest(command=command):
                self.assertEqual(self.bash("bash-read-guard.sh", command), "deny")

    def test_bash_read_guard_passes_examples_code_search_and_an_existence_proof(self):
        for command in (
            "cat .devbox.env.example",
            "grep -rn pgpassword server/",
            "ssh devbox-host sudo test -s /etc/devbox/pgpassword",
            "bash tests/run-tests.sh",
            "git commit -F - <<'EOF'\nfix: cat .env.local is refused\nEOF",
        ):
            with self.subTest(command=command):
                self.assertEqual(self.bash("bash-read-guard.sh", command), "allow")


class ContextHooks(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.project = Path(self.tmp.name)
        self.env = {"CLAUDE_PROJECT_DIR": str(ROOT), "TMPDIR": str(self.project)}

    def test_the_memory_index_is_injected_once_per_session(self):
        index = self.project / ".claude/memory/memory.md"
        index.parent.mkdir(parents=True)
        index.write_text("| `fact.md` | a fact |\n")
        env = {**self.env, "CLAUDE_PROJECT_DIR": str(self.project), "CLAUDE_CODE_SESSION_ID": "portability"}
        script = [sys.executable, str(HOOKS / "inject-memory.py"), "SessionStart"]
        payload = {"session_id": "portability"}
        first = run_hook(script, payload, self.project, env)
        context = json.loads(first.stdout)["hookSpecificOutput"]["additionalContext"]
        self.assertIn("fact.md", context)
        self.assertEqual(run_hook(script, payload, self.project, env).stdout, "")

    def test_prompt_directives_expand_a_flag_and_leave_a_plain_prompt(self):
        script = ["bash", str(HOOKS / "prompt-directives.sh")]
        flagged = run_hook(script, {"prompt": "check the pool -u"}, ROOT, self.env)
        context = json.loads(flagged.stdout)["hookSpecificOutput"]["additionalContext"]
        self.assertIn("maximum amount of reasoning", context)
        self.assertEqual(run_hook(script, {"prompt": "check the pool"}, ROOT, self.env).stdout, "")

    def test_goal_spec_stop_is_silent_without_the_audit_module(self):
        script = ["bash", str(HOOKS / "goal-spec.sh"), "Stop"]
        payload = {"session_id": "portability", "cwd": str(self.project)}
        result = run_hook(script, payload, self.project, {"CLAUDE_PROJECT_DIR": str(self.project)})
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, "", ""))


class Registration(unittest.TestCase):
    def test_settings_register_every_ported_hook(self):
        settings = json.loads((ROOT / ".claude/settings.json").read_text())
        commands = [h["command"] for groups in settings["hooks"].values() for g in groups for h in g["hooks"]]
        for hook in (
            "workspace-guard.py",
            "load-memory.sh",
            "bash-read-guard.sh",
            "deny-foreign-branch-moves.sh",
            "deny-env-reads.sh",
            "prompt-directives.sh",
            "goal-spec.sh",
        ):
            with self.subTest(hook=hook):
                self.assertTrue(any(hook in command for command in commands))
                self.assertTrue((HOOKS / hook).is_file())


if __name__ == "__main__":
    unittest.main()
