# magira-infra

Forgejo self-hosted instance with a Docker-in-Docker (dind) runner, managed via Docker Compose.

## Host Directories

| Path | Purpose |
|------|---------|
| `/srv/forgejo/data` | Forgejo application data (SQLite database, uploads, LFS, SSH keys, logs) |
| `/srv/forgejo-runner/data` | Runner configuration and cache |

Both directories must exist and be readable/writable by their respective UIDs before first start.

### User IDs

| UID | Role |
|-----|------|
| `1000` | Forgejo container (USER_UID / USER_GID) |
| `1001` | Runner container (explicit user:group in docker-compose.yml) |

Ensure the host directories and any bind-mounted files have permissions matching these IDs, e.g.:

```bash
sudo mkdir -p /srv/forgejo/data /srv/forgejo-runner/data
sudo chown -R 1000:1000 /srv/forgejo/data
sudo chown -R 1001:1001 /srv/forgejo-runner/data
```

## Setup

### 1. Prepare the host

```bash
sudo mkdir -p /srv/forgejo/data /srv/forgejo-runner/data
sudo chown -R 1000:1000 /srv/forgejo/data
sudo chown -R 1001:1001 /srv/forgejo-runner/data
```

### 2. Start Forgejo

```bash
cd forgejo
docker compose up -d
```

Forgejo will initialise the SQLite database under `/srv/forgejo/data`.

### 3. Start the Runner (see registration below)

```bash
cd runner
docker compose up -d
```

## Runner Registration

The runner must be registered against the Forgejo instance before it can pick up jobs.
The registration token is **never** stored in `config.yml` — the real flow uses a two-step process that creates a `.runner` file.

### Step 1 — Get a runner registration token in Forgejo

1. Log in to your Forgejo web UI as an admin.
2. Go to **Administration → Runners** (or **Administration → Organization → Settings → Runners** for organisation-level runners).
3. Click **Add runner** and copy the registration token.
4. Keep the token handy; you will pass it to the registration command below and then discard it.

### Step 2 — Register the runner inside the container

Run the registration command **as the runner user (UID 1001)** inside the runner container, with `/data` as the working directory so that the resulting `.runner` file lands in the mounted volume:

```bash
docker exec -u 1001 -w /data -it forgejo-runner \
  bash -c 'forgejo-runner register --no-interactive \
    --instance https://git.zipf.net/ \
    --token <REGISTRATION_TOKEN> \
    --name forgejo-runner \
    --labels docker:dind'
```

This command creates `/srv/forgejo-runner/data/.runner` containing the instance URL and a hashed token.

### Step 3 — Generate the daemon config

After registration, generate a `config.yml` from the `.runner` file:

```bash
docker exec -u 1001 -w /data forgejo-runner \
  forgejo-runner generate-config > /srv/forgejo-runner/data/config.yml
```

The generated file contains `log`, `runner`, `cache`, and optionally `container` sections derived from the `.runner` credentials. No plaintext token is written to `config.yml`.

### Step 4 — Restart the runner

```bash
cd runner
docker compose down
docker compose up -d
```

The runner should now appear as **online** in the Forgejo admin panel.

## Backup & Restore

### Backup

#### Application dump (online, consistent)

`forgejo dump` refuses to run as root. Use the `git` user inside the container and write the output outside the data directory:

```bash
docker exec -u git forgejo forgejo dump \
  -c /data/forgejo.ini \
  --full \
  -t "$(date +%Y%m%d)" \
  -f /tmp/forgejo-backup-$(date +%Y%m%d).zip
```

Then copy the dump out of the container before it is overwritten:

```bash
docker cp forgejo:/tmp/forgejo-backup-$(date +%Y%m%d).zip /srv/forgejo-backup-$(date +%Y%m%d).zip
docker exec -u git forgejo rm /tmp/forgejo-backup-$(date +%Y%m%d).zip
```

The dump is a **zip archive** (`.zip`), not a `.dump` file.

#### File-level backup (requires stop)

When Forgejo is stopped, the SQLite file is consistent and can be backed up with `tar`:

```bash
tar czf /srv/forgejo-data-backup-$(date +%Y%m%d).tar.gz -C /srv forgejo/data
tar czf /srv/forgejo-runner-backup-$(date +%Y%m%d).tar.gz -C /srv forgejo-runner/data
```

### Restore

There is no `forgejo restore` command. Restore manually:

1. Stop the affected service:

   ```bash
   docker compose -f forgejo/docker-compose.yml down
   ```

