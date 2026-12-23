#!/usr/bin/env bash
# Prüft, ob das neueste Forgejo-Dump in BACKUP_DIR entpackbar ist und die erwarteten Inhalte hat.
# Aufruf: BACKUP_DIR=/pfad scripts/restore-check.sh [archiv.tar.gz]
#   Ohne Argument wird das neueste forgejo-dump-*.tar.gz in BACKUP_DIR geprüft.
#   Entpackt wird in ein temporäres Verzeichnis, das danach gelöscht wird. Es wird nichts wiederhergestellt.
#
# Wiederherstellung (manuell, bei gestoppter Instanz).
# ACHTUNG: UNGEPRÜFT. Die Pfade unten stammen aus dem üblichen Forgejo-Dump-Layout
# (app.ini, data/, repos/, forgejo-db.sql) und dem Volume /srv/forgejo/data:/data aus
# forgejo/docker-compose.yml; sie wurden noch nicht mit einem echten Dump dieses Setups
# durchgespielt. Vor dem ersten Ernstfall auf einem Testhost nachvollziehen und hier korrigieren.
#   1. Dieses Skript auf dem gewünschten Archiv ausführen; nur bei Erfolg weitermachen.
#   2. cd forgejo && docker compose down
#   3. Entpacken: mkdir /tmp/restore && tar -xzf forgejo-dump-<stamp>.tar.gz -C /tmp/restore
#   4. Dateien zurücklegen (Pfade im Container-Layout, Host-Pfad = /srv/forgejo/data):
#        data/   -> /srv/forgejo/data/      (bei sqlite liegt die DB in data/)
#        repos/  -> /srv/forgejo/data/git/repositories/
#        app.ini -> /srv/forgejo/data/gitea/conf/app.ini   (enthält Secrets, Modus 600)
#      Danach Besitzer auf den Container-Benutzer (git) setzen.
#   5. Bei externer DB forgejo-db.sql in eine leere Datenbank laden (psql/mysql < forgejo-db.sql).
#      Bei sqlite ist kein weiterer Schritt nötig.
#   6. docker compose up -d, dann Weboberfläche prüfen und `forgejo doctor check --all` ausführen.
#   Regelmäßig auf einem Testhost üben; ein nie wiederhergestelltes Backup ist ungetestet.
set -euo pipefail

archive="${1:-}"
if [ -z "$archive" ]; then
  : "${BACKUP_DIR:?BACKUP_DIR muss gesetzt sein (oder Archivpfad übergeben)}"
  # ls -t sortiert nach Änderungszeit; die Dateinamen folgen dem festen Muster.
  # shellcheck disable=SC2012
  archive="$(ls -1t "$BACKUP_DIR"/forgejo-dump-*.tar.gz 2> /dev/null | head -1 || true)"
  [ -n "$archive" ] || { echo "Kein forgejo-dump-*.tar.gz in $BACKUP_DIR" >&2; exit 1; }
fi
[ -f "$archive" ] || { echo "Archiv nicht gefunden: $archive" >&2; exit 1; }

umask 077
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

if ! tar -xzf "$archive" -C "$tmp"; then
  echo "FAIL: Archiv nicht entpackbar: $archive" >&2
  exit 1
fi

missing=0
need() { # need <Beschreibung> <test-flag> <pfad>
  if ! test "$2" "$tmp/$3"; then echo "FAIL: fehlt: $1 ($3)" >&2; missing=1; fi
}
need "app.ini" -s app.ini
need "Verzeichnis repos/" -d repos
# Datenbank: SQL-Dump oder sqlite-Datei in data/.
if [ ! -s "$tmp/forgejo-db.sql" ] && [ -z "$(find "$tmp/data" -name '*.db' -size +0 2> /dev/null | head -1)" ]; then
  echo "FAIL: Datenbank fehlt (forgejo-db.sql oder data/*.db)" >&2
  missing=1
fi

[ "$missing" -eq 0 ] || exit 1
echo "OK: $archive enthält Datenbank, app.ini und repos/"
