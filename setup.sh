#!/usr/bin/env bash
# Install or reapply the tracked RomM configuration. Run from a trusted checkout.
set -Eeuo pipefail
umask 077

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || die "Run: sudo bash setup.sh"
[[ $# -eq 0 ]] || die "No arguments expected"

src=$(cd -- "$(dirname -- "$0")" && pwd -P)
dest=/opt/romm
units=/etc/systemd/system
unit_names=(
    romm.service
    romm-backup.service
    romm-backup.timer
    romm-update-check.service
    romm-update-check.timer
)

for cmd in docker systemctl timedatectl openssl flock python3 curl gzip; do
    command -v "$cmd" >/dev/null || die "Missing prerequisite: $cmd (see README)"
done
[[ -x /usr/bin/docker ]] || die "Docker must be at /usr/bin/docker"
docker compose version >/dev/null || die "Docker Compose v2 is required"

# Prevent overlapping installer runs. The lock is held until this process exits.
exec 9>/run/lock/romm-config.lock
flock -n 9 || die "Another setup process is running"
systemctl enable --now docker.service

env_get() {
    local key="$1" file="$2"
    awk -F= -v k="$key" '
        $1 == k {
            sub(/^[^=]*=/, "")
            sub(/^[[:space:]]+/, "")
            sub(/[[:space:]]+$/, "")
            if ((substr($0, 1, 1) == "\"" && substr($0, length($0), 1) == "\"") ||
                (substr($0, 1, 1) == "\047" && substr($0, length($0), 1) == "\047")) {
                $0 = substr($0, 2, length($0) - 2)
            }
            print
            exit
        }
    ' "$file"
}

is_first_install=0
if [[ ! -f $dest/.managed-by-romm-config ]]; then
    is_first_install=1
    for path in "$dest"/compose.yaml "$dest"/docker-compose.yml; do
        [[ ! -e $path ]] || die "Existing unmanaged installation: $path"
    done
    for unit in "${unit_names[@]}"; do
        [[ ! -e $units/$unit ]] || die "Existing unmanaged unit: $unit"
    done
    for cname in romm romm-db romm-permissions romm-webstation; do
        if docker container inspect "$cname" >/dev/null 2>&1; then
            die "Existing unmanaged container '$cname' found. Stop and remove the old stack (docker compose down, WITHOUT -v) before running setup.sh"
        fi
    done
    install -d -m 0750 -o root -g root "$dest"
fi

# Never replace an existing deployed .env.
if [[ ! -e $dest/.env ]]; then
    if [[ -f $src/.env ]]; then
        install -m 0600 -o root -g root "$src/.env" "$dest/.env"
    else
        auth_secret=$(openssl rand -hex 32)
        db_root_pw=$(openssl rand -base64 32 | tr -d '=+/\n' | cut -c1-32)
        db_pw=$(openssl rand -base64 32 | tr -d '=+/\n' | cut -c1-32)
        timezone=$(timedatectl show -p Timezone --value 2>/dev/null || echo "Etc/UTC")
        sed -e "s|^ROMM_AUTH_SECRET_KEY=.*|ROMM_AUTH_SECRET_KEY=$auth_secret|" \
            -e "s|^MARIADB_ROOT_PASSWORD=.*|MARIADB_ROOT_PASSWORD=$db_root_pw|" \
            -e "s|^MARIADB_PASSWORD=.*|MARIADB_PASSWORD=$db_pw|" \
            -e "s|^TZ=.*|TZ=$timezone|" \
            "$src/.env.example" > "$dest/.env"
        chmod 0600 "$dest/.env"
        chown root:root "$dest/.env"
        die "Created $dest/.env — set ROMM_HOST and host library/assets/config paths, then rerun: sudo bash setup.sh"
    fi
fi
chmod 0600 "$dest/.env"
chown root:root "$dest/.env"

# Validate required settings without printing secrets.
host=$(env_get ROMM_HOST "$dest/.env")
[[ $host =~ ^[a-zA-Z0-9]([a-zA-Z0-9.-]*[a-zA-Z0-9])?$ ]] ||
    die "Set ROMM_HOST (e.g. romm.<subdomain>.duckdns.org) in $dest/.env and rerun"
[[ "$host" != "romm.your-subdomain.duckdns.org" && "$host" != "romm.your-private-subdomain.duckdns.org" ]] ||
    die "Replace placeholder ROMM_HOST in $dest/.env and rerun"

for secret_key in ROMM_AUTH_SECRET_KEY MARIADB_ROOT_PASSWORD MARIADB_PASSWORD; do
    val=$(env_get "$secret_key" "$dest/.env")
    [[ -n "$val" ]] || die "Set $secret_key in $dest/.env and rerun"
done

for path_key in ROMM_LIBRARY_PATH ROMM_ASSETS_PATH ROMM_CONFIG_PATH; do
    dir=$(env_get "$path_key" "$dest/.env")
    [[ -n "$dir" && "$dir" != /path/to/* ]] ||
        die "Set $path_key to an existing host directory in $dest/.env and rerun"
    [[ -d "$dir" ]] ||
        die "$path_key directory does not exist (is the drive mounted?): $dir"
done

db_vol=$(env_get ROMM_DB_VOLUME "$dest/.env")
res_vol=$(env_get ROMM_RESOURCES_VOLUME "$dest/.env")
redis_vol=$(env_get ROMM_REDIS_VOLUME "$dest/.env")
ws_vol=$(env_get ROMM_WEBSTATION_CONFIG_VOLUME "$dest/.env")
db_vol=${db_vol:-romm-mysql-data}
res_vol=${res_vol:-romm-resources}
redis_vol=${redis_vol:-romm-redis-data}
ws_vol=${ws_vol:-romm-webstation-config}

profiles=$(env_get COMPOSE_PROFILES "$dest/.env")
streaming_enabled=0
if [[ ",${profiles}," == *",streaming,"* ]]; then
    streaming_enabled=1
    broker_secret=$(env_get STREAMING_BROKER_SECRET "$dest/.env")
    [[ -n "$broker_secret" ]] ||
        die "COMPOSE_PROFILES includes 'streaming' — set STREAMING_BROKER_SECRET in $dest/.env and rerun"
    [[ -e /dev/nvidia-modeset ]] ||
        die "Emulator streaming requires /dev/nvidia-modeset on the host"
    if ! docker info --format '{{.Runtimes}}' 2>/dev/null | grep -qi nvidia; then
        die "NVIDIA Container Toolkit is not configured in Docker. Install nvidia-container-toolkit and run: sudo nvidia-ctk runtime configure --runtime=docker && sudo systemctl restart docker"
    fi
fi

if (( is_first_install )); then
    for vol in "$db_vol" "$res_vol" "$redis_vol"; do
        if docker volume inspect "$vol" >/dev/null 2>&1; then
            printf 'Adopting existing Docker volume: %s\n' "$vol"
        else
            printf 'Creating Docker volume: %s\n' "$vol"
            docker volume create "$vol" >/dev/null
        fi
    done
    touch "$dest/.managed-by-romm-config"
else
    for vol in "$db_vol" "$res_vol" "$redis_vol"; do
        docker volume inspect "$vol" >/dev/null 2>&1 ||
            die "Required Docker volume '$vol' is missing; recover it from backup before proceeding"
    done
fi

if (( streaming_enabled )); then
    if ! docker volume inspect "$ws_vol" >/dev/null 2>&1; then
        printf 'Creating Docker volume for webstation streaming: %s\n' "$ws_vol"
        docker volume create "$ws_vol" >/dev/null
    fi
fi

# Ensure the shared external Traefik proxy network exists.
if ! docker network inspect proxy >/dev/null 2>&1; then
    docker network create proxy >/dev/null
fi

install -d -m 0700 -o root -g root "$dest/backups"
install -m 0644 -o root -g root "$src/compose.yaml" "$dest/compose.yaml"
install -m 0755 -o root -g root "$src/update.sh" "$dest/update.sh"
for unit in "${unit_names[@]}"; do
    install -m 0644 -o root -g root "$src/systemd/$unit" "$units/$unit"
done

cd "$dest"
docker compose config --quiet

# Pull any pinned image for active profiles not yet available locally.
for img in $(docker compose config --images); do
    if ! docker image inspect "$img" >/dev/null 2>&1; then
        docker pull "$img"
    fi
done

systemctl daemon-reload
systemctl enable romm.service
systemctl restart romm.service
systemctl enable --now romm-backup.timer romm-update-check.timer

live_ver=$(docker exec romm curl -fsS http://127.0.0.1:8080/api/heartbeat \
    | python3 -c 'import json,sys; print(json.load(sys.stdin).get("SYSTEM",{}).get("VERSION","unknown"))' 2>/dev/null || echo "unknown")

printf '\nRomM (%s): https://%s/\n' "$live_ver" "$host"
printf 'Service status:  systemctl status romm.service\n'
printf 'Timers:          systemctl list-timers romm-backup.timer romm-update-check.timer\n'
printf 'Manual backup:   sudo bash %s/update.sh --backup\n' "$dest"
printf 'Check updates:   bash %s/update.sh --check\n' "$dest"
