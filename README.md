# RomM configuration

Self-host [RomM](https://github.com/rommapp/romm) on Linux with Docker Compose, `systemd`, automated MariaDB backups, controlled pinned updates, and a Traefik reverse proxy over Tailscale. No host ports are published directly; all traffic enters through Traefik.

## Architecture

- **Application (`romm`):** Explicitly pinned `rommapp/romm` release attached to the internal `backend` network and the shared external `proxy` network. Declares `homelab.ingress=private`, `traefik.docker.network=proxy`, and `entrypoints=websecure` so it binds exclusively to the private Tailscale Traefik plane and never joins `proxy-public` or `publicsecure`.
- **Database (`romm-db`):** Explicitly pinned `mariadb:12.3` minor series attached **only** to the `internal: true` `backend` network (no access to Traefik and no outbound internet access).
- **Permissions helper (`romm-permissions`):** Lightweight `alpine:3.21` container running `inotifywait` to normalize `gamelist.xml` and exported platform `assets/` ownership to `ROMM_LIBRARY_UID:ROMM_LIBRARY_GID`. Isolated on Compose's `default` network (cannot reach `romm-db` or `proxy`).
- **Optional Emulator Streaming (`romm-webstation`, `streaming` profile):** Disabled by default. When enabled (`COMPOSE_PROFILES=streaming`), runs `lscr.io/linuxserver/webstation:romm` (Selkies WebRTC desktop + native emulators + `romm-broker`) with NVIDIA GPU acceleration, reverse-proxied onto RomM's own private Tailscale origin at `/streaming` via Traefik (`homelab.ingress=private`, `traefik.docker.network=proxy`, `entrypoints=websecure`, zero host ports published, isolated from `romm-db`).
- **Storage separation (public repo, private data):**
  - Git tracks only deployment templates (`compose.yaml`, `setup.sh`, `update.sh`, `systemd/*`, `.env.example`, `config.yml.example`).
  - Secrets, hostnames, and host paths live strictly in `/opt/romm/.env` (`0600`, root-owned, never committed).
  - ROMs, BIOS, user saves/assets, and live `config.yml` stay on local host storage outside this repository.
  - Database, resources, and Redis data live in `external: true` Docker volumes so `docker compose down -v` can never destroy them.
- **Lifecycle & resilience (`systemd`):**
  - `romm.service` verifies all configured host directories exist before starting Docker (preventing empty bind-mount directories if an external/secondary drive is unmounted), supervises foreground Compose (`restart: "no"`), and waits up to 30 minutes for `/api/heartbeat` so long RomM database migrations are never interrupted.
  - `romm-backup.timer` takes a weekly consistent compressed `mariadb-dump` + `config.yml` snapshot into `/opt/romm/backups`.
  - `romm-update-check.timer` checks GitHub Releases monthly and logs available updates without performing blind unattended upgrades.

## Prerequisites

- A systemd-based Linux host (including Linux Mint / Ubuntu / Debian)
- Git, Docker Engine + Compose v2 plugin, `openssl`, `flock`, `python3`, `curl`, `gzip`
- A Traefik reverse proxy attached to the shared external `proxy` Docker network (for example, `traefik-config`)

## Fresh install

```bash
git clone https://github.com/JustAnotherSoftwareDeveloper/romm-config.git
cd romm-config
cp .env.example .env
chmod 600 .env
# Edit .env: set ROMM_HOST, host paths (ROMM_LIBRARY_PATH, ROMM_ASSETS_PATH, ROMM_CONFIG_PATH),
# optional metadata provider keys, and secrets (or leave secrets blank and let setup.sh scaffold /opt/romm/.env)
sudo bash setup.sh
```

Copy `config.yml.example` into `${ROMM_CONFIG_PATH}/config.yml` and tailor it to your library structure before your first scan.

## Migrating an existing RomM Compose stack (zero data loss)

If you already run RomM from another directory (for example, a folder whose volumes are named `games_romm_mysql_data`, `games_romm_resources`, `games_romm_redis_data`):

1. Copy your existing `.env` secrets to `/opt/romm/.env` (`0600`, owned by `root:root`) and add:
   - `ROMM_HOST=romm.<your-domain>`
   - `ROMM_LIBRARY_PATH`, `ROMM_ASSETS_PATH`, `ROMM_CONFIG_PATH`
   - `ROMM_DB_VOLUME`, `ROMM_RESOURCES_VOLUME`, `ROMM_REDIS_VOLUME` pointing at your existing Docker volume names
2. Stop the old stack **without** `-v`:
   ```bash
   docker compose -f /path/to/old/docker-compose.yml down
   ```
3. Stage and start the systemd-managed deployment:
   ```bash
   cd romm-config
   sudo bash setup.sh
   ```
4. Verify RomM is healthy and your library is intact, then remove the old `docker-compose.yml` and `.env` so `/opt/romm` is the single source of truth.

## How RomM updates work (and why updates are pinned)

RomM runs automatic MariaDB schema migrations on startup. Upstream releases regularly include:
- Required `config.yml` or `.env` changes (for example, RomM `5.3.0+` refuses to start unless `filesystem.structure` is declared in `config.yml`, and `5.5.0+` rejects unquoted empty `.env` values).
- Multi-minute database backfill migrations on startup (`5.4.0` and `5.5.0` warn of up to 15–20 minutes on large libraries) that **must not** be killed mid-run.
- Occasional `.0` regressions fixed quickly in `.1`/`.2` patch releases.

Because of this, `romm-config` intentionally **does not** auto-pull `rommapp/romm:latest` or `mariadb:latest` unattended:

1. **Monthly check (`romm-update-check.timer`):** Runs `update.sh --check` on the 1st of each month at `04:30` and logs available updates (flagging major vs. minor/patch jumps with a link to release notes).
2. **Review release notes:** Check [RomM Releases](https://github.com/rommapp/romm/releases) for any required `config.yml` or `.env` updates before bumping versions.
3. **Apply safely:**
   - Update the pinned `rommapp/romm:<version>` tag in `compose.yaml` (and update your local `config.yml` if required by the release).
   - Run:
     ```bash
     sudo bash update.sh --apply
     ```
   - `update.sh --apply` automatically:
     1. Takes a verified compressed `mariadb-dump` + `config.yml` snapshot into `/opt/romm/backups/` (aborting if the backup fails).
     2. Pulls the newly pinned images from `compose.yaml`.
     3. Reapplies `/opt/romm` via `setup.sh` and restarts `romm.service`.
     4. Waits up to 30 minutes for migrations and `/api/heartbeat` HTTP 200 without interrupting startup.

### Upgrading from RomM 4.x to 5.x

Before bumping `rommapp/romm` from `4.9.2` to `5.5.2+`:
1. Add the required `filesystem.structure` block (see `config.yml.example`) to your local `${ROMM_CONFIG_PATH}/config.yml`.
2. Ensure `/opt/romm/.env` has no unquoted empty values (`KEY=""` if intentionally blank).
3. Update `image: rommapp/romm:5.5.2` in `compose.yaml` and run `sudo bash update.sh --apply`.
4. Do not interrupt `systemctl restart romm.service` while database migrations run (`sudo journalctl -u romm.service -f` to watch progress).

## Optional: Server-side Emulator Streaming (NVIDIA GPU)

RomM 5.1+ supports streaming native emulators (Flycast, Azahar, DuckStation, PPSSPP, PCSX2, Dolphin, RPCS3, RetroArch, etc.) from the host using `lscr.io/linuxserver/webstation:romm`. It is opt-in via the Compose `streaming` profile so hosts without a GPU are unaffected.

1. Install the [NVIDIA Container Toolkit](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/latest/install-guide.html) and configure Docker (including `no-cgroups=true` so `systemd` cgroup v2 reloads do not break NVML inside long-running containers):
   ```bash
   sudo nvidia-ctk runtime configure --runtime=docker
   sudo nvidia-ctk config --in-place --set nvidia-container-cli.no-cgroups=true
   sudo systemctl restart docker
   ```
2. Add the streaming settings to `/opt/romm/.env`:
   ```bash
   COMPOSE_PROFILES=streaming
   STREAMING_BROKER_SECRET=<output of: openssl rand -hex 32>
   ROMM_WEBSTATION_CONFIG_VOLUME=romm-webstation-config
   ```
3. Add the `streaming:` block (see `config.yml.example`) to your local `${ROMM_CONFIG_PATH}/config.yml`, pointing `host: /streaming`, `subfolder: /streaming`, and `broker_host: http://romm-webstation:3000`.
4. Reapply the deployment:
   ```bash
   cd romm-config
   sudo bash setup.sh
   ```
5. Verify GPU acceleration inside the container (should name your GPU, not `llvmpipe`):
   ```bash
   docker exec romm-webstation vkcube --c 1
   ```

Notes:
- Streaming runs on the **same origin** as RomM (`https://${ROMM_HOST}/streaming`), so pointer events, fullscreen, and gamepads work without cross-origin iframe restrictions.
- Native emulators launch extracted ROM files (`.zip` archives must be extracted to stream; zipped retro ROMs still play in-browser via EmulatorJS).

## Operations

| Task | Command |
| --- | --- |
| Status | `systemctl status romm.service` |
| Live logs | `sudo journalctl -u romm.service -f` |
| Restart | `sudo systemctl restart romm.service` |
| Stop | `sudo systemctl stop romm.service` |
| Check for updates | `bash /opt/romm/update.sh --check` |
| Update logs | `sudo journalctl -u romm-update-check.service` |
| Manual DB + config backup | `sudo bash /opt/romm/update.sh --backup` |
| Backup logs | `sudo journalctl -u romm-backup.service` |
| Timer schedule | `systemctl list-timers romm-backup.timer romm-update-check.timer` |
| Health check (via Traefik) | `curl -fsS https://romm.<your-domain>/api/heartbeat` |

## Backups and rollback

Weekly backups (Sunday `03:00`) and pre-update backups are written with `0600` permissions to `/opt/romm/backups/`:
- `romm-db-<UTCSTAMP>.sql.gz` — consistent logical MariaDB dump (`--single-transaction --routines --triggers`) verified with `gzip -t`.
- `config-<UTCSTAMP>.yml` — matching snapshot of your local `config.yml`.

Retention defaults to the 8 most recent backups (`ROMM_BACKUP_KEEP` in `/opt/romm/.env`). Copy `/opt/romm/backups`, `${ROMM_ASSETS_PATH}`, and `${ROMM_CONFIG_PATH}` to off-disk storage for hardware failure protection.

To roll back a failed upgrade:

```bash
sudo bash /opt/romm/update.sh --restore /opt/romm/backups/romm-db-<TIMESTAMP>.sql.gz
# Revert compose.yaml to the previous rommapp/romm tag (and restore config-<TIMESTAMP>.yml if needed)
sudo bash setup.sh
```

## File layout

```text
compose.yaml                     # Pinned RomM + isolated MariaDB + permissions helper (Traefik-only)
.env.example                     # Public environment template (placeholders only)
config.yml.example               # Reference RomM config template
.gitignore                       # Excludes .env, live config.yml, and SQL backups
setup.sh                         # Idempotent root installer staging to /opt/romm
update.sh                        # --check, --backup, --apply, --restore, --check-paths
LICENSE                          # Personal Use Only License
systemd/
  romm.service                   # Foreground Compose lifecycle with mount & migration-safe startup checks
  romm-backup.service            # Logical MariaDB dump + config.yml snapshot
  romm-backup.timer              # Weekly backup schedule
  romm-update-check.service      # Read-only GitHub release check
  romm-update-check.timer        # Monthly release check schedule
```

References: [RomM Documentation](https://docs.romm.app/), [RomM Releases](https://github.com/rommapp/romm/releases), [Traefik Docker Provider](https://doc.traefik.io/traefik/providers/docker/).
