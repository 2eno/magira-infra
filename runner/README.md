# Forgejo Runner

Runner mit Docker-in-Docker (`docker:29.10.2-dind`, auf Patchversion gepinnt).

## Einrichtung

Gilt für eine Neuinstallation und für die Wiederherstellung nach Verlust des Hosts.
Alle Befehle laufen auf dem Runner-Host im Verzeichnis `runner/` dieses Repositorys.

1. **Datenverzeichnis anlegen.** Der Runner läuft als UID/GID 1001 und muss darin
   schreiben können (es ist im Container `/data`, zugleich Arbeits- und Home-Verzeichnis):

   ```sh
   sudo mkdir -p /srv/forgejo-runner/data
   sudo chown 1001:1001 /srv/forgejo-runner/data
   ```

2. **Runner registrieren.** In Forgejo die Runner-Verwaltung der gewünschten Ebene öffnen
   (Instanz, Organisation, Benutzer oder Repository) und einen neuen Runner anlegen.
   Forgejo zeigt danach UUID und Token an. `forgejo-runner register` ist veraltet
   und wird hier nicht verwendet.

3. **Konfiguration ablegen.**

   ```sh
   sudo install -o 1001 -g 1001 -m 600 config.example.yml /srv/forgejo-runner/data/config.yml
   sudoedit /srv/forgejo-runner/data/config.yml
   ```

   Den Block `server:` einkommentieren und die URL der Forgejo-Instanz sowie die UUID
   eintragen.

4. **Token ablegen.** Das Token steht in einer eigenen Datei, nicht in `config.yml`:

   ```sh
   sudo install -o 1001 -g 1001 -m 600 /dev/null /srv/forgejo-runner/data/token
   sudoedit /srv/forgejo-runner/data/token
   ```

5. **Starten und prüfen.**

   ```sh
   docker compose up -d
   docker compose logs -f runner
   ```

   Der Runner muss anschließend in Forgejo als online erscheinen.

Die Einstellungen (Labels, `capacity`, Optionen für Job-Container) werden in
`config.example.yml` gepflegt. Job-Container laufen ohne `privileged` und ohne
zusätzliche Volumes. Änderungen nach `config.yml` auf dem Host übernehmen und mit
`docker compose restart runner` aktivieren.

## Herunterfahren

Bei `docker compose stop`, `restart` und `down` erhält der Runner SIGTERM. `dumb-init`
(Entrypoint des Images, PID 1) leitet das Signal an `forgejo-runner` weiter. Der Runner
nimmt dann keine neuen Jobs mehr an, wartet bis zu `shutdown_timeout` (10m) auf laufende
Jobs und bricht danach die restlichen ab. Erst nach `stop_grace_period` (11m) sendet
Compose SIGKILL. Läuft ein Job, kann der Befehl also bis zu etwa 10 Minuten dauern.

`shutdown_timeout` muss kleiner als `stop_grace_period` bleiben, sonst wird der Runner
mitten im Job hart beendet und Forgejo erfährt das Ergebnis nicht.

**Bestehende Installation:** Die `config.yml` auf dem Host wird nicht automatisch
aktualisiert. Dort von Hand setzen:

```yaml
runner:
  shutdown_timeout: 10m
```

Danach, während kein Job läuft, `docker compose up -d --force-recreate runner` ausführen.
`docker compose restart` allein übernimmt Änderungen an `docker-compose.yml` nicht.

Beim Neustart des Hosts oder des Docker-Daemons wird die Reihenfolge aus `depends_on`
nicht beachtet: dind kann gleichzeitig mit dem Runner enden, laufende Jobs brechen dann ab.
Vor geplanten Neustarts deshalb zuerst `docker compose stop runner` ausführen.

## Absicherung des Daemons

- Der dockerd lauscht nur per TLS auf Port 2376 (`DOCKER_TLS_CERTDIR=/certs`);
  Port 2375 (unverschlüsselt) ist abgeschaltet.
- Der Runner bekommt die Client-Zertifikate read-only über das Volume
  `dind-certs-client` und nutzt `DOCKER_HOST=tcp://docker-in-docker:2376`,
  `DOCKER_TLS_VERIFY=1`, `DOCKER_CERT_PATH=/certs/client`.
- Beide Dienste hängen in einem eigenen Netzwerk `runner-net`; es gibt kein `ports:`-Mapping.
- Beim ersten Start erzeugt dind die Zertifikate. Der Runner startet erst, wenn der
  Healthcheck von dind (`docker info` per TLS) erfolgreich ist.

## Warum `privileged` nötig bleibt

dind startet einen vollständigen dockerd im Container. Dieser braucht Zugriff auf
cgroups, Mounts (overlayfs), Netzwerk-Namespaces und iptables des Kernels; das ist
ohne `privileged: true` nicht möglich. Das Risiko wird durch TLS und das isolierte
Netzwerk begrenzt, nicht beseitigt: Wer den Daemon kontrolliert, hat Root im dind-Container.
Rootless-Docker oder Sysbox wären Alternativen.
