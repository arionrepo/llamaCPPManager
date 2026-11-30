#!/bin/bash
# File: /Users/liborballaty/LocalProjects/GitHubProjectsDocuments/llamaCPPManager/scripts/drive-nightly-repo-backup.sh
# Description: NOT A FULL RESTORE. Nightly per-repo tar.zst backup of the repo folders into a Google
#              Drive-synced folder. Every git-ignored file (.env and other secrets, databases, indexes,
#              builds, dumps) and every secret-looking filename is deliberately left out. Restoring gives
#              source, uncommitted work and git history only. Resilient: lock, time window with stale
#              catch-up, precondition checks, per-entry retry, verified archives, atomic replace, never
#              deletes at the destination outside `prune --apply`.
#              Plan: docs/plans/DRIVE-NIGHTLY-REPO-BACKUP-PLAN.md
# Author: Libor Ballaty <libor@arionetworks.com>, with Claude Opus 5.5 (llamacppmanager-lead-c5aba2, gfc-2026-11-28-drive-nightly)
# Created: 2026-11-28
#
# Usage: drive-nightly-repo-backup.sh [run|--dry-run|--force|prune [--apply]]
# Exit codes: 0 ok or benign skip, 2 one or more entries failed, 3 precondition failed, 4 usage error.

set -u -o pipefail

DNRB_ROOTS="${DNRB_ROOTS:-repos=$HOME/LocalProjects/GitHubProjectsDocuments}"
DNRB_DOTFILES="${DNRB_DOTFILES:-$HOME/.ai-dev-dotfiles}"
DNRB_DOTFILES_MODE="${DNRB_DOTFILES_MODE:-proposal}"
DNRB_DEST="${DNRB_DEST:-$HOME/Library/CloudStorage/GoogleDrive-liborballaty@gmail.com/My Drive/MacBookPro_Backup/repos-nightly}"
DNRB_REQUIRE_CLOUDSTORAGE="${DNRB_REQUIRE_CLOUDSTORAGE:-1}"
DNRB_STATE_DIR="${DNRB_STATE_DIR:-$HOME/Library/Application Support/drive-nightly-repo-backup}"
DNRB_LOG_DIR="${DNRB_LOG_DIR:-$HOME/Library/Logs/drive-nightly-repo-backup}"
DNRB_STAGING="${DNRB_STAGING:-$HOME/Library/Caches/drive-nightly-repo-backup}"
DNRB_DRIVE_CHECK="${DNRB_DRIVE_CHECK:-builtin}"
DNRB_MIN_FREE_GB="${DNRB_MIN_FREE_GB:-50}"
DNRB_WINDOW_START="${DNRB_WINDOW_START:-1}"
DNRB_WINDOW_END="${DNRB_WINDOW_END:-6}"
DNRB_STALE_HOURS="${DNRB_STALE_HOURS:-36}"
DNRB_NOTIFY="${DNRB_NOTIFY:-1}"
DNRB_NOW_EPOCH="${DNRB_NOW_EPOCH:-$(date +%s)}"
DNRB_NOW_HOUR="${DNRB_NOW_HOUR:-$(date +%H)}"
DNRB_TAR="${DNRB_TAR:-/usr/bin/tar}"
DNRB_ZSTD="${DNRB_ZSTD:-/opt/homebrew/bin/zstd}"
DNRB_SQLITE="${DNRB_SQLITE:-/usr/bin/sqlite3}"

EXCLUDE_DIRS="node_modules .venv venv target __pycache__ .next DerivedData .build .gradle .pytest_cache .mypy_cache .cache"

