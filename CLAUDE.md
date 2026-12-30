# magira-infra

Infrastruktur als Code für das Heim-Git: Forgejo-Server und Forgejo-Runner (Docker Compose). Enthält keine Geheimnisse.

## Prüfen (nur Syntax, ohne Netz/Hosts)
- `(cd forgejo && docker compose config -q)`
- `(cd runner && docker compose config -q)`
- Beide liefern Exit 0 (geprüft, <1 s). Nie `up`, `pull`, `exec` o. Ä. ausführen.

## Struktur
- `forgejo/docker-compose.yml`: Forgejo-Server (Image-Tag gepinnt, SQLite, Ports 3300/2222).
- `runner/docker-compose.yml`: Docker-in-Docker plus Forgejo-Runner.
- `.gitignore`: schließt `.env`/`*.env` aus.

## Harte Regeln
- always_critical: jeder PR braucht Zenos Freigabe. Nie mergen.
- Niemals Geheimnisse, Tokens, Passwörter, Registrierungs-Tokens oder `.env`-Dateien committen. Werte gehören in nicht eingecheckte `.env`-Dateien.
- Keine Befehle gegen echte Hosts (kein docker/ssh/curl auf Produktivsysteme, keine Container starten).
- Image-Tags gepinnt lassen (kein `latest`); Versionsänderungen nur auf ausdrücklichen Auftrag.
- Nicht ändern ohne Auftrag: Ports, Volume-Pfade (`/srv/...`), Domain/ROOT_URL, `privileged` beim DinD, `DISABLE_REGISTRATION`.
