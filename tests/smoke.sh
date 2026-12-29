#!/usr/bin/env bash
# Smoke test: boot the pinned Forgejo image with the hardened settings from
# forgejo/docker-compose.yml, run scripts/backup.sh against it and load the
# dumped database into a fresh SQLite file.
# Needs docker (with compose) and curl. Never prints SQL, archive contents or app.ini.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TIMEOUT="${SMOKE_TIMEOUT:-120}"
WORK="$(mktemp -d)"
# Unique name: must never collide with a real "forgejo" container on the host.
export SMOKE_NAME="forgejo-smoke-$$"
compose=(docker compose -p "$SMOKE_NAME"
  -f "$ROOT/forgejo/docker-compose.yml" -f "$ROOT/tests/smoke.compose.yml")

cleanup() {
  rc=$?
  if [ "$rc" -ne 0 ]; then
    echo "--- container log (last 50 lines) ---" >&2
    "${compose[@]}" logs --no-color --tail 50 >&2 || true
  fi
  docker stop "$SMOKE_NAME" > /dev/null 2>&1 || true
  "${compose[@]}" down --volumes --timeout 10 > /dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

fail() { echo "FAIL - $1" >&2; exit 1; }

"${compose[@]}" up -d
address="$("${compose[@]}" port forgejo 3000)"

deadline=$((SECONDS + TIMEOUT))
until [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://$address/api/healthz")" = 200 ]; do
  [ "$SECONDS" -lt "$deadline" ] || fail "no HTTP 200 from /api/healthz within ${TIMEOUT}s"
  sleep 2
done
echo "ok   - /api/healthz returns 200"

# "forgejo dump" fails while no repository has ever been created, and the dump of
# an empty repository directory has no repos/ entry, which restore-check.sh
# requires. Create a bare repository as on an instance that is in use.
docker exec -u git "$SMOKE_NAME" git init --quiet --bare /data/git/repositories/smoke-user/smoke.git

# Known data to look for in the restored database. stdout would show the password.
docker exec -u git "$SMOKE_NAME" forgejo admin user create --username smoke-user \
  --email smoke-user@example.invalid --random-password > /dev/null

BACKUP_DIR="$WORK/backups" FORGEJO_CONTAINER="$SMOKE_NAME" bash "$ROOT/scripts/backup.sh"

# The listing goes to a file, not to the log.
tar -tzf "$WORK"/backups/forgejo-dump-*.tar.gz > "$WORK/listing"
for entry in forgejo-db.sql app.ini; do
  grep -qxF "$entry" "$WORK/listing" || fail "backup lacks $entry"
  echo "ok   - backup contains $entry"
done

archive="$(echo "$WORK"/backups/forgejo-dump-*.tar.gz)"
bash "$ROOT/scripts/restore-check.sh" "$archive"

# Step 5 of the restore procedure in scripts/restore-check.sh, but into a new
# database outside /data. sqlite3 errors quote the SQL, so discard all output.
db=/tmp/restore-test.db
tar -xzf "$archive" -C "$WORK" forgejo-db.sql
docker exec -i -u git "$SMOKE_NAME" sqlite3 -bail "$db" < "$WORK/forgejo-db.sql" > /dev/null 2>&1 \
  || fail "sqlite3 could not load forgejo-db.sql"
echo "ok   - forgejo-db.sql loads into a fresh database"

query() { docker exec -u git "$SMOKE_NAME" sqlite3 -bail "$db" "$1" 2> /dev/null; }
[ "$(query 'PRAGMA integrity_check;')" = ok ] || fail "integrity_check of the restored database is not ok"
echo "ok   - integrity_check of the restored database"
[ "$(query "SELECT count(*) FROM user WHERE lower_name = 'smoke-user';")" = 1 ] \
  || fail "test user missing in the restored database"
echo "ok   - test user exists in the restored database"
