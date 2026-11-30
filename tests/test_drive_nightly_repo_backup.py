# File: /Users/liborballaty/LocalProjects/GitHubProjectsDocuments/llamaCPPManager/tests/test_drive_nightly_repo_backup.py
# Description: Hermetic tests for scripts/drive-nightly-repo-backup.sh. Every test builds throwaway
#              test-repo-drive-backup-<random> repos (git config aidev.testRepo=true) under tmp_path and
#              points the script at a temporary destination, state, log and staging dir. No real repo,
#              no Google Drive, no live state is touched.
# Author: Libor Ballaty <libor@arionetworks.com>, with Claude Opus 5.5 (llamacppmanager-lead-c5aba2, gfc-2026-11-28-drive-nightly)
# Created: 2026-11-28

import json
import os
import secrets
import subprocess
import time
from pathlib import Path

import pytest

SCRIPT = Path(os.environ.get(
    "DNRB_SCRIPT_UNDER_TEST",
    Path(__file__).resolve().parent.parent / "scripts" / "drive-nightly-repo-backup.sh",
))
REAL_TAR = "/usr/bin/tar"
ZSTD = "/opt/homebrew/bin/zstd"
STRIP = ("FLEET_ID", "QUEUECTL_AGENT", "AGENT_NAME", "AIDEV_ORCH_REPO", "GIT_DIR", "GIT_WORK_TREE")


def git(cwd, *args):
    r = subprocess.run(["git", *args], cwd=cwd, capture_output=True, text=True)
    if r.returncode != 0:
        raise AssertionError(f"git {' '.join(args)} failed in {cwd}: {r.stdout}{r.stderr}")
    return r.stdout


class Env:
    def __init__(self, tmp: Path):
        self.tmp = tmp
        self.home = tmp / "home"
        self.root = tmp / "roots" / "repos"
        self.dotfiles = tmp / "roots" / "test-repo-drive-backup-dotfiles"
        self.dest = tmp / "dest"
        self.state = tmp / "state"
        self.logs = tmp / "logs"
        self.staging = tmp / "staging"
        for d in (self.home, self.root):
            d.mkdir(parents=True, exist_ok=True)
        self.vars = {
            "DNRB_ROOTS": f"repos={self.root}",
            "DNRB_DOTFILES": str(self.dotfiles),
            "DNRB_DOTFILES_MODE": "off",
            "DNRB_DEST": str(self.dest),
            "DNRB_REQUIRE_CLOUDSTORAGE": "0",
            "DNRB_STATE_DIR": str(self.state),
            "DNRB_LOG_DIR": str(self.logs),
            "DNRB_STAGING": str(self.staging),
            "DNRB_DRIVE_CHECK": "true",
            "DNRB_MIN_FREE_GB": "1",
            "DNRB_NOTIFY": "0",
            "DNRB_NOW_HOUR": "02",
        }

    def run(self, *args, **overrides):
        env = {k: v for k, v in os.environ.items() if k not in STRIP}
        env.update({
            "HOME": str(self.home),
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.invalid",
            "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.invalid",
        })
        env.update(self.vars)
        env.update({k: str(v) for k, v in overrides.items()})
        return subprocess.run(["/bin/bash", str(SCRIPT), *args], env=env, capture_output=True, text=True, timeout=120)

    def make_repo(self, parent=None, name=None):
        parent = parent or self.root
        name = name or f"test-repo-drive-backup-{secrets.token_hex(4)}"
        repo = parent / name
        repo.mkdir(parents=True)
        git(repo, "init", "-q", "-b", "main")
        git(repo, "config", "aidev.testRepo", "true")
        git(repo, "config", "user.name", "t")
        git(repo, "config", "user.email", "t@example.invalid")
        (repo / "a.txt").write_text("alpha\n")
        git(repo, "add", "a.txt")
        git(repo, "commit", "-q", "-m", "init")
        return repo

    def archive(self, label, name):
        return self.dest / label / f"{name}.tar.zst"

    def members(self, label, name):
        out = subprocess.run(f"{ZSTD} -q -dc '{self.archive(label, name)}' | {REAL_TAR} -tf -",
                             shell=True, check=True, capture_output=True, text=True).stdout
        return {m.rstrip("/") for m in out.splitlines()}

    def log_text(self):
        return "".join(p.read_text() for p in self.logs.glob("*.log"))


