#!/usr/bin/env bash
# Forgejo-Backup: erzeugt ein Dump-Archiv und löscht alte Archive.
# Konfiguration über Umgebungsvariablen:
#   BACKUP_DIR       Zielverzeichnis (Pflicht, kein Standardwert)
#   RETENTION_DAYS   Aufbewahrung in Tagen (Standard: 14)
#   FORGEJO_CONTAINER Containername (Standard: forgejo)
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
stamp="$(date +%Y%m%d-%H%M%S)"
target="$BACKUP_DIR/forgejo-dump-$stamp.tar.gz"
tmp="$target.part"
trap 'rm -f "$tmp"' EXIT

# Dump nach stdout streamen (Logs gehen auf stderr).
docker exec -u git "$CONTAINER" forgejo dump --type tar.gz --file - > "$tmp"

if [ ! -s "$tmp" ]; then
  echo "Dump ist leer, Abbruch" >&2
  exit 1
fi
tar -tzf "$tmp" > /dev/null
mv "$tmp" "$target"
echo "Backup erstellt: $target"

# Rotation erst nach erfolgreichem Dump.
find "$BACKUP_DIR" -maxdepth 1 -type f -name 'forgejo-dump-*.tar.gz' \
  -mtime +"$RETENTION_DAYS" -print -delete
