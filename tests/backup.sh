#!/usr/bin/env bash
# Tests for scripts/backup.sh: success, failure paths, rotation, and safety
# properties (set -e for docker exit codes, umask/chmod for permissions,
# BACKUP_DIR guard). Plain bash, no dependencies. A fake `docker` on PATH
# emits the dump stream.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/backup.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Fake docker: STUB_MODE selects a valid tar.gz, one lacking a required entry,
# an empty stream or garbage.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/docker" <<'STUB'
#!/usr/bin/env bash
dump() { # dump <entry...>: tar.gz with these entries on stdout
  local d f
  d="$(mktemp -d)"
  for f in "$@"; do echo data > "$d/$f"; done
  tar -czf - -C "$d" "$@"; rm -rf "$d"
}
case "${STUB_MODE:-valid}" in
  valid) dump forgejo-db.sql app.ini ;;
  nodb) dump app.ini ;;
  noappini) dump forgejo-db.sql ;;
  empty) : ;;
  corrupt) echo "this is not a gzip stream" ;;
  fail)
    dump forgejo-db.sql app.ini
    exit 1 ;;
esac
STUB
chmod +x "$WORK/bin/docker"
export PATH="$WORK/bin:$PATH"

fails=0
check() { # check <description> <command...>
  local d="$1"; shift
  if "$@"; then echo "ok   - $d"; else echo "FAIL - $d"; fails=$((fails + 1)); fi
}

# Fresh backup dir with old/new archives and old files that must survive rotation.
setup() {
  BACKUP_DIR="$WORK/backups"
  rm -rf "$BACKUP_DIR"; mkdir -p "$BACKUP_DIR"
  export BACKUP_DIR
  touch -d '30 days ago' "$BACKUP_DIR/forgejo-dump-old.tar.gz"
  touch "$BACKUP_DIR/forgejo-dump-new.tar.gz"
  for f in other.tar.gz forgejo-dump-old.tar.gz.sig forgejo-dump-old.tar.gz.part \
           forgejo-dump-old.txt notes.txt; do
    touch -d '30 days ago' "$BACKUP_DIR/$f"
  done
}
exists() { [ -e "$BACKUP_DIR/$1" ]; }
missing() { [ ! -e "$BACKUP_DIR/$1" ]; }
# Counts freshly created (timestamped) files; the fixtures are named differently.
new_archives() { ls "$BACKUP_DIR"/forgejo-dump-2*.tar.gz 2> /dev/null | wc -l; }
new_parts() { ls "$BACKUP_DIR"/forgejo-dump-2*.part 2> /dev/null | wc -l; }
is_targz() { tar -tzf "$(ls "$BACKUP_DIR"/forgejo-dump-2*.tar.gz | head -1)" > /dev/null; }
eq() { [ "$1" -eq "$2" ]; }
ne() { [ "$1" -ne "$2" ]; }
KEEP="other.tar.gz forgejo-dump-old.tar.gz.sig forgejo-dump-old.tar.gz.part forgejo-dump-old.txt notes.txt"

# (1) valid dump creates the target file; (3) rotation removes only old matching files
setup
STUB_MODE=valid RETENTION_DAYS=14 bash "$SCRIPT" > /dev/null 2>&1; rc=$?
check "valid dump exits 0" eq "$rc" 0
check "valid dump creates target archive" eq "$(new_archives)" 1
check "created archive is a valid tar.gz" is_targz
check "no .part file left after success" eq "$(new_parts)" 0
check "rotation removes old forgejo-dump-*.tar.gz" missing forgejo-dump-old.tar.gz
check "rotation keeps recent archive" exists forgejo-dump-new.tar.gz
for f in $KEEP; do
  check "rotation does not touch $f" exists "$f"
done

# (2) empty and corrupt dumps: non-zero exit, no .part, nothing deleted
for mode in empty corrupt; do
  setup
  STUB_MODE=$mode RETENTION_DAYS=14 bash "$SCRIPT" > /dev/null 2>&1; rc=$?
  check "$mode dump exits non-zero" ne "$rc" 0
  check "$mode dump creates no new archive" eq "$(new_archives)" 0
  check "$mode dump leaves no .part file" eq "$(new_parts)" 0
  check "$mode dump deletes no old archive" exists forgejo-dump-old.tar.gz
  for f in $KEEP; do
    check "$mode dump keeps $f" exists "$f"
  done
done

# (5) fail mode: docker exec exits non-zero after writing a valid tar.gz (container stopped mid-dump)
# Regression test: if set -e is dropped or the call uses || true, a partial dump gets
# moved to the target and good archives may be rotated away.
STUB_MODE=fail RETENTION_DAYS=14 bash "$SCRIPT" > /dev/null 2>&1; rc=$?
check "fail dump exits non-zero" ne "$rc" 0
check "fail dump creates no new archive" eq "$(new_archives)" 0
check "fail dump leaves no .part file" eq "$(new_parts)" 0
check "fail dump keeps old archive" exists forgejo-dump-old.tar.gz