# Dotfiles allow-list (owner: ai-dev-dotfiles lead, 2026-11-28 22:57Z and 2026-11-29 21:51Z). Only these
# git-ignored subtrees are added on top of the git-aware set; `.claude/projects/*/memory` is globbed.
DOTFILES_ALLOW_SUBTREES=".coordination .claude-w/profiles .codex-w/profiles .agy-w/profiles .hermes-w/profiles .codex/memories .llm_sessions plans/artifacts .agent"
# Relative paths that must never leave the machine, applied to every dotfiles path in every mode,
# tracked or not. coordination.db is excluded raw and added only as a sqlite .backup snapshot.
DOTFILES_NEVER_LEAVE_RE='^\.codex/auth\.json|^\.codex/config\.toml$|^\.gemini/oauth_creds\.json$|^\.gemini/google_accounts\.json$|^\.hermes/\.env|^\.hermes/auth\.json$|^\.claude/\.credentials|^\.claude/\.claude\.json$|^\.claude/remote-settings|policy-limits|^\.claude/history\.jsonl$|^\.codex/history\.jsonl$|^\.hermes/\.hermes_history$|^\.gemini/history|^\.(claude|codex|agy|hermes)-w/profiles/xllmarioncomply-(dev|assessment-redesign-dev|sessionsplit-dev)\.json$|^\.coordination/ci(/|$)|^\.coordination/coordination\.db'
# Bulky or live state the owner asked to drop.
DOTFILES_DROP_RE='^\.claude/projects/.*\.jsonl$|^\.claude/file-history/|^\.codex/(sessions|archived_sessions|packages|vendor_imports)/|^\.hermes/(sessions|node|hermes-agent|installs)/|^\.(codex|hermes)/(.*/)?([^/]*\.sqlite[^/]*|state\.db[^/]*)$|^graphify-out/cache/'
DOTFILES_ENTRY=0
SNAPSHOT_DB=""
RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$$"
MODE="run"
PRUNE_APPLY=0
FAILED=0
ARCHIVED=0
UNCHANGED=0
BYTES=0
LOCK_DIR="$DNRB_STATE_DIR/lock"
LOCK_HELD=0
ENTRY_KIND=""

case "${1:-run}" in
  run) MODE="run" ;;
  --dry-run) MODE="dry-run" ;;
  --force) MODE="force" ;;
  prune) MODE="prune"; [ "${2:-}" = "--apply" ] && PRUNE_APPLY=1 ;;
  *) echo "usage: $0 [run|--dry-run|--force|prune [--apply]]" >&2; exit 4 ;;
esac
case "$DNRB_DOTFILES_MODE" in
  proposal|git-only|off) ;;
  *) echo "DNRB_DOTFILES_MODE must be proposal, git-only or off (got: $DNRB_DOTFILES_MODE)" >&2; exit 4 ;;
esac

mkdir -p "$DNRB_LOG_DIR" "$DNRB_STATE_DIR" "$DNRB_STAGING" 2>/dev/null
LOG_FILE="$DNRB_LOG_DIR/$(date -u +%Y-%m).log"

notify() {
  [ "$DNRB_NOTIFY" = "1" ] || return 0
  # The message travels as an argument, never inside AppleScript source, so folder names cannot inject code.
  /usr/bin/osascript -e 'on run argv' -e 'display notification (item 1 of argv) with title "Nightly repo backup"' \
    -e 'end run' "$1" >/dev/null 2>&1 || true
}

log() {
  local level="$1" event="$2" subject="$3" detail="${4:-}"
  local line
  line="$(date -u +%Y-%m-%dT%H:%M:%SZ) run=$RUN_ID $level $event subject=$subject $detail"
  echo "$line" >>"$LOG_FILE" 2>/dev/null || echo "LOG-WRITE-FAILED $line" >&2
  echo "$line"
  [ "$level" = "ERROR" ] && notify "$event: $subject"
  return 0
}

release_lock() {
  if [ "$LOCK_HELD" = "1" ]; then
    rm -f "$LOCK_DIR/pid"
    rmdir "$LOCK_DIR" 2>/dev/null
  fi
  LOCK_HELD=0
}
trap release_lock EXIT
trap 'log ERROR interrupted run "signal received"; exit 3' INT TERM HUP

# A held lock must not hide a backup that has stopped happening.
warn_if_stale() {
  local last=0
  [ -f "$DNRB_STATE_DIR/last_success_epoch" ] && last="$(cat "$DNRB_STATE_DIR/last_success_epoch" 2>/dev/null || echo 0)"
  if [ $((DNRB_NOW_EPOCH - last)) -gt $((DNRB_STALE_HOURS * 3600)) ]; then
    log WARN stale-backup run "last success epoch=$last older than ${DNRB_STALE_HOURS}h while the lock is held"
    notify "Repo backup is more than ${DNRB_STALE_HOURS}h old and another run holds the lock"
  fi
}

