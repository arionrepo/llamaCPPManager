# Nightly Repo Backup to Google Drive — Plan

**File:** /Users/liborballaty/LocalProjects/GitHubProjectsDocuments/llamaCPPManager/docs/plans/DRIVE-NIGHTLY-REPO-BACKUP-PLAN.md
**Description:** Plan to take the repo folders out of Google Drive's live backup and replace that with a resilient nightly archive job (controller assignment `gfc-2026-11-28-llamacpp-night-sync`, decision D22b).
**Author:** Libor Ballaty <libor@arionetworks.com>, with Claude Opus 5.5 (llamacppmanager-lead-c5aba2, gfc-2026-11-28-llamacpp-night-sync)
**Created:** 2026-11-28
**Last Updated:** 2026-11-28
**Last Updated By:** Claude Opus 5.5 (llamacppmanager-lead-c5aba2)

**Status:** ACCEPTED by the global fleet controller on 2026-11-28 at 22:32Z (`gfc-2026-11-28-drive-nightly`). Being built and tested in a throwaway location; nothing installed.

> **This archive is NOT a full restore.** It deliberately leaves out every git-ignored file: `.env` files and other
> secrets, databases, indexes, build outputs and dumps. It also leaves out any file whose name looks like a secret
> (§4). Restoring from it gives you your source, uncommitted work and git history, but not your secrets or data.
> Back those up separately.

---

## 1. Goal

The operator said on 2026-11-28 at 17:54: "keep other files backing up and restrict only the directory where the repos are."

- Google Drive for desktop keeps running all day and keeps backing up everything except the repo folders.
- The repo folders get backed up once a night, when the machine is quiet.

## 2. Measured facts (2026-11-25 to 2026-11-28, this machine)

| Fact | Value | How measured |
|---|---|---|
| Folders in Drive's live backup set ("My Mac") | **2**: `~/LocalProjects/GitHubProjectsDocuments`, `~/.ai-dev-dotfiles` | DriveFS `mirror_sqlite.db`, roots marked `is_root=1` |
| Drive backup queue | 1,027,473 files, 41.1 GB; did not move from Nov 25 to Nov 28 | `queued_uploads` table |
| Drive's rate of creating cloud items | about 50–90 a minute at best; 0 while its sync engine was stuck (10:29–17:02 on Nov 28) | `OnCloudCreateComplete` lines in the DriveFS log |
| `--pause_syncing` | does **not** stop cloud creates (129 folders created while paused) | 3×3-minute test, 2026-11-28 17:13Z |
| Repos folder, heavy dirs excluded (`node_modules`, `.venv`, `venv`, `target`, `__pycache__`, `.next`, `DerivedData`, `.build`, `.gradle`, caches) | 655,244 files, 217.5 GB | `find -ls` |
| …of which `myragdb` | 112 GB: a 55.8 GB backup `.tar`, a 41.6 GB live `chroma.sqlite3`, 10 GB of Meilisearch indexes, all git-ignored | `find -size +200M` |
| …of which `xLLMArionComply` | 71 GB: mostly `supabase/backups/*/full-backup.sql` dumps, about 0.3 GB each, every few hours | same |
| **Git-aware set**: tracked files plus untracked files that aren't ignored, across 154 repos | **249,852 files, 6.94 GB** | `git ls-files -co --exclude-standard` |
| `.git` directories in the repos folder | 69,273 files, 7.9 GB | `find -ls` |
| `~/.ai-dev-dotfiles`, heavy dirs excluded | 167,417 files, 12.1 GB (`.git`: 1.0 GB) | `find -ls` |
| Repos with no git remote | about 45, for example `animation`, `cad-workshop`, `project-config`, the governance labs | `git remote` |

## 3. Design decision: per-repo archives, not a file-by-file mirror

The controller suggested an `rsync` mirror into a Drive folder. The measurements rule that out as the main mechanism:

- **A file-by-file mirror** of the git-aware set plus `.git` is about 320,000 files. At 50–90 cloud creates a minute, the first full copy needs about 60–110 hours of uploading, which is 20–35 nights of a 3-hour window. Every night after that adds thousands of small creates, the same churn the operator wants out of the daytime.
- **One archive per repo** (`<repo>.tar.zst`) is about 160 files on the first night, totalling about 15 GB before compression. After that, only repos that changed are re-archived, typically 5–30 files a night. Large single files upload at full bandwidth instead of being limited by Drive's per-item create rate.
- **What we give up:** individual files can't be browsed in Drive. Restoring means downloading one archive and extracting it. Drive keeps earlier versions of an overwritten file (Google documents 30 days or 100 versions for non-Google files; not verified on this account), which gives about a month of nightly history at no extra cost.

**Decision (proposed): per-repo archives.**

## 4. What goes into each archive

