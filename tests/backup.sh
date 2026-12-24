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
  fail)
    d="$(mktemp -d)"; echo data > "$d/file"
    tar -czf "$d/archive.tar.gz" -C "$d" file
    cat "$d/archive.tar.gz"
    rm -rf "$d"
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

# (4) non-numeric RETENTION_DAYS is rejected before anything happens
for bad in abc 1.5 -3 "7 days"; do
  setup
  STUB_MODE=valid RETENTION_DAYS="$bad" bash "$SCRIPT" > /dev/null 2>&1; rc=$?
  check "RETENTION_DAYS='$bad' is rejected" ne "$rc" 0
  check "RETENTION_DAYS='$bad' creates no archive" eq "$(new_archives)" 0
  check "RETENTION_DAYS='$bad' deletes nothing" exists forgejo-dump-old.tar.gz
done

echo
if [ "$fails" -eq 0 ]; then echo "all tests passed"; else echo "$fails test(s) failed"; exit 1; fi
