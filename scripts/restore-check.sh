#!/usr/bin/env bash
# Verifies that the newest Forgejo dump in BACKUP_DIR can be extracted and has the expected content.
# Usage: BACKUP_DIR=/path scripts/restore-check.sh [archive.tar.gz]
#   Without an argument the newest forgejo-dump-*.tar.gz in BACKUP_DIR is checked.
#   Extraction happens in a temp dir that is removed afterwards. Nothing is restored.
#
# Restore procedure (manual, on a stopped instance):
#   1. Run this script on the archive you want to restore; proceed only if it passes.
#   2. cd forgejo && docker compose down
#   3. Extract: mkdir /tmp/restore && tar -xzf forgejo-dump-<stamp>.tar.gz -C /tmp/restore
#   4. Put the files back (paths in the dump, Forgejo container layout):
#        data/   -> /srv/forgejo/data/      (sqlite DB lives in data/ if no external DB is used)
#        repos/  -> /srv/forgejo/data/git/repositories/
#        app.ini -> /srv/forgejo/data/gitea/conf/app.ini   (contains secrets, keep mode 600)
#      Then fix ownership to the container user (git).
#   5. With an external DB, load forgejo-db.sql into an empty database
#      (e.g. psql/mysql < forgejo-db.sql). With sqlite no extra step is needed.
#   6. docker compose up -d, then check the web UI and run `forgejo doctor check --all`.
#   Practice this on a scratch host regularly; a backup that was never restored is untested.
set -euo pipefail

archive="${1:-}"
if [ -z "$archive" ]; then
  : "${BACKUP_DIR:?BACKUP_DIR must be set (or pass an archive path)}"
  archive="$(ls -1t "$BACKUP_DIR"/forgejo-dump-*.tar.gz 2> /dev/null | head -1 || true)"
  [ -n "$archive" ] || { echo "No forgejo-dump-*.tar.gz in $BACKUP_DIR" >&2; exit 1; }
fi
[ -f "$archive" ] || { echo "Archive not found: $archive" >&2; exit 1; }

umask 077
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

if ! tar -xzf "$archive" -C "$tmp"; then
  echo "FAIL: cannot extract $archive" >&2
  exit 1
fi

missing=0
need() { # need <description> <test-flag> <path>
  if [ ! "$2" "$tmp/$3" ]; then echo "FAIL: missing $1 ($3)" >&2; missing=1; fi
}
need "app.ini" -s app.ini
need "repos/ directory" -d repos
# Database: SQL dump or the sqlite file inside data/.
if [ ! -s "$tmp/forgejo-db.sql" ] && [ -z "$(find "$tmp/data" -name '*.db' -size +0 2> /dev/null | head -1)" ]; then
  echo "FAIL: missing database (forgejo-db.sql or data/*.db)" >&2
  missing=1
fi

[ "$missing" -eq 0 ] || exit 1
echo "OK: $archive contains database, app.ini and repos/"