| Root | Rule | Why |
|---|---|---|
| Git repo (has a `.git` directory) | Tracked files, plus untracked files that aren't ignored, plus the whole `.git` directory | Recovers uncommitted work, unpushed commits and local-only repos with full history. Skips git-ignored data, builds, dumps and `.env` secrets automatically. |
| Git worktree (`.git` is a file) | Tracked plus untracked-not-ignored files only | History lives in the main repo's `.git`, which is archived with that repo. |
| Non-git folder inside the repos root (16 found, e.g. `LLM_Python_Project`, `xLLMArionComply-worktrees`) | Everything except the heavy-dir exclusions | No git rules to lean on. |
| `~/.ai-dev-dotfiles` | **Pending ai-dev-dotfiles' decision.** Proposed: the git-aware set plus `.git` plus `.coordination/` | Its git-ignored `.coordination/` (fleet mailboxes, registries) is the part with no other copy. The operator has given llamacppmanager read-only access, so including or excluding paths there is that fleet's call. |

**Deliberately not backed up:** git-ignored files. That covers `myragdb`'s indexes and backup `.tar`, ArionComply's Supabase dumps (already handled by the ArionComply backup system in the Colima `backups` VM), build outputs, and `.env` files.
- **Consequence:** secrets in `.env` files have no backup through this job. That's intentional under SEC-2026-09-08: no secrets in a personal-cloud archive. Secrets need their own home, such as a password manager. **This needs the operator's acknowledgement.**

## 5. The nightly job

- **Script:** `scripts/drive-nightly-repo-backup.sh` in this repo. After the tests pass, it's copied to `~/device-maintenance/scripts/` and run by a launch agent.
- **Schedule:** a launch agent `StartCalendarInterval` at 02:30 local time.

**Step by step, each run:**

1. **Lock.** Take a lock directory holding the run's PID. A stale lock (its PID is gone) is logged and replaced. If a live run holds the lock, log `SKIP lock-held` and exit.
2. **Time window.** Run only between 01:00 and 06:00, **or** if the last successful run was more than 36 hours ago. That covers a Mac that was asleep overnight: launchd fires the job late on wake, and the catch-up rule still runs it. Otherwise log `SKIP outside-window`.
3. **Preconditions.** Each failure is logged, and the run is skipped with a macOS notification:
   - Drive's core process is running. The match is on `MacOS/Google Drive` with `--single_process` anywhere in the arguments, because the argument order changes after a self-restart.
   - The destination is inside the `GoogleDrive-…` CloudStorage mount and is writable.
   - Free local disk is at least 50 GB.
4. **Per root and repo:**
   - Compute a fingerprint:
     - for a repo: `git for-each-ref`, `git status --porcelain=v2`, and the size and modification time of each untracked file;
     - for a non-git folder: a listing of paths, sizes and modification times.
   - If the fingerprint matches the last successful one, log `SKIP unchanged`.
   - Otherwise build `<name>.tar.zst` in a local staging folder (`~/Library/Caches/drive-nightly-repo-backup/`).
   - Verify it: `zstd -t`, then check that the archive's file count matches the input list.
   - Copy it into the destination as `<name>.tar.zst.partial`, then rename it over `<name>.tar.zst`.
   - Record the new fingerprint only after the rename succeeds.
5. **Failure handling.** A failure on one repo is logged as `ERROR`, retried once, and doesn't stop the run.
   - Exit code: 0 if everything succeeded, 2 if any repo failed, 3 if preconditions failed.
6. **Destination:** `My Drive/MacBookPro_Backup/repos-nightly/<root-label>/<name>.tar.zst`.
   - **The job never deletes anything at the destination.**
   - A repo removed locally leaves its archive in place, logged as `WARN orphan-archive`.
   - Pruning is a separate command that always prints a dry-run list first and needs an explicit `--apply`.

## 6. Logging, so nothing fails silently

- **Log file:** `~/Library/Logs/drive-nightly-repo-backup/YYYY-MM.log`, one line per event:
  - an ISO-8601 UTC timestamp, the `run_id`, the level (`INFO`/`WARN`/`ERROR`/`SKIP`), the event, the repo, and a detail field;
  - a summary line at the end of each run: archived, unchanged, failed, bytes, duration.
- **Last run summary:** `~/Library/Logs/drive-nightly-repo-backup/last-run.json`, so the controller or a health check can read it.
- **Notification:** any `ERROR`, or a skip caused by a precondition, raises a macOS notification. A run that never starts is caught by the next run's "last success older than 36 hours" check, which logs `WARN stale-backup` and notifies.

## 7. Order of rollout

1. Write the script and the hermetic tests in this repo (§8). Install nothing.
2. Run a live **dry run** against the real roots. It lists what would be archived, with counts and sizes, and writes nothing to Drive.
3. With the operator's OK, run once for real by hand. Then check that the archives appear in Drive and upload, and test-restore one archive into a temporary folder.
4. Install the launch agent under `~/device-maintenance/scripts/` and record that in the fleet status. Watch the first night's log.
5. **Only after one good night:** the operator removes both folders from Drive's live backup (UI path in §9). Doing it in this order means there's never a gap with no backup at all.
6. Verify the daytime effect: the two roots are gone from `root_config`, the backup queue stops growing, and My Drive still syncs.