# (6) file permissions: backup dir gets 700, archive gets 600
# Start from a world-accessible directory and lenient umask to prove the script
# enforces umask 077 and chmod 700 regardless.
setup
(
  umask 022
  rm -rf "$BACKUP_DIR"; mkdir -p "$BACKUP_DIR"
  chmod 755 "$BACKUP_DIR"
  STUB_MODE=valid bash "$SCRIPT" > /dev/null 2>&1
)
dir_mode="$(stat -c '%a' "$BACKUP_DIR")"
archive="$(ls "$BACKUP_DIR"/forgejo-dump-2*.tar.gz | head -1)"
archive_mode="$(stat -c '%a' "$archive")"
check "backup dir has mode 700" eq "$dir_mode" 700
check "archive has mode 600" eq "$archive_mode" 600

# (7) unset BACKUP_DIR must be rejected by the explicit guard
# Run the unmodified script with BACKUP_DIR unset; capture stderr to verify
# the guard's own message (not just set -u's generic "unbound variable").
rm -f "$BACKUP_DIR"/forgejo-dump-2*.tar.gz "$BACKUP_DIR"/forgejo-dump-2*.part
setup
{ env -u BACKUP_DIR bash "$SCRIPT"; } > /dev/null 2>"$WORK/guard-stderr"
rc=$?
check "unset BACKUP_DIR is rejected (guard)" ne "$rc" 0
check "guard prints its own message on stderr" grep -q "BACKUP_DIR muss gesetzt sein" "$WORK/guard-stderr"

# (9) a dump lacking a required entry is rejected before mv, remote copy and rotation
for case in nodb:forgejo-db.sql noappini:app.ini; do
  mode="${case%%:*}"; entry="${case#*:}"
  setup
  REMOTE="$WORK/remote-$mode"; mkdir -p "$REMOTE"
  : > "$BACKUP_DIR/.lock"
  before="$(ls -A "$BACKUP_DIR")"
  STUB_MODE="$mode" RETENTION_DAYS=14 BACKUP_REMOTE="$REMOTE" \
    bash "$SCRIPT" > "$WORK/out" 2> "$WORK/err"; rc=$?
  check "dump without $entry exits non-zero" ne "$rc" 0
  check "dump without $entry names it on stderr" grep -qF "$entry" "$WORK/err"
  check "dump without $entry creates no new archive" eq "$(new_archives)" 0
  # Same file list as before: no new archive, .part or listing file, nothing rotated.
  check "dump without $entry leaves no file behind" test "$(ls -A "$BACKUP_DIR")" = "$before"
  check "dump without $entry keeps the old archive" exists forgejo-dump-old.tar.gz
  check "dump without $entry copies nothing to the remote" test "$(ls -A "$REMOTE")" = ""
  check "dump without $entry prints no listing" test "$(cat "$WORK/out")" = ""
done

# (10) leftovers of hard-killed runs (no EXIT trap) are removed by the next run
STALE="forgejo-dump-20200101-000000.tar.gz.part forgejo-dump-20200101-000000.tar.gz.part.list"
setup
for f in $STALE; do touch "$BACKUP_DIR/$f"; done
STUB_MODE=valid bash "$SCRIPT" > "$WORK/out" 2> /dev/null; rc=$?
check "run with stale leftovers exits 0" eq "$rc" 0
for f in $STALE; do
  check "stale $f is removed" missing "$f"
  check "removal of $f is logged" grep -q "$f\$" "$WORK/out"
done
for f in $KEEP; do
  check "stale cleanup keeps $f" exists "$f"
done

# (8) concurrent run is rejected: hold the lock and expect failure.
# No subshell here: `check` must update `fails` in the main shell.
setup
exec 8> "$BACKUP_DIR/.lock"
check "test holds the backup lock" flock -n 8
# These could belong to the run holding the lock.
for f in $STALE; do touch "$BACKUP_DIR/$f"; done
STUB_MODE=valid RETENTION_DAYS=14 bash "$SCRIPT" > /dev/null 2> "$WORK/err" 8>&-; rc=$?
exec 8>&-
check "concurrent backup is rejected" ne "$rc" 0
check "concurrent backup prints 'läuft bereits' on stderr" \
  eq "$(grep -c 'läuft bereits' "$WORK/err")" 1
check "concurrent backup creates no new archive" eq "$(new_archives)" 0
check "concurrent backup deletes no old archive" exists forgejo-dump-old.tar.gz
for f in $STALE; do
  check "concurrent backup keeps $f" exists "$f"
done

# (4) non-numeric RETENTION_DAYS is rejected before anything happens
for bad in abc 1.5 -3 "7 days"; do
  setup
  STUB_MODE=valid RETENTION_DAYS="$bad" bash "$SCRIPT" > /dev/null 2>&1; rc=$?
  check "RETENTION_DAYS='$bad' is rejected" ne "$rc" 0
  check "RETENTION_DAYS='$bad' creates no archive" eq "$(new_archives)" 0
  check "RETENTION_DAYS='$bad' deletes nothing" exists forgejo-dump-old.tar.gz