2. **From a dump (zip):** extract it and place the contents back into the data directory:

   ```bash
   mkdir /tmp/restore
   unzip -o /srv/forgejo-backup-YYYYMMDD.zip -d /tmp/restore
   cp -a /tmp/restore/data/* /srv/forgejo/data/
   rm -rf /tmp/restore
   ```

3. **From a tar archive:**

   ```bash
   tar xzf /srv/forgejo-data-backup-YYYYMMDD.tar.gz -C /
   ```

4. Fix ownership:

   ```bash
   sudo chown -R 1000:1000 /srv/forgejo/data
   sudo chown -R 1001:1001 /srv/forgejo-runner/data
   ```

5. Start services:

   ```bash
   docker compose -f forgejo/docker-compose.yml up -d
   docker compose -f runner/docker-compose.yml up -d
   ```

## Update

### 1. Backup first

Always back up before updating:

```bash
docker exec -u git forgejo forgejo dump -c /data/forgejo.ini --full \
  -t "$(date +%Y%m%d)" -f /tmp/forgejo-backup-update-$(date +%Y%m%d).zip
docker cp forgejo:/tmp/forgejo-backup-update-$(date +%Y%m%d).zip \
  /srv/forgejo-backup-before-update-$(date +%Y%m%d).zip
```

### 2. Stop services

```bash
cd runner && docker compose down
cd ../forgejo && docker compose down
```

### 3. Pull new images

```bash
cd forgejo && docker compose pull
cd ../runner && docker compose pull
```

### 4. Start services

```bash
cd forgejo && docker compose up -d
cd ../runner && docker compose up -d
```

### 5. Verify

Check that both containers are running and the runner appears online in the Forgejo admin panel.

## Network & Ports

| Host Port | Container Port | Service | Protocol |
|-----------|---------------|---------|----------|
| 3300 | 3000 | Forgejo web UI | HTTP |
| 2222 | 22 | SSH (Git operations) | TCP |

- **Port 3300** — Web interface and REST API. Access via `http://<host>:3300/`.
- **Port 2222** — SSH for Git push/pull. Configure Git clients with `ssh -p 2222 user@git.zipf.net`.
- **SSH_DOMAIN** — The `FORGEJO__server__SSH_DOMAIN` environment variable (set to the internal host IP in `docker-compose.yml`) is the hostname Git SSH clients use. It is not a published port; it is resolved by clients to reach the host on port 2222.

### Docker-in-Docker (internal)

Port **2375** is only accessible between the `runner` and `docker-in-docker` containers on the Docker internal network. It is **not** exposed to the host.

## Environment Variables

Both `docker-compose.yml` files hold all configuration inline in the `environment:` sections — no `.env` files are referenced. The variables are:

**Forgejo** (`forgejo/docker-compose.yml`):

| Variable | Purpose |
|----------|---------|
| `USER_UID` / `USER_GID` | Must match host directory ownership (`1000:1000`) |
| `FORGEJO__server__DOMAIN` | Public domain name (e.g. `git.zipf.net`) |
| `FORGEJO__server__ROOT_URL` | Full HTTPS root URL |
| `FORGEJO__server__SSH_DOMAIN` | Hostname/IP used for SSH Git operations |
| `FORGEJO__server__SSH_PORT` | SSH port inside the container (`22`); the host port is `2222` |
| `FORGEJO__server__LFS_START_SERVER` | Enable LFS support |
| `FORGEJO__database__DB_TYPE` | Database type (`sqlite3`) |
| `FORGEJO__service__DISABLE_REGISTRATION` | Disable open sign-up |
| `FORGEJO__actions__ENABLED` | Enable GitHub Actions–compatible workflows |

**Runner** (`runner/docker-compose.yml`):

| Variable | Purpose |
|----------|---------|
| `DOCKER_HOST` | Points to the dind container: `tcp://docker-in-docker:2375` |

### .gitignore

The `.gitignore` file contains `config.yml` (and `.env` / `*.env`) to prevent accidentally committing the runner's configuration file or any future environment files. These files live under `/srv/`, outside the repository.

## Project Structure

```
.
├── .gitignore          # Ignores config.yml and .env files under /srv
├── README.md           # This file
├── forgejo/
│   └── docker-compose.yml   # Forgejo instance (port 3300, 2222)
└── runner/
    └── docker-compose.yml   # Docker-in-Docker + Forgejo Runner
```