acquire_lock() {
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    echo $$ >"$LOCK_DIR/pid"; LOCK_HELD=1; return 0
  fi
  local holder age
  holder="$(cat "$LOCK_DIR/pid" 2>/dev/null || true)"
  if [ -z "$holder" ]; then
    age=$(( $(date +%s) - $(stat -f %m "$LOCK_DIR" 2>/dev/null || echo 0) ))
    if [ "$age" -lt 120 ]; then
      log SKIP lock-held run "lock created ${age}s ago, pid not yet written"
      warn_if_stale; return 1
    fi
  elif kill -0 "$holder" 2>/dev/null &&
       /bin/ps -p "$holder" -o command= 2>/dev/null | grep -q 'drive-nightly-repo-backup'; then
    log SKIP lock-held run "pid=$holder"
    warn_if_stale; return 1
  fi
  log WARN stale-lock run "pid=${holder:-none}; replacing"
  rm -f "$LOCK_DIR/pid"
  rmdir "$LOCK_DIR" 2>/dev/null
  if mkdir "$LOCK_DIR" 2>/dev/null; then
    echo $$ >"$LOCK_DIR/pid"; LOCK_HELD=1; return 0
  fi
  log ERROR lock-failed run "could not take $LOCK_DIR"
  return 1
}

write_last_run() {
  printf '{"run_id":"%s","finished_utc":"%s","mode":"%s","status":"%s","archived":%d,"unchanged":%d,"failed":%d,"bytes":%d}\n' \
    "$RUN_ID" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$MODE" "$1" "$ARCHIVED" "$UNCHANGED" "$FAILED" "$BYTES" \
    >"$DNRB_LOG_DIR/last-run.json" 2>/dev/null || log WARN last-run-write-failed run ""
}

drive_running() {
  if [ "$DNRB_DRIVE_CHECK" = "builtin" ]; then
    /usr/bin/pgrep -f 'MacOS/Google Drive .*--single_process' >/dev/null 2>&1
  else
    /bin/sh -c "$DNRB_DRIVE_CHECK" >/dev/null 2>&1
  fi
}

check_preconditions() {
  local ok=0 free_kb tool
  if ! drive_running; then
    log SKIP precondition drive "Google Drive core process not running"; ok=1
  fi
  case "$DNRB_DEST" in
    "$HOME"/Library/CloudStorage/GoogleDrive-*) ;;
    *) if [ "$DNRB_REQUIRE_CLOUDSTORAGE" = "1" ]; then
         log SKIP precondition dest "not inside a GoogleDrive CloudStorage mount: $DNRB_DEST"; ok=1
       fi ;;
  esac
  if [ "$MODE" != "dry-run" ]; then
    if ! mkdir -p "$DNRB_DEST" 2>/dev/null || [ ! -w "$DNRB_DEST" ]; then
      log SKIP precondition dest "not writable: $DNRB_DEST"; ok=1
    fi
  fi
  free_kb="$(df -k "$DNRB_STAGING" 2>/dev/null | awk 'NR==2 {print $4}')"
  if [ -z "$free_kb" ] || [ "$free_kb" -lt $((DNRB_MIN_FREE_GB * 1024 * 1024)) ]; then
    log SKIP precondition disk "free=${free_kb:-unknown}KB below ${DNRB_MIN_FREE_GB}GB"; ok=1
  fi
  for tool in "$DNRB_TAR" "$DNRB_ZSTD" /usr/bin/git /usr/bin/perl /usr/bin/shasum; do
    [ -x "$tool" ] || { log SKIP precondition tools "missing $tool"; ok=1; }
  done
  [ "$ok" = "0" ] || notify "Backup skipped: precondition failed (see log)"
  return $ok
}