done

# (5) BACKUP_REMOTE: unset = unchanged, local path = copy, failing copy = non-zero, local archive stays
setup
REMOTE="$WORK/remote"; rm -rf "$REMOTE"; mkdir -p "$REMOTE"
STUB_MODE=valid BACKUP_REMOTE="$REMOTE/" bash "$SCRIPT" > /dev/null 2>&1; rc=$?
check "BACKUP_REMOTE copy exits 0" eq "$rc" 0
check "BACKUP_REMOTE receives the archive" eq "$(ls "$REMOTE"/forgejo-dump-2*.tar.gz 2> /dev/null | wc -l)" 1
setup
STUB_MODE=valid BACKUP_REMOTE="$WORK/no/such/dir/x/" bash "$SCRIPT" > /dev/null 2>&1; rc=$?
check "failing remote copy exits non-zero" ne "$rc" 0
check "failing remote copy keeps local archive" eq "$(new_archives)" 1
setup
STUB_MODE=valid bash "$SCRIPT" > /dev/null 2>&1; rc=$?
check "BACKUP_REMOTE unset exits 0" eq "$rc" 0

# A destination without trailing slash is a directory too, never a single file that gets overwritten.
setup
REMOTE="$WORK/noslash"; rm -rf "$REMOTE"
STUB_MODE=valid BACKUP_REMOTE="$REMOTE" bash "$SCRIPT" > /dev/null 2>&1; rc=$?
check "BACKUP_REMOTE without slash exits 0" eq "$rc" 0
check "BACKUP_REMOTE without slash creates a directory" test -d "$REMOTE"
check "archive is inside that directory" eq "$(ls "$REMOTE"/forgejo-dump-2*.tar.gz 2> /dev/null | wc -l)" 1

# SSH targets: a fake rsync records the destination it was given.
mkdir -p "$WORK/sshbin"
cat > "$WORK/sshbin/rsync" <<'STUB'
#!/usr/bin/env bash
printf '%s' "${@: -1}" > "$RSYNC_DEST_FILE"
STUB
chmod +x "$WORK/sshbin/rsync"
dest_for() { # dest_for <BACKUP_REMOTE>: prints the destination passed to rsync
  setup
  RSYNC_DEST_FILE="$WORK/dest" PATH="$WORK/sshbin:$PATH" BACKUP_REMOTE="$1" bash "$SCRIPT" > /dev/null 2>&1
  cat "$WORK/dest"
}
check "SSH path gets a trailing slash" test "$(dest_for user@host:/srv/b)" = "user@host:/srv/b/"
check "SSH path with slash is unchanged" test "$(dest_for user@host:/srv/b/)" = "user@host:/srv/b/"
# "host:/" would be the remote root instead of the home directory.
check "SSH home target is unchanged" test "$(dest_for user@host:)" = "user@host:"

# (6) restore-check.sh: passes on a fresh dump, fails on corrupt/incomplete archives
RC="$ROOT/scripts/restore-check.sh"
mk="$WORK/mk"; rm -rf "$mk"; mkdir -p "$mk/repos" "$mk/data"
echo x > "$mk/app.ini"; echo x > "$mk/forgejo-db.sql"
# Explicit, strictly increasing mtimes: the newest archive is chosen by mtime.
age() { touch -d "$2 minutes ago" "$BACKUP_DIR/$1"; }
setup; tar -czf "$BACKUP_DIR/forgejo-dump-2good.tar.gz" -C "$mk" .
age forgejo-dump-new.tar.gz 50   # fixture from setup must not be the newest
age forgejo-dump-2good.tar.gz 40
bash "$RC" > /dev/null 2>&1; rc=$?
check "restore-check passes on complete dump" eq "$rc" 0
rm "$mk/forgejo-db.sql"; echo x > "$mk/data/forgejo.db"
tar -czf "$BACKUP_DIR/forgejo-dump-3sqlite.tar.gz" -C "$mk" .
age forgejo-dump-3sqlite.tar.gz 30
bash "$RC" > /dev/null 2>&1; rc=$?
check "restore-check passes with sqlite file" eq "$rc" 0
rm "$mk/data/forgejo.db"; tar -czf "$BACKUP_DIR/forgejo-dump-4nodb.tar.gz" -C "$mk" .
age forgejo-dump-4nodb.tar.gz 20
bash "$RC" > /dev/null 2>&1; rc=$?
check "restore-check fails without database" ne "$rc" 0
echo "not gzip" > "$BACKUP_DIR/forgejo-dump-5bad.tar.gz"
age forgejo-dump-5bad.tar.gz 10
bash "$RC" > /dev/null 2>&1; rc=$?
check "restore-check fails on corrupt archive" ne "$rc" 0

echo
if [ "$fails" -eq 0 ]; then echo "all tests passed"; else echo "$fails test(s) failed"; exit 1; fi
