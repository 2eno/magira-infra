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

## Speicherplatz des dind-Daemons

Images, Layer und Build-Cache des inneren Daemons liegen im benannten Volume
`dind-data` (auf dem Host `runner_dind-data`). Es bleibt bei `docker compose down`
erhalten. `docker compose down -v` löscht es samt den Zertifikaten.

Automatisch wird nichts aufgeräumt. Die folgenden Befehle laufen im dind-Container
gegen den inneren Daemon. Sie nutzen dort dessen lokalen Unix-Socket, TLS-Optionen
sind deshalb nicht nötig.

Belegung prüfen (innerer Daemon und Dateisystem, auf dem das Volume liegt):

```sh
docker exec forgejo-dind docker system df
docker exec forgejo-dind df -h /var/lib/docker
```

Aufräumen, am besten während kein Job läuft:

```sh
docker exec forgejo-dind docker image prune -a -f --filter until=168h
docker exec forgejo-dind docker builder prune -f --filter until=168h
```

`image prune -a` löscht alle Images, die kein Container verwendet und die älter als
168 Stunden (7 Tage) sind; `-f` unterdrückt die Rückfrage. Beim hier genutzten
containerd-Image-Store zählt das Alter ab dem Laden in den dind-Daemon, nicht ab der
letzten Verwendung. Auch häufig genutzte Images können also gelöscht werden; sie werden
beim nächsten Job neu geladen.

### Einmalige Umstellung einer bestehenden Installation

Bisher lag `/var/lib/docker` in einem anonymen Volume. Dessen Inhalt wird nicht
übernommen: Der Image-Cache wird beim nächsten Job neu aufgebaut.

1. Warten, bis kein Job läuft, dann den Runner stoppen:

   ```sh
   docker compose stop runner
   ```

2. **Vor** dem Neuaufbau den Namen des alten Volumes notieren:

   ```sh
   docker inspect forgejo-dind --format '{{range .Mounts}}{{if eq .Destination "/var/lib/docker"}}{{.Name}}{{end}}{{end}}'
   ```

3. Stack neu erzeugen:

   ```sh
   docker compose down
   docker compose up -d
   ```

4. Prüfen, dass der Befehl aus Schritt 2 jetzt `runner_dind-data` ausgibt. Dann das
   alte Volume mit dem notierten Namen löschen:

   ```sh
   docker volume rm <alter-name>
   ```

Frühere `down`/`up`-Zyklen können weitere verwaiste Volumes hinterlassen haben.
Kandidaten auflisten und jeden einzeln prüfen:

```sh
docker volume ls --filter dangling=true --filter label=com.docker.volume.anonymous
docker volume inspect <name> --format '{{.CreatedAt}}'
docker run --rm -v <name>:/v:ro --entrypoint ls docker:29.10.2-dind /v
```

Ein Datenverzeichnis eines Docker-Daemons enthält unter anderem `containers`, `image`
und `engine-id`. Das gilt auch für Volumes anderer dind-Instanzen auf demselben Host.
Nur Volumes, die sicher von diesem Runner stammen, einzeln mit `docker volume rm`
löschen. Kein pauschales `docker volume prune` auf dem Host ausführen: Es kann auch
Volumes anderer Anwendungen löschen.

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
