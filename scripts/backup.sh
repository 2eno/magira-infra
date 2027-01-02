#!/usr/bin/env bash
# Forgejo-Backup: erzeugt ein Dump-Archiv und löscht alte Archive.
# Konfiguration über Umgebungsvariablen:
#   BACKUP_DIR       Zielverzeichnis (Pflicht, kein Standardwert)
#   RETENTION_DAYS   Aufbewahrung in Tagen (Standard: 14)
#   FORGEJO_CONTAINER Containername (Standard: forgejo)
#   BACKUP_REMOTE    optional: Zielverzeichnis für rsync (z. B. user@host:/pfad oder lokaler Pfad);
#                    das neue Archiv wird nach der Inhaltsprüfung dorthin kopiert.
#                    Schlägt die Kopie fehl, endet das Skript mit Fehler (lokales Archiv bleibt).
#                    Solange die Kopie fehlschlägt, läuft auch keine Rotation: lokale Archive
#                    sammeln sich an und können die Platte füllen.
#                    Die Kopien am Ziel werden nie rotiert; dort selbst aufräumen.
#                    Unter der systemd-Unit mit Sandbox: ein lokales Ziel in ReadWritePaths eintragen;
#                    SSH-Schlüssel unter /root oder /home sind wegen ProtectHome nicht lesbar.
#   Wiederherstellung und Prüfung: siehe scripts/restore-check.sh
set -euo pipefail

: "${BACKUP_DIR:?BACKUP_DIR muss gesetzt sein}"
RETENTION_DAYS="${RETENTION_DAYS:-14}"
CONTAINER="${FORGEJO_CONTAINER:-forgejo}"

case "$RETENTION_DAYS" in
  '' | *[!0-9]*) echo "RETENTION_DAYS muss eine Zahl sein" >&2; exit 1 ;;
esac

# Dump enthält app.ini-Secrets und die DB: nur für den Eigentümer lesbar.
umask 077
mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"

# Prevent concurrent backup runs.
exec 9>"$BACKUP_DIR/.lock"
flock -n 9 || { echo 'Backup läuft bereits' >&2; exit 1; }
# Reste hart abgebrochener Läufe (SIGKILL, OOM, Stromausfall; der EXIT-Trap lief nicht).
# Erst mit gehaltenem Lock: dann gehören sie keinem laufenden Backup.
d='[0-9]'
part="forgejo-dump-$d$d$d$d$d$d$d$d-$d$d$d$d$d$d.tar.gz.part"
find "$BACKUP_DIR" -maxdepth 1 -type f \( -name "$part" -o -name "$part.list" \) \
  -delete -printf 'Rest eines früheren Laufs gelöscht: %p\n'
stamp="$(date +%Y%m%d-%H%M%S)"
target="$BACKUP_DIR/forgejo-dump-$stamp.tar.gz"
tmp="$target.part"
listing="$tmp.list"
trap 'rm -f "$tmp" "$listing"' EXIT

# Dump nach stdout streamen (Logs gehen auf stderr).
docker exec -u git "$CONTAINER" forgejo dump --type tar.gz --file - > "$tmp"

if [ ! -s "$tmp" ]; then
  echo "Dump ist leer, Abbruch" >&2
  exit 1
fi
# Liste in eine Datei statt "tar | grep -q": mit pipefail könnte SIGPIPE einen Fehler vortäuschen.
tar -tzf "$tmp" > "$listing"
missing=0
for entry in forgejo-db.sql app.ini; do
  if ! grep -qxF "$entry" "$listing"; then
    echo "Dump unvollständig, es fehlt: $entry" >&2
    missing=1
  fi
done
[ "$missing" -eq 0 ] || exit 1
mv "$tmp" "$target"
echo "Backup erstellt: $target"

# Optionale Kopie außerhalb des Hosts; Fehler => Exit != 0, lokales Archiv bleibt.
if [ -n "${BACKUP_REMOTE:-}" ]; then
  # Immer als Verzeichnis behandeln, sonst legt rsync ggf. eine einzelne Datei an, die jeder
  # Lauf überschreibt. "host:" bleibt unverändert ("host:/" wäre das Wurzelverzeichnis).
  remote="$BACKUP_REMOTE"
  case "$remote" in
    */ | *:) ;;
    *) remote="$remote/" ;;
  esac
  if ! rsync -a -- "$target" "$remote"; then
    echo "Kopie nach BACKUP_REMOTE fehlgeschlagen; lokales Archiv bleibt: $target" >&2
    exit 1
  fi
  echo "Archiv kopiert nach BACKUP_REMOTE"
fi

# Rotation erst nach erfolgreichem Dump.
find "$BACKUP_DIR" -maxdepth 1 -type f -name 'forgejo-dump-*.tar.gz' \
  -mtime +"$RETENTION_DAYS" -print -delete