@pytest.fixture
def e(tmp_path):
    return Env(tmp_path)


def test_first_run_archives_tracked_untracked_and_git_but_not_ignored_or_secrets(e):
    repo = e.make_repo()
    (repo / ".gitignore").write_text("data/\n")
    (repo / "data").mkdir()
    (repo / "data" / "big.bin").write_bytes(b"x" * 1000)
    (repo / "new.txt").write_text("untracked\n")
    (repo / ".env").write_text("SECRET=1\n")
    (repo / ".env.example").write_text("SECRET=\n")
    (repo / "key.pem").write_text("-----BEGIN-----\n")
    r = e.run()
    assert r.returncode == 0, r.stdout + r.stderr
    m = e.members("repos", repo.name)
    assert {"a.txt", "new.txt", ".gitignore", ".env.example", ".git/HEAD"} <= m
    assert not {"data/big.bin", ".env", "key.pem"} & m
    assert "secret_like_skipped=2" in e.log_text()


def test_restore_roundtrip_matches_source(e, tmp_path):
    repo = e.make_repo()
    (repo / "dir").mkdir()
    (repo / "dir" / "b.txt").write_text("bravo\n")
    assert e.run().returncode == 0
    out = tmp_path / "restore"
    out.mkdir()
    subprocess.run(f"{ZSTD} -q -dc '{e.archive('repos', repo.name)}' | {REAL_TAR} -xf - -C '{out}'",
                   shell=True, check=True)
    assert (out / "a.txt").read_text() == "alpha\n"
    assert (out / "dir" / "b.txt").read_text() == "bravo\n"
    assert git(out, "log", "--oneline").strip().endswith("init")


def test_unchanged_repo_is_skipped(e):
    repo = e.make_repo()
    assert e.run().returncode == 0
    before = e.archive("repos", repo.name).stat().st_mtime_ns
    r = e.run()
    assert r.returncode == 0
    assert "SKIP unchanged" in r.stdout
    assert e.archive("repos", repo.name).stat().st_mtime_ns == before


def test_commit_triggers_rearchive(e):
    repo = e.make_repo()
    assert e.run().returncode == 0
    (repo / "a.txt").write_text("changed\n")
    git(repo, "commit", "-qam", "change")
    r = e.run()
    assert "INFO archived" in r.stdout


def test_second_edit_of_already_modified_file_triggers_rearchive(e):
    repo = e.make_repo()
    (repo / "a.txt").write_text("edit one\n")
    assert e.run().returncode == 0
    (repo / "a.txt").write_text("edit number two\n")
    os.utime(repo / "a.txt", (time.time() + 5, time.time() + 5))
    r = e.run()
    assert "INFO archived" in r.stdout


def test_worktree_archive_has_no_git_dir(e):
    repo = e.make_repo(parent=e.tmp / "elsewhere")
    wt = e.root / f"test-repo-drive-backup-wt-{secrets.token_hex(3)}"
    git(repo, "worktree", "add", "-q", str(wt), "-b", "wtbranch")
    assert e.run().returncode == 0
    m = e.members("repos", wt.name)
    assert "a.txt" in m
    assert not any(x == ".git" or x.startswith(".git/") for x in m)


def test_untracked_nested_repo_is_expanded_with_its_own_ignore_rules(e):
    repo = e.make_repo()
    nested = e.make_repo(parent=repo, name="test-repo-drive-backup-nested")
    (nested / ".gitignore").write_text("node_modules/\nsecrets.yaml\n")
    (nested / "node_modules").mkdir()
    (nested / "node_modules" / "x.js").write_text("x")
    (nested / "secrets.yaml").write_text("token: x\n")
    (nested / "notes.md").write_text("n\n")
    r = e.run()
    assert r.returncode == 0, r.stdout + r.stderr
    m = e.members("repos", repo.name)
    assert {f"{nested.name}/a.txt", f"{nested.name}/notes.md", f"{nested.name}/.git/HEAD"} <= m
    assert f"{nested.name}/node_modules/x.js" not in m
    assert f"{nested.name}/secrets.yaml" not in m


