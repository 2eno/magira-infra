---
paths:
  - "**/docker-compose.yml"
---
# Compose-Dateien
- Nach jeder Änderung `docker compose config -q` im jeweiligen Ordner ausführen.
- Forgejo-Konfiguration über `FORGEJO__<abschnitt>__<schlüssel>`-Umgebungsvariablen.
- Keine Klartext-Zugangsdaten; Secrets per `env_file`/`.env` (git-ignoriert) referenzieren.
- Das DinD-API-Port (2375, ohne TLS) darf nie per `ports:` nach außen veröffentlicht werden.
