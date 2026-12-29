#!/usr/bin/env bash
# Prüft, ob das neueste Forgejo-Dump in BACKUP_DIR entpackbar ist und die erwarteten Inhalte hat.
# Aufruf: BACKUP_DIR=/pfad scripts/restore-check.sh [archiv.tar.gz]
#   Ohne Argument wird das neueste forgejo-dump-*.tar.gz in BACKUP_DIR geprüft.
#   Entpackt wird in ein temporäres Verzeichnis, das danach gelöscht wird. Es wird nichts wiederhergestellt.
#
# Die Prüfung ist grob: als Datenbank genügt auch eine beliebige nicht leere *.db unter data/.
# Die Wiederherstellung unten braucht aber forgejo-db.sql. Das SQL wird nicht probeweise geladen
# (das macht nur tests/smoke.sh in CI, mit dem Dump einer Wegwerf-Instanz).
#
# Wiederherstellung (manuell, als root). Durchgespielt mit einem Test-Dump und Forgejo 17.0.2
# (sqlite3) in einem Wegwerf-Container, nicht mit den Produktivdaten.
# Layout: data/ im Dump = /data/gitea im Container = /srv/forgejo/data/gitea auf dem Host.
#   1. Dieses Skript auf dem gewünschten Archiv ausführen; nur bei Erfolg weitermachen.
#   2. Im Repo-Checkout: cd forgejo && docker compose down   (Schritte 3-7 im selben Terminal)
#   3. Privat entpacken (enthält Secrets) und den alten Datenstand beiseitelegen, nicht löschen:
#        R=$(mktemp -d)
#        tar -xzf /pfad/forgejo-dump-<stamp>.tar.gz -C "$R"
#        D=/srv/forgejo/data
#        OLD=$D.old-$(date +%s)
#        if [ -e "$D" ]; then mv "$D" "$OLD"; fi
#   4. Dateien zurücklegen:
#        mkdir -p "$D/gitea/conf" "$D/git/repositories" "$D/git/lfs" "$D/git/.ssh" "$D/gitea/log"
#        cp -a "$R/data/." "$D/gitea/"
#        cp -a "$R/repos/." "$D/git/repositories/"
#        if [ -d "$D/gitea/lfs" ]; then cp -a "$D/gitea/lfs/." "$D/git/lfs/" && rm -rf "$D/gitea/lfs"; fi
#        install -m 600 "$R/app.ini" "$D/gitea/conf/app.ini"
#   5. Datenbank aus forgejo-db.sql neu aufbauen. Die mitkopierte gitea.db (samt -wal/-shm) stammt
#      aus der laufenden Instanz und kann inkonsistent sein, deshalb zuerst entfernen.
#      sqlite3 aus dem Forgejo-Image verwenden: ältere Versionen (< 3.50) kennen unistr() nicht.
#        rm -f "$D/gitea/gitea.db" "$D/gitea/gitea.db-wal" "$D/gitea/gitea.db-shm"
#        docker compose run --rm --no-deps -T --entrypoint sqlite3 forgejo \
#          -bail /data/gitea/gitea.db < "$R/forgejo-db.sql"
#      Bei einem Fehler hier nicht weitermachen.
#   6. SSH-Hostschlüssel sind nicht im Dump. Falls vorhanden, aus dem alten Stand übernehmen (sonst
#      entstehen neue und SSH-Clients warnen). Danach Besitzer auf den Container-Benutzer setzen:
#        if [ -d "$OLD/ssh" ]; then cp -a "$OLD/ssh" "$D/"; fi
#        chown -R 1000:1000 "$D"
#      (git/.ssh und gitea/log müssen vor dem chown existieren: legt das Image sie selbst an,
#      gehören sie root; dann startet Forgejo nicht bzw. kann nicht loggen.)
#   7. docker compose up -d, dann authorized_keys (nicht im Dump) neu erzeugen und prüfen:
#        docker exec -u git forgejo forgejo admin regenerate keys
#        docker exec -u git forgejo forgejo doctor check --all
#      Danach die Weboberfläche prüfen.
#   8. Aufräumen: rm -rf "$R". Wenn alles stimmt, auch $OLD löschen (enthält Secrets).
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