def test_nested_repo_git_history_kept_whole_even_with_secret_like_ref_names(e):
    repo = e.make_repo()
    nested = e.make_repo(parent=repo, name="test-repo-drive-backup-nestedref")
    git(nested, "tag", "deploy.key")
    r = e.run()
    assert r.returncode == 0, r.stdout + r.stderr
    assert f"{nested.name}/.git/refs/tags/deploy.key" in e.members("repos", repo.name)


def test_git_failure_leaves_no_staging_leftovers(e):
    repo = e.make_repo()
    (repo / ".git" / "index").write_bytes(b"corrupt index")
    assert e.run().returncode == 2
    assert list(e.staging.glob("*")) == []


def test_empty_submodule_gitlink_does_not_break_count(e):
    repo = e.make_repo()
    sha = git(repo, "rev-parse", "HEAD").strip()
    (repo / "emptysub").mkdir()
    git(repo, "update-index", "--add", "--cacheinfo", f"160000,{sha},emptysub")
    git(repo, "commit", "-qm", "add gitlink")
    r = e.run()
    assert r.returncode == 0, r.stdout + r.stderr
    assert "archive-count-mismatch" not in r.stdout
    assert e.archive("repos", repo.name).exists()


def test_plain_folder_excludes_heavy_dirs_and_secrets(e):
    plain = e.root / "plainfolder"
    (plain / "node_modules" / "pkg").mkdir(parents=True)
    (plain / "node_modules" / "pkg" / "index.js").write_text("x")
    (plain / "notes.md").write_text("n")
    (plain / "id_rsa").write_text("k")
    assert e.run().returncode == 0
    m = e.members("repos", "plainfolder")
    assert m == {"notes.md"}


def test_drive_not_running_skips_with_exit_3(e):
    e.make_repo()
    r = e.run(DNRB_DRIVE_CHECK="false")
    assert r.returncode == 3
    assert "SKIP precondition subject=drive" in r.stdout
    assert not e.dest.exists() or not any(e.dest.rglob("*.tar.zst"))
    assert json.loads((e.logs / "last-run.json").read_text())["status"] == "skipped-precondition"


def test_low_disk_skips_with_exit_3(e):
    e.make_repo()
    r = e.run(DNRB_MIN_FREE_GB="999999")
    assert r.returncode == 3
    assert "precondition subject=disk" in r.stdout


def test_destination_outside_cloudstorage_refused_when_required(e):
    e.make_repo()
    r = e.run(DNRB_REQUIRE_CLOUDSTORAGE="1")
    assert r.returncode == 3
    assert "precondition subject=dest" in r.stdout


def test_live_lock_skips(e):
    e.make_repo()
    (e.state / "lock").mkdir(parents=True)
    holder = subprocess.Popen(["/bin/bash", "-c", "exec -a drive-nightly-repo-backup.sh sleep 30"])
    try:
        time.sleep(0.3)
        (e.state / "lock" / "pid").write_text(f"{holder.pid}\n")
        r = e.run()
    finally:
        holder.kill()
    assert r.returncode == 0
    assert "SKIP lock-held" in r.stdout
    assert not any(e.dest.rglob("*.tar.zst")) if e.dest.exists() else True


def test_lock_held_by_unrelated_reused_pid_is_treated_as_stale(e):
    repo = e.make_repo()
    (e.state / "lock").mkdir(parents=True)
    holder = subprocess.Popen(["sleep", "30"])
    try:
        (e.state / "lock" / "pid").write_text(f"{holder.pid}\n")
        r = e.run()
    finally:
        holder.kill()
    assert r.returncode == 0
    assert "WARN stale-lock" in r.stdout
    assert e.archive("repos", repo.name).exists()


def test_held_lock_still_warns_when_backup_is_stale(e):
    e.make_repo()
    (e.state / "lock").mkdir(parents=True)
    holder = subprocess.Popen(["/bin/bash", "-c", "exec -a drive-nightly-repo-backup.sh sleep 30"])
    try:
        time.sleep(0.3)
        (e.state / "lock" / "pid").write_text(f"{holder.pid}\n")
        r = e.run()
    finally:
        holder.kill()
    assert "SKIP lock-held" in r.stdout
    assert "WARN stale-backup" in r.stdout


