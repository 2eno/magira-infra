#!/usr/bin/env bash
# Tests for scripts/backup.sh: success, failure paths and rotation.
# Plain bash, no dependencies. A fake `docker` on PATH emits the dump stream.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/backup.sh"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Fake docker: STUB_MODE selects a valid tar.gz, an empty stream or garbage.
mkdir -p "$WORK/bin"
cat > "$WORK/bin/docker" <<'STUB'
#!/usr/bin/env bash
case "${STUB_MODE:-valid}" in
  valid)
    d="$(mktemp -d)"; echo data > "$d/file"
    tar -czf - -C "$d" file; rm -rf "$d" ;;
  empty) : ;;
  corrupt) echo "this is not a gzip stream" ;;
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
