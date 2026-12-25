# Forgejo Runner

Runner mit Docker-in-Docker (`docker:27.5.1-dind`, auf Patchversion gepinnt).

## Absicherung des Daemons

- Der dockerd lauscht nur per TLS auf Port 2376 (`DOCKER_TLS_CERTDIR=/certs`);
  Port 2375 (unverschlüsselt) ist abgeschaltet.
- Der Runner bekommt die Client-Zertifikate read-only über das Volume
  `dind-certs-client` und nutzt `DOCKER_HOST=tcp://docker-in-docker:2376`,
  `DOCKER_TLS_VERIFY=1`, `DOCKER_CERT_PATH=/certs/client`.
- Beide Dienste hängen in einem eigenen Netzwerk `runner-net`; es gibt kein `ports:`-Mapping.
- Beim ersten Start erzeugt dind die Zertifikate. Der Runner wartet per `sleep 5`; schlägt
  der erste Start fehl, greift `restart: always`.

## Warum `privileged` nötig bleibt

dind startet einen vollständigen dockerd im Container. Dieser braucht Zugriff auf
cgroups, Mounts (overlayfs), Netzwerk-Namespaces und iptables des Kernels; das ist
ohne `privileged: true` nicht möglich. Das Risiko wird durch TLS und das isolierte
Netzwerk begrenzt, nicht beseitigt: Wer den Daemon kontrolliert, hat Root im dind-Container.
Rootless-Docker oder Sysbox wären Alternativen.