def test_git_failure_fails_entry_and_keeps_good_archive(e):
    repo = e.make_repo()
    (repo / "wip.txt").write_text("uncommitted work\n")
    assert e.run().returncode == 0
    good = e.archive("repos", repo.name).read_bytes()
    (repo / ".git" / "index").write_bytes(b"corrupt index")
    (repo / "wip.txt").write_text("changed so the fingerprint differs\n")
    r = e.run()
    assert r.returncode == 2, r.stdout
    assert "ERROR list-failed" in r.stdout
    assert e.archive("repos", repo.name).read_bytes() == good
    assert json.loads((e.logs / "last-run.json").read_text())["status"] == "partial-failure"


def test_edit_during_archive_is_picked_up_next_run(e, tmp_path):
    repo = e.make_repo()
    fake = tmp_path / "mutating-tar"
    fake.write_text(
        "#!/bin/bash\n"
        f'{REAL_TAR} "$@"; rc=$?\n'
        'case " $* " in *" -cf "*) echo "edited during archive" >> "$DNRB_TEST_MUTATE" ;; esac\n'
        "exit $rc\n")
    fake.chmod(0o755)
    assert e.run(DNRB_TAR=fake, DNRB_TEST_MUTATE=repo / "a.txt").returncode == 0
    r = e.run()
    assert "INFO archived" in r.stdout, r.stdout


def test_secret_names_matched_case_insensitively_and_common_dotfiles(e):
    repo = e.make_repo()
    for n in (".ENV", "ID_RSA", ".netrc", ".envrc", ".npmrc", ".pgpass", "AuthKey.P8"):
        (repo / n).write_text("s\n")
    r = e.run()
    assert r.returncode == 0, r.stdout
    m = e.members("repos", repo.name)
    assert not {".ENV", "ID_RSA", ".netrc", ".envrc", ".npmrc", ".pgpass", "AuthKey.P8"} & m


def test_virtualenv_in_plain_folder_is_pruned(e):
    plain = e.root / "plainwithvenv"
    (plain / "helper-mcp-venv" / "lib").mkdir(parents=True)
    (plain / "helper-mcp-venv" / "pyvenv.cfg").write_text("home = /usr/bin\n")
    (plain / "helper-mcp-venv" / "lib" / "x.py").write_text("x")
    (plain / "keep.md").write_text("k")
    assert e.run().returncode == 0
    assert e.members("repos", "plainwithvenv") == {"keep.md"}


def test_hidden_folder_archive_reported_as_orphan(e):
    import shutil
    hidden = e.root / ".hiddenfolder"
    hidden.mkdir()
    (hidden / "note.md").write_text("n")
    assert e.run().returncode == 0
    assert e.archive("repos", hidden.name).exists()
    shutil.rmtree(hidden)
    r = e.run()
    assert "WARN orphan-archive" in r.stdout


def test_stale_lock_is_replaced(e):
    repo = e.make_repo()
    (e.state / "lock").mkdir(parents=True)
    (e.state / "lock" / "pid").write_text("999999\n")
    r = e.run()
    assert r.returncode == 0
    assert "WARN stale-lock" in r.stdout
    assert e.archive("repos", repo.name).exists()
    assert not (e.state / "lock").exists()


def test_outside_window_with_recent_success_skips(e):
    e.make_repo()
    e.state.mkdir(parents=True, exist_ok=True)
    now = int(time.time())
    (e.state / "last_success_epoch").write_text(f"{now - 3600}\n")
    r = e.run(DNRB_NOW_HOUR="14", DNRB_NOW_EPOCH=now)
    assert r.returncode == 0
    assert "SKIP outside-window" in r.stdout


def test_outside_window_with_stale_backup_catches_up(e):
    repo = e.make_repo()
    e.state.mkdir(parents=True, exist_ok=True)
    now = int(time.time())
    (e.state / "last_success_epoch").write_text(f"{now - 40 * 3600}\n")
    r = e.run(DNRB_NOW_HOUR="14", DNRB_NOW_EPOCH=now)
    assert r.returncode == 0
    assert "WARN stale-backup" in r.stdout
    assert e.archive("repos", repo.name).exists()