in_window_or_stale() {
  [ "$MODE" = "force" ] && return 0
  local h=$((10#$DNRB_NOW_HOUR)) last=0
  if [ "$h" -ge "$DNRB_WINDOW_START" ] && [ "$h" -lt "$DNRB_WINDOW_END" ]; then return 0; fi
  [ -f "$DNRB_STATE_DIR/last_success_epoch" ] && last="$(cat "$DNRB_STATE_DIR/last_success_epoch" 2>/dev/null || echo 0)"
  if [ $((DNRB_NOW_EPOCH - last)) -gt $((DNRB_STALE_HOURS * 3600)) ]; then
    log WARN stale-backup run "last success epoch=$last older than ${DNRB_STALE_HOURS}h; running outside window"
    notify "Repo backup is more than ${DNRB_STALE_HOURS}h old; catching up"
    return 0
  fi
  log SKIP outside-window run "hour=$h window=${DNRB_WINDOW_START}-${DNRB_WINDOW_END}"
  return 1
}

# Reads NUL-separated relative paths on stdin and writes only regular files and symlinks, NUL-separated.
# Directories are expanded so tar never recurses on its own and the archive count stays exact:
#  - a directory holding .git (nested repo or submodule) is listed with its own `git ls-files`, so its
#    own ignore rules apply, plus its .git directory when that is a real directory;
#  - any other directory is walked with heavy dirs and virtualenvs (pyvenv.cfg) pruned.
# Missing paths, sockets, fifos and secret-looking basenames (case-insensitive) are dropped. The
# dropped-secret count goes to $2; the number of nested git listings that failed goes to $2.err.
filter_paths() {
  local dir="$1" dropfile="$2"
  (cd "$dir" && DNRB_DROPFILE="$dropfile" DNRB_EXCLUDE_DIRS="$EXCLUDE_DIRS" perl -MFile::Find -0 -ne '
    BEGIN { $d = 0; $err = 0; %ex = map { $_ => 1 } split " ", $ENV{DNRB_EXCLUDE_DIRS} }
    sub secretish {
      my $path = shift;
      my ($b) = $path =~ m{([^/]+)$};
      $b = lc $b;
      return 1 if $b =~ /^\.env(\..+)?$/ && $b !~ /\.(example|sample|template)$/;
      return 1 if $b =~ /\.(pem|key|p8|p12|pfx|keystore|jks)$/;
      return 1 if $b =~ /^id_(rsa|ed25519|ecdsa|dsa)/;
      return 1 if $b =~ /^(credentials|service-account).*\.json$/;
      return 1 if $b =~ /^\.(envrc|netrc|npmrc|pypirc|pgpass|git-credentials)$/;
      return 1 if lc($path) =~ m{(^|/)\.aws/credentials$};
      return 0;
    }
    sub emit {
      my $p = shift;
      $p =~ s{^\./}{};
      return if -S $p || -p $p;
      return unless -l $p || -f $p;
      if (secretish($p)) { $d++; return }
      print "$p\0";
    }
    sub skip_dir {
      my $n = shift;
      my ($b) = $n =~ m{([^/]+)$};
      return $ex{$b} || -f "$n/pyvenv.cfg";
    }
    sub expand {
      my $p = shift;
      if (-e "$p/.git") {
        my @l;
        if (open(my $fh, "-|", "git", "-C", $p, "ls-files", "-co", "--exclude-standard", "-z")) {
          local $/ = "\0";
          while (my $f = <$fh>) { chomp $f; push @l, $f }
          close($fh) or $err++;
        } else { $err++ }
        for my $f (@l) {
          my $q = "$p/$f";
          $q =~ s{/+$}{};
          next unless -e $q || -l $q;
          if (-d $q && !-l $q) { expand($q) unless skip_dir($q) } else { emit($q) }
        }
        if (-d "$p/.git" && !-l "$p/.git") {
          my @g;
          find({ no_chdir => 1, wanted => sub { push @g, $File::Find::name unless -d $File::Find::name && !-l $File::Find::name } }, "$p/.git");
          # A nested .git is history, archived whole like the top-level .git: no secret-name filter, or
          # a ref such as refs/tags/deploy.key would silently vanish while counts still matched.
          for my $g (@g) { (my $q = $g) =~ s{^\./}{}; print "$q\0" unless -S $q || -p $q }
        }
        return;
      }
      my (@files, @nested);
      find({ no_chdir => 1, wanted => sub {
        my $n = $File::Find::name;
        if (-d $n && !-l $n) {
          return if $n eq $p;
          if (skip_dir($n)) { $File::Find::prune = 1; return }
          if (-e "$n/.git") { $File::Find::prune = 1; push @nested, $n; return }
          return;
        }
        push @files, $n;
      } }, $p);
      emit($_) for @files;
      expand($_) for @nested;
    }
    chomp;
    s{/+$}{};
    next unless -e $_ || -l $_;
    if (-d $_ && !-l $_) { expand($_) unless skip_dir($_); next }
    emit($_);
    END {
      open(my $f, ">", $ENV{DNRB_DROPFILE}) or die; print $f "$d\n"; close $f;
      open(my $e, ">", "$ENV{DNRB_DROPFILE}.err") or die; print $e "$err\n"; close $e;
    }
  ')
}

# Dotfiles only: drops never-leave paths and owner-dropped state from a NUL list; the never-leave count
# goes to the file named in $1.
dotfiles_filter() {
  DNRB_NL="$1" DNRB_NL_RE="$DOTFILES_NEVER_LEAVE_RE" DNRB_DROP_RE="$DOTFILES_DROP_RE" perl -0 -ne '
    BEGIN { $n = 0; $nl = qr/$ENV{DNRB_NL_RE}/; $dr = qr/$ENV{DNRB_DROP_RE}/ }
    chomp;
    if ($_ =~ $nl) { $n++; next }
    next if $_ =~ $dr;
    print "$_\0";
    END { open(my $f, ">", $ENV{DNRB_NL}) or die; print $f "$n\n"; close $f }
  '
}

# Writes the entry's NUL-separated relative path list to stdout and sets ENTRY_KIND.
# $2 = extra git-ignored subdirectories to include (space separated), only for the dotfiles entry.
# Returns non-zero, with the reason in LIST_ERR, if git cannot list the entry or a nested repo: a
# partial list must never replace a good archive.
list_entry() {
  local dir="$1" extra="${2:-}" dropfile="$3" sub gl="$dropfile.git" nerr
  LIST_ERR=""
  echo 1 >"$dropfile.err"
  if [ -e "$dir/.git" ]; then
    if ! git -C "$dir" ls-files -co --exclude-standard -z >"$gl" 2>"$gl.err"; then
      LIST_ERR="git ls-files failed: $(head -c 200 "$gl.err" 2>/dev/null | tr '\n' ' ')"
      rm -f "$gl" "$gl.err" "$dropfile.err"
      return 1
    fi
  fi
  if [ -d "$dir/.git" ] && [ "$DOTFILES_ENTRY" = "1" ]; then
    ENTRY_KIND="dotfiles"
    {
      cat "$gl"
      for sub in $extra; do
        [ -e "$dir/$sub" ] && printf '%s\0' "$sub"
      done
    } | filter_paths "$dir" "$dropfile" | dotfiles_filter "$dropfile.nl"
    printf '.git\0'
  elif [ -d "$dir/.git" ]; then
    ENTRY_KIND="repo"
    filter_paths "$dir" "$dropfile" <"$gl"
    printf '.git\0'
  elif [ -f "$dir/.git" ]; then
    ENTRY_KIND="worktree"
    filter_paths "$dir" "$dropfile" <"$gl"
  else
    ENTRY_KIND="plain"
    printf '.\0' | filter_paths "$dir" "$dropfile"
  fi
  rm -f "$gl" "$gl.err"
  nerr="$(cat "$dropfile.err" 2>/dev/null || echo 1)"
  rm -f "$dropfile.err"
  if [ "$nerr" != "0" ]; then
    LIST_ERR="git ls-files failed for $nerr nested repo(s) or submodule(s)"
    return 1
  fi
  return 0
}

# Non-directory entries the archive must contain.
expected_count() {
  local dir="$1" listfile="$2" n g
  n="$(perl -0 -ne 'chomp; $c++ unless $_ eq ".git"; END { print $c + 0 }' "$listfile")"
  if perl -0 -ne 'chomp; $f = 1 if $_ eq ".git"; END { exit($f ? 0 : 1) }' "$listfile"; then
    g="$(find "$dir/.git" ! -type d ! -type s ! -type p 2>/dev/null | wc -l | tr -d ' ')"
    n=$((n + g))
  fi
  [ -n "$SNAPSHOT_DB" ] && n=$((n + 1))
  echo "$n"
}

fingerprint() {
  local dir="$1" listfile="$2"
  {
    if [ -e "$dir/.git" ]; then
      git -C "$dir" for-each-ref --format='%(refname) %(objectname)' 2>/dev/null
      git -C "$dir" rev-parse HEAD 2>/dev/null
      git -C "$dir" stash list 2>/dev/null
    fi
    [ -f "$dir/.git/index" ] && stat -f 'index %z %m' "$dir/.git/index"
    (cd "$dir" && perl -0 -ne 'chomp; next if $_ eq ".git"; my @s = lstat($_); print "$_\0$s[7]\0$s[9]\0" if @s' "$listfile")
  } | /usr/bin/shasum -a 256 | cut -d' ' -f1
}

build_and_verify() {
  local dir="$1" listfile="$2" out="$3" rc got want
  rm -f "$out" "$out.err" "$out.tar"
  (cd "$dir" && "$DNRB_TAR" --null -T "$listfile" -cf "$out.tar" 2>>"$out.err")
  rc=$?
  if [ $rc -eq 0 ] && [ -n "$SNAPSHOT_DB" ]; then
    "$DNRB_TAR" -rf "$out.tar" -C "$(dirname "$SNAPSHOT_DB")" \
      -s ",^$(basename "$SNAPSHOT_DB")\$,.coordination/coordination.db," "$(basename "$SNAPSHOT_DB")" 2>>"$out.err"
    rc=$?
  fi
  if [ $rc -eq 0 ]; then
    "$DNRB_ZSTD" -q -T0 -3 "$out.tar" -o "$out" 2>>"$out.err"
    rc=$?
  fi
  rm -f "$out.tar"
  if [ $rc -ne 0 ]; then
    log ERROR archive-build "$dir" "rc=$rc $(head -c 300 "$out.err" 2>/dev/null | tr '\n' ' ')"
    return 1
  fi
  if ! "$DNRB_ZSTD" -q -t "$out" 2>/dev/null; then
    log ERROR archive-corrupt "$dir" "zstd -t failed"
    return 1
  fi
  got="$("$DNRB_ZSTD" -q -dc "$out" 2>/dev/null | "$DNRB_TAR" -tvf - 2>/dev/null | grep -vc '^d')"
  want="$(expected_count "$dir" "$listfile")"
  if [ "$got" != "$want" ]; then
    log ERROR archive-count-mismatch "$dir" "archive=$got expected=$want"
    return 1
  fi
  rm -f "$out.err"
  return 0
}

process_entry() {
  local label="$1" dir="$2" name="$3" extra="${4:-}"
  local listfile="$DNRB_STAGING/$label.$name.list" dropfile="$DNRB_STAGING/$label.$name.dropped"
  local fpfile="$DNRB_STATE_DIR/$label/$name.fp" count fp dropped attempt ok=1 size
  local out="$DNRB_STAGING/$label.$name.tar.zst" destdir="$DNRB_DEST/$label"
  mkdir -p "$DNRB_STATE_DIR/$label"
  echo 0 >"$dropfile"
  echo 0 >"$dropfile.nl"
  if ! list_entry "$dir" "$extra" "$dropfile" >"$listfile"; then
    log ERROR list-failed "$label/$name" "$LIST_ERR; existing archive left untouched"
    FAILED=$((FAILED + 1)); rm -f "$listfile" "$dropfile" "$dropfile.nl"; return 1
  fi
  dropped="$(cat "$dropfile" 2>/dev/null || echo 0)"
  dropped="$dropped never_leave_skipped=$(cat "$dropfile.nl" 2>/dev/null || echo 0)"
  rm -f "$dropfile.nl"
  count="$(perl -0 -ne 'END { print $. + 0 }' "$listfile")"
  if [ "$count" = "0" ]; then
    log SKIP empty "$label/$name" "kind=$ENTRY_KIND no files"
    rm -f "$listfile" "$dropfile" "$dropfile.nl"; return 0
  fi
  fp="$(fingerprint "$dir" "$listfile")"
  if [ -f "$fpfile" ] && [ "$(cat "$fpfile")" = "$fp" ]; then
    UNCHANGED=$((UNCHANGED + 1))
    log SKIP unchanged "$label/$name" "kind=$ENTRY_KIND"
    rm -f "$listfile" "$dropfile" "$dropfile.nl"; return 0
  fi
  if [ "$MODE" = "dry-run" ]; then
    log INFO would-archive "$label/$name" "kind=$ENTRY_KIND entries=$count secret_like_skipped=$dropped"
    ARCHIVED=$((ARCHIVED + 1)); rm -f "$listfile" "$dropfile" "$dropfile.nl"; return 0
  fi
  for attempt in 1 2; do
    if build_and_verify "$dir" "$listfile" "$out"; then ok=0; break; fi
    if [ "$attempt" = "1" ]; then
      log WARN retry "$label/$name" "rebuilding once"
      if ! list_entry "$dir" "$extra" "$dropfile" >"$listfile"; then
        log ERROR list-failed "$label/$name" "$LIST_ERR (on retry); existing archive left untouched"
        break
      fi
    fi
  done
  if [ "$ok" != "0" ]; then
    FAILED=$((FAILED + 1)); rm -f "$out" "$out.err" "$listfile" "$dropfile" "$dropfile.nl"; return 1
  fi
  if ! mkdir -p "$destdir" || ! cp "$out" "$destdir/$name.tar.zst.partial" || ! mv -f "$destdir/$name.tar.zst.partial" "$destdir/$name.tar.zst"; then
    log ERROR dest-write "$label/$name" "could not place archive in $destdir"
    FAILED=$((FAILED + 1)); rm -f "$out" "$listfile" "$dropfile" "$dropfile.nl"; return 1
  fi
  size="$(stat -f %z "$out")"
  BYTES=$((BYTES + size)); ARCHIVED=$((ARCHIVED + 1))
  # Record the fingerprint taken BEFORE the build: an edit made while archiving then shows up as a
  # change next run instead of being silently treated as already backed up.
  echo "$fp" >"$fpfile"
  log INFO archived "$label/$name" "kind=$ENTRY_KIND entries=$count bytes=$size secret_like_skipped=$dropped"
  rm -f "$out" "$listfile" "$dropfile" "$dropfile.nl"
  return 0
}

# Calls "$1 label path" for every label=path in DNRB_ROOTS (newline or colon separated).
for_each_root() {
  local fn="$1" spec label root
  while IFS= read -r spec; do
    [ -z "$spec" ] && continue
    label="${spec%%=*}"; root="${spec#*=}"
    if [ -z "$label" ] || [ -z "$root" ] || [ "$label" = "$spec" ]; then
      log ERROR bad-root-spec "$spec" "expected label=path"; FAILED=$((FAILED + 1)); continue
    fi
    if [ ! -d "$root" ]; then
      log ERROR root-missing "$label" "$root"; FAILED=$((FAILED + 1)); continue
    fi
    "$fn" "$label" "$root"
  done < <(printf '%s\n' "$DNRB_ROOTS" | tr ':' '\n')
}

backup_root() {
  local label="$1" root="$2" entry
  for entry in "$root"/* "$root"/.[!.]*; do
    [ -d "$entry" ] && [ ! -L "$entry" ] || continue
    process_entry "$label" "$entry" "$(basename "$entry")" || true
  done
}

backup_dotfiles() {
  [ "$DNRB_DOTFILES_MODE" = "off" ] && { log SKIP dotfiles-off dotfiles "DNRB_DOTFILES_MODE=off"; return 0; }
  if [ ! -d "$DNRB_DOTFILES" ]; then
    log ERROR root-missing dotfiles "$DNRB_DOTFILES"; FAILED=$((FAILED + 1)); return 0
  fi
  local extra="" m snap="$DNRB_STAGING/dotfiles-coordination.db" db="$DNRB_DOTFILES/.coordination/coordination.db"
  DOTFILES_ENTRY=1
  SNAPSHOT_DB=""
  if [ "$DNRB_DOTFILES_MODE" = "proposal" ]; then
    extra="$DOTFILES_ALLOW_SUBTREES"
    for m in "$DNRB_DOTFILES"/.claude/projects/*/memory; do
      [ -d "$m" ] && extra="$extra ${m#"$DNRB_DOTFILES"/}"
    done
    if [ -f "$db" ]; then
      rm -f "$snap"
      if "$DNRB_SQLITE" "$db" ".backup '$snap'" 2>/dev/null &&
         [ "$("$DNRB_SQLITE" "$snap" 'PRAGMA integrity_check;' 2>/dev/null)" = "ok" ]; then
        SNAPSHOT_DB="$snap"
      else
        log ERROR db-snapshot dotfiles "sqlite .backup or integrity_check failed for $db"
        FAILED=$((FAILED + 1)); DOTFILES_ENTRY=0; rm -f "$snap"; return 0
      fi
    fi
  fi
  process_entry "dotfiles" "$DNRB_DOTFILES" "$(basename "$DNRB_DOTFILES")" "$extra" || true
  DOTFILES_ENTRY=0
  SNAPSHOT_DB=""
  rm -f "$snap"
}

orphan_report() {
  local label="$1" root="$2" archive
  [ -d "$DNRB_DEST/$label" ] || return 0
  for archive in "$DNRB_DEST/$label"/*.tar.zst "$DNRB_DEST/$label"/.*.tar.zst; do
    [ -f "$archive" ] || continue
    [ -d "$root/$(basename "$archive" .tar.zst)" ] || log WARN orphan-archive "$label/$(basename "$archive" .tar.zst)" "kept; review with prune"
  done
}

prune_root() {
  local label="$1" root="$2" archive name
  [ -d "$DNRB_DEST/$label" ] || return 0
  for archive in "$DNRB_DEST/$label"/*.tar.zst "$DNRB_DEST/$label"/.*.tar.zst; do
    [ -f "$archive" ] || continue
    name="$(basename "$archive" .tar.zst)"
    [ -d "$root/$name" ] && continue
    if [ "$PRUNE_APPLY" = "1" ]; then
      if rm -f "$archive"; then log INFO pruned "$label/$name" "$archive"
      else log ERROR prune-failed "$label/$name" "$archive"; FAILED=$((FAILED + 1)); fi
    else
      log INFO would-prune "$label/$name" "$archive (dry run; pass --apply to delete)"
    fi
  done
}

main() {
  local t0=$SECONDS status
  log INFO start run "mode=$MODE dotfiles_mode=$DNRB_DOTFILES_MODE dest=$DNRB_DEST"
  acquire_lock || { write_last_run "skipped-lock"; exit 0; }
  if [ "$MODE" = "prune" ]; then
    for_each_root prune_root
    write_last_run "prune"
    log INFO finish run "mode=prune failed=$FAILED"
    [ "$FAILED" = "0" ] && exit 0 || exit 2
  fi
  in_window_or_stale || { write_last_run "skipped-window"; exit 0; }
  check_preconditions || { write_last_run "skipped-precondition"; exit 3; }
  for_each_root backup_root
  backup_dotfiles
  for_each_root orphan_report
  status="ok"
  if [ "$FAILED" != "0" ]; then
    status="partial-failure"
    notify "Repo backup: $FAILED failure(s) (see log)"
  elif [ "$MODE" != "dry-run" ]; then
    echo "$DNRB_NOW_EPOCH" >"$DNRB_STATE_DIR/last_success_epoch"
  fi
  write_last_run "$status"
  log INFO finish run "mode=$MODE status=$status archived=$ARCHIVED unchanged=$UNCHANGED failed=$FAILED bytes=$BYTES seconds=$((SECONDS - t0))"
  [ "$FAILED" = "0" ] && exit 0 || exit 2
}

main