## 8. Tests (hermetic, per the global test-isolation rule)

The script takes its roots, destination, state, log and staging folders, the Drive check and the clock from environment variables. The tests build throwaway `test-repo-drive-backup-<random>` repos, marked `aidev.testRepo=true`, in a temporary folder, and never touch real repos or Drive.

The tests cover:
- an unchanged repo is skipped;
- a commit triggers a new archive;
- a new untracked file triggers one;
- an ignored file is excluded;
- a worktree gets no `.git`;
- a non-git folder is handled;
- a corrupt archive is caught by verification;
- with Drive "not running" the run is skipped and logged;
- a held lock and a stale lock;
- low disk;
- outside the window with a fresh backup → skip; with a backup more than 36 hours old → run;
- the destination never loses a file;
- prune without `--apply` deletes nothing.

## 9. Removing the folders from Drive's live backup (operator, UI only)

No supported command-line or settings-file method was found. The backup roots live in Drive's private database, and editing that by hand isn't safe.

**Click path:**
1. Click the Drive icon in the menu bar, then the gear, then **Settings**.
2. Open the tab for this Mac and select `GitHubProjectsDocuments`. Choose **Stop syncing / Remove**.
3. If Drive asks, choose to keep the already-uploaded copies.
4. Repeat for `.ai-dev-dotfiles`.

The copies already uploaded stay under **Other computers** at drive.google.com until they are deleted there.

## 9a. Independent review results and known limits (2026-11-30)

Two fresh-context reviews were run. Every finding from the first was fixed with a regression test, in 2026.11.30.1. The second confirmed those fixes and its small findings were fixed in 2026.11.30.2. 38 tests pass. Known limits, accepted:
- **(B) Needs an operator decision.** A broken nested `.git`, for example a stub with only `hooks/` and `info/`, fails the **whole** entry that contains it, every night. Its last good archive is kept. The run reports `partial-failure` and the stale-backup warning keeps firing until the `.git` is repaired or the folder is excluded. Known case: `iot-hub-c`.
- **(C)** A virtualenv that the repo doesn't git-ignore is still archived. It's bulk, not a secret, and the behaviour isn't new.
- **(E)** An unreadable subdirectory inside a plain folder is skipped without an error. The behaviour isn't new.
- **(F)** The stale-lock replacement has a check-then-act race. It's unlikely with a single launch agent at 02:30, and the behaviour isn't new.

## 10. Decisions (controller, 2026-11-28 22:32Z)

1. **Git-ignored files, including `.env`, are not backed up.** Accepted under SEC-2026-09-08 and the standard rule that secret-looking files are never copied.
   - The script also drops files with secret-looking names even when git tracks them: `.env`, `.env.*` (except `.example`, `.sample`, `.template`), `*.pem`, `*.key`, `*.p12`, `*.pfx`, `id_rsa*`, `id_ed25519*`, `*.keystore`, `credentials*.json`, `service-account*.json`.
   - Each skipped file is counted in the log.
   - A separate encrypted backup of secrets would be a new item.
2. **`~/.ai-dev-dotfiles` contents.** The owner answered on 2026-11-28 at 22:57Z and added an exclusion on 2026-11-29 at 21:51Z. `DNRB_DOTFILES_MODE` now has three settings:
   - **`proposal`** (the default) is an **allow-list**:
     - the git-aware set, plus `.git`;
     - `.coordination/`, except `ci/`, with `coordination.db` included only as a `sqlite3 .backup` snapshot that passed its integrity check;
     - the four `*-w/profiles` folders;
     - `.codex/memories/`, `.claude/projects/*/memory/`, `.llm_sessions/`, `plans/artifacts/` and `.agent/`.
   - **`git-only`:** the git-aware set plus `.git`.
   - **`off`:** the dotfiles folder isn't backed up.
   - **In every mode, the never-leave filter drops:**
     - credentials and auth files;
     - command histories;
     - the three profiles carrying plaintext passwords, in all four harness folders;
     - `.coordination/ci/`.
   - Session transcripts and live SQLite state are always dropped.
   - **Incident, 2026-11-29:** the step-3 archive was built before the allow-list existed. It contains the tracked `xllmarioncomply-dev.json`. Deleting it is the operator's decision. The backup stays paused.
   - **Residual risk:** `.git` carries the history of any tracked secret. Excluding the file doesn't remove it from the history; only rewriting the history or changing the credential does.
3. **No power-schedule change.** The launch agent runs at 02:30 when the Mac is awake, and the 36-hour catch-up covers a missed night.