def test_count_mismatch_is_an_error_retried_once_and_leaves_dest_untouched(e, tmp_path):
    repo = e.make_repo()
    assert e.run().returncode == 0
    good = e.archive("repos", repo.name).read_bytes()
    fake = tmp_path / "fake-tar"
    fake.write_text(f'#!/bin/bash\nif [ "$1" = "-tvf" ]; then exit 0; fi\nexec {REAL_TAR} "$@"\n')
    fake.chmod(0o755)
    (repo / "a.txt").write_text("changed\n")
    git(repo, "commit", "-qam", "change")
    r = e.run(DNRB_TAR=fake)
    assert r.returncode == 2
    assert r.stdout.count("ERROR archive-count-mismatch") == 2
    assert "WARN retry" in r.stdout
    assert e.archive("repos", repo.name).read_bytes() == good
    assert json.loads((e.logs / "last-run.json").read_text())["status"] == "partial-failure"


def test_failure_does_not_record_last_success(e, tmp_path):
    e.make_repo()
    fake = tmp_path / "fake-tar"
    fake.write_text(f'#!/bin/bash\nif [ "$1" = "-tvf" ]; then exit 0; fi\nexec {REAL_TAR} "$@"\n')
    fake.chmod(0o755)
    assert e.run(DNRB_TAR=fake).returncode == 2
    assert not (e.state / "last_success_epoch").exists()


def test_removed_repo_keeps_archive_and_warns(e):
    import shutil
    repo = e.make_repo()
    assert e.run().returncode == 0
    shutil.rmtree(repo)
    r = e.run()
    assert r.returncode == 0
    assert "WARN orphan-archive" in r.stdout
    assert e.archive("repos", repo.name).exists()


def test_prune_dry_run_keeps_and_apply_deletes(e):
    import shutil
    repo = e.make_repo()
    assert e.run().returncode == 0
    shutil.rmtree(repo)
    r = e.run("prune")
    assert "would-prune" in r.stdout
    assert e.archive("repos", repo.name).exists()
    r = e.run("prune", "--apply")
    assert r.returncode == 0
    assert "INFO pruned" in r.stdout
    assert not e.archive("repos", repo.name).exists()


def test_dry_run_writes_nothing_to_dest_or_state(e):
    repo = e.make_repo()
    r = e.run("--dry-run")
    assert r.returncode == 0
    assert "would-archive" in r.stdout
    assert not e.archive("repos", repo.name).exists()
    assert not list((e.state / "repos").glob("*.fp")) if (e.state / "repos").exists() else True
    assert not (e.state / "last_success_epoch").exists()


@pytest.mark.parametrize("mode,expect_coord,expect_archive", [
    ("proposal", True, True),
    ("git-only", False, True),
    ("off", False, False),
])
def test_dotfiles_mode_switch(e, mode, expect_coord, expect_archive):
    dot = e.make_repo(parent=e.dotfiles.parent, name=e.dotfiles.name)
    (dot / ".gitignore").write_text(".coordination/\n")
    (dot / ".coordination" / "fleets").mkdir(parents=True)
    (dot / ".coordination" / "fleets" / "mailbox.md").write_text("m")
    r = e.run(DNRB_DOTFILES_MODE=mode)
    assert r.returncode == 0, r.stdout + r.stderr
    arch = e.archive("dotfiles", dot.name)
    assert arch.exists() == expect_archive
    if expect_archive:
        assert ("coordination/fleets/mailbox.md" in " ".join(e.members("dotfiles", dot.name))) == expect_coord


NEVER_LEAVE = [
    ".codex/auth.json", ".codex/auth.json.bak", ".codex/config.toml", ".gemini/oauth_creds.json",
    ".gemini/google_accounts.json", ".hermes/.env", ".hermes/.env.bak-1", ".hermes/auth.json",
    ".claude/.credentials.json", ".claude/.claude.json", ".claude/remote-settings.json", "policy-limits.json",
    ".claude/history.jsonl", ".codex/history.jsonl", ".hermes/.hermes_history", ".gemini/history",
    ".claude-w/profiles/xllmarioncomply-dev.json", ".codex-w/profiles/xllmarioncomply-dev.json",
    ".agy-w/profiles/xllmarioncomply-assessment-redesign-dev.json",
    ".hermes-w/profiles/xllmarioncomply-sessionsplit-dev.json",
    ".coordination/ci/receipt.json", ".coordination/coordination.db-wal",
]
ALLOWED = [
    ".claude-w/profiles/ok-dev.json", ".coordination/fleets/a.md", ".codex/memories/m.md",
    ".claude/projects/p1/memory/MEMORY.md", ".agent/x.md", "plans/artifacts/a.txt", ".llm_sessions/s.md",
]
DROPPED = [".claude/projects/p1/session.jsonl", ".codex/sessions/s.json", ".codex/state.sqlite", ".claude/file-history/f"]


def make_dotfiles(e):
    dot = e.make_repo(parent=e.dotfiles.parent, name=e.dotfiles.name)
    (dot / ".gitignore").write_text("\n".join([
        ".codex/", ".gemini/", ".hermes/", ".claude/", "policy-limits.json", ".coordination/", ".agent/",
        "plans/artifacts/", ".llm_sessions/", ".codex-w/", ".agy-w/", ".hermes-w/", ""]))
    for rel in NEVER_LEAVE + ALLOWED + DROPPED:
        p = dot / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text("x\n")
    git(dot, "add", ".gitignore")
    git(dot, "add", "-f", ".claude-w/profiles/xllmarioncomply-dev.json", ".claude-w/profiles/ok-dev.json")
    git(dot, "commit", "-qm", "profiles")
    subprocess.run(["/usr/bin/sqlite3", str(dot / ".coordination" / "coordination.db"),
                    "create table t(v text); insert into t values ('row1');"], check=True)
    return dot


def test_dotfiles_allow_list_manifest_has_no_never_leave_paths(e, tmp_path):
    dot = make_dotfiles(e)
    r = e.run(DNRB_DOTFILES_MODE="proposal")
    assert r.returncode == 0, r.stdout + r.stderr
    m = e.members("dotfiles", dot.name)
    leaked = [p for p in NEVER_LEAVE if p in m]
    assert leaked == [], f"never-leave paths in archive: {leaked}"
    assert not any(x.startswith(".coordination/ci") for x in m)
    assert set(ALLOWED) <= m
    assert not set(DROPPED) & m
    assert {"a.txt", ".gitignore", ".git/HEAD", ".coordination/coordination.db"} <= m
    assert "never_leave_skipped=" in r.stdout and "never_leave_skipped=0" not in r.stdout
    out = tmp_path / "restore"
    out.mkdir()
    subprocess.run(f"{ZSTD} -q -dc '{e.archive('dotfiles', dot.name)}' | {REAL_TAR} -xf - -C '{out}'",
                   shell=True, check=True)
    rows = subprocess.run(["/usr/bin/sqlite3", str(out / ".coordination" / "coordination.db"), "select v from t;"],
                          check=True, capture_output=True, text=True).stdout.strip()
    assert rows == "row1"


def test_dotfiles_git_only_mode_still_drops_tracked_never_leave_profile(e):
    dot = make_dotfiles(e)
    r = e.run(DNRB_DOTFILES_MODE="git-only")
    assert r.returncode == 0, r.stdout + r.stderr
    m = e.members("dotfiles", dot.name)
    assert ".claude-w/profiles/xllmarioncomply-dev.json" not in m
    assert ".claude-w/profiles/ok-dev.json" in m
    assert not any(x.startswith(".coordination") for x in m)


def test_bad_dotfiles_mode_is_usage_error(e):
    assert e.run(DNRB_DOTFILES_MODE="bogus").returncode == 4


def test_missing_root_is_logged_error_not_crash(e):
    repo = e.make_repo()
    r = e.run(DNRB_ROOTS=f"repos={e.root}:ghost={e.tmp / 'nope'}")
    assert r.returncode == 2
    assert "ERROR root-missing subject=ghost" in r.stdout
    assert e.archive("repos", repo.name).exists()


def test_every_run_writes_last_run_json_and_log(e):
    e.make_repo()
    assert e.run().returncode == 0
    data = json.loads((e.logs / "last-run.json").read_text())
    assert data["status"] == "ok" and data["archived"] == 1 and data["failed"] == 0
    assert "INFO finish" in e.log_text()
