#!/usr/bin/env bash
# Check for RomM updates, back up MariaDB + config.yml, apply pinned updates, or restore a backup.
# Usage:
#   bash update.sh --check                        # Compare pinned version vs latest GitHub release
#   sudo bash update.sh --backup                  # Dump MariaDB + snapshot config.yml to /opt/romm/backups
#   sudo bash update.sh --apply                   # Backup first, pull pinned images, reinstall, verify heartbeat
#   sudo bash update.sh --restore <file.sql.gz>   # Restore a compressed MariaDB backup safely
#   bash update.sh --check-paths                  # Verify configured host directories exist (used by systemd)
set -Eeuo pipefail
set +x

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }

src=$(cd -- "$(dirname -- "$0")" && pwd -P)
dest=/opt/romm
compose_file="$src/compose.yaml"
[[ -f "$compose_file" ]] || compose_file="$dest/compose.yaml"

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

extract_tag() {
    local image_prefix="$1"
    awk -v p="$image_prefix" '$1 == "image:" && index($2, p) == 1 {sub(p, "", $2); print $2; exit}' "$compose_file"
}

check_paths() {
    local env_file="$dest/.env"
    [[ -f "$env_file" ]] || die "Missing $env_file"
    local key dir
    for key in ROMM_LIBRARY_PATH ROMM_ASSETS_PATH ROMM_CONFIG_PATH; do
        dir=$(env_get "$key" "$env_file")
        [[ -n "$dir" ]] || die "$key is empty in $env_file"
        [[ -d "$dir" ]] || die "Required directory for $key does not exist (check drive mount): $dir"
    done
}

check_updates() {
    local cur_romm cur_db latest_json latest_romm release_url
    cur_romm=$(extract_tag "rommapp/romm:")
    cur_db=$(extract_tag "mariadb:")

    latest_json=$(curl -fsSL --max-time 15 https://api.github.com/repos/rommapp/romm/releases/latest)
    latest_romm=$(printf '%s' "$latest_json" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("tag_name","unknown"))')
    release_url=$(printf '%s' "$latest_json" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("html_url","https://github.com/rommapp/romm/releases"))')

    printf 'RomM:    pinned=%-14s latest=%s\n' "$cur_romm" "$latest_romm"
    printf 'MariaDB: pinned=%s (minor series)\n' "$cur_db"
    if [[ -f "$dest/.env" ]]; then
        local profiles
        profiles=$(env_get COMPOSE_PROFILES "$dest/.env")
        if [[ ",${profiles}," == *",streaming,"* ]]; then
            printf 'Streaming: enabled (lscr.io/linuxserver/webstation:romm, refreshed on --apply)\n'
        fi
    fi

    python3 - "$cur_romm" "$latest_romm" "$release_url" <<'PY'
import re, sys
cur, lat, url = sys.argv[1:4]
def parse(v):
    m = re.match(r"^v?(\d+)\.(\d+)\.(\d+)", v)
    return tuple(int(x) for x in m.groups()) if m else None

c, l = parse(cur), parse(lat)
if cur == lat:
    print("RomM is up to date with the latest stable release.")
elif c and l and l[0] > c[0]:
    print(f"NOTICE (MAJOR): RomM {cur} -> {lat} is a MAJOR upgrade.")
    print("Review ALL intermediate release notes for breaking config.yml/.env changes and long DB migrations:")
    print(f"  {url}")
    print("When ready, update compose.yaml (and config.yml if required) and run: sudo bash update.sh --apply")
elif c and l and l[1] > c[1]:
    print(f"NOTICE (MINOR): RomM {cur} -> {lat} available.")
    print(f"Review release notes ({url}) for config.yml/.env or migration notes, then pin in compose.yaml and run: sudo bash update.sh --apply")
else:
    print(f"NOTICE: RomM update available ({cur} -> {lat}).")
    print(f"Release notes: {url}")
    print("Pin the new tag in compose.yaml and run: sudo bash update.sh --apply")
PY
}

backup_db() {
    [[ $EUID -eq 0 ]] || die "Run: sudo bash update.sh --backup"
    [[ -f "$dest/.env" ]] || die "Missing $dest/.env"
    docker container inspect -f '{{.State.Running}}' romm-db 2>/dev/null | grep -qx true ||
        die "romm-db container is not running; cannot create logical MariaDB dump"

    local backup_dir="$dest/backups"
    install -d -m 0700 -o root -g root "$backup_dir"

    local stamp tmp_dump final_dump config_path keep
    stamp=$(date -u +%Y%m%dT%H%M%SZ)
    tmp_dump="$backup_dir/.romm-db-${stamp}.sql.gz.tmp"
    final_dump="$backup_dir/romm-db-${stamp}.sql.gz"
    trap 'rm -f "$tmp_dump"' RETURN

    printf 'Dumping MariaDB database from romm-db...\n'
    docker exec romm-db sh -c \
        'MYSQL_PWD="$MARIADB_ROOT_PASSWORD" mariadb-dump -u root --single-transaction --routines --triggers --databases "$MARIADB_DATABASE"' \
        | gzip -c > "$tmp_dump"

    gzip -t "$tmp_dump" || die "Backup gzip integrity check failed"
    [[ -s "$tmp_dump" ]] || die "Backup archive is empty"
    chmod 0600 "$tmp_dump"
    chown root:root "$tmp_dump"
    mv "$tmp_dump" "$final_dump"
    trap - RETURN

    printf 'Database backup saved: %s (%s)\n' "$final_dump" "$(du -h "$final_dump" | awk '{print $1}')"

    config_path=$(env_get ROMM_CONFIG_PATH "$dest/.env")
    if [[ -n "$config_path" && -f "$config_path/config.yml" ]]; then
        cp -p "$config_path/config.yml" "$backup_dir/config-${stamp}.yml"
        chmod 0600 "$backup_dir/config-${stamp}.yml"
        chown root:root "$backup_dir/config-${stamp}.yml"
        printf 'Config snapshot saved: %s/config-%s.yml\n' "$backup_dir" "$stamp"
    fi

    keep=$(env_get ROMM_BACKUP_KEEP "$dest/.env")
    keep=${keep:-8}
    [[ "$keep" =~ ^[0-9]+$ && "$keep" -ge 1 ]] || keep=8

    # Retain the newest $keep database dumps and config snapshots.
    mapfile -t old_dumps < <(ls -1t "$backup_dir"/romm-db-*.sql.gz 2>/dev/null | tail -n +"$((keep + 1))")
    if (( ${#old_dumps[@]} > 0 )); then
        rm -f "${old_dumps[@]}"
    fi
    mapfile -t old_cfgs < <(ls -1t "$backup_dir"/config-*.yml 2>/dev/null | tail -n +"$((keep + 1))")
    if (( ${#old_cfgs[@]} > 0 )); then
        rm -f "${old_cfgs[@]}"
    fi
}

apply_update() {
    [[ $EUID -eq 0 ]] || die "Run: sudo bash update.sh --apply"
    [[ -f "$src/setup.sh" ]] || die "Run --apply from the romm-config checkout directory"

    # Always back up MariaDB before pulling or running migrations.
    if docker container inspect -f '{{.State.Running}}' romm-db 2>/dev/null | grep -qx true; then
        backup_db
    else
        printf 'Warning: romm-db is not currently running; skipping pre-update dump.\n' >&2
    fi

    # Pre-pull images for active Compose profiles (respects COMPOSE_PROFILES in /opt/romm/.env).
    local img
    for img in $(docker compose --project-directory "$dest" -f "$src/compose.yaml" config --images); do
        docker pull "$img"
    done

    # Reapply deployment and restart cleanly. systemd waits up to 30 minutes for
    # first-start database migrations and /api/heartbeat HTTP 200.
    bash "$src/setup.sh"
}

restore_db() {
    [[ $EUID -eq 0 ]] || die "Run: sudo bash update.sh --restore <backup.sql.gz>"
    local archive="${1:-}"
    [[ -n "$archive" && -f "$archive" ]] || die "Backup file not found: ${archive:-<missing>}"
    gzip -t "$archive" || die "Backup file failed gzip integrity check: $archive"

    printf 'Stopping romm.service before restoring MariaDB...\n'
    systemctl stop romm.service || true

    cd "$dest"
    printf 'Starting romm-db alone for restore...\n'
    docker compose up -d --pull never romm-db

    # Wait for MariaDB healthcheck to report healthy.
    local tries=0
    until [[ "$(docker inspect -f '{{.State.Health.Status}}' romm-db 2>/dev/null || echo starting)" == "healthy" ]]; do
        tries=$((tries + 1))
        (( tries <= 40 )) || die "romm-db did not become healthy within 120s"
        sleep 3
    done

    printf 'Restoring %s into romm-db...\n' "$archive"
    gzip -dc "$archive" | docker exec -i romm-db sh -c 'MYSQL_PWD="$MARIADB_ROOT_PASSWORD" mariadb -u root'

    printf 'Stopping standalone romm-db...\n'
    docker compose stop --timeout 60 romm-db

    printf '\nRestore complete.\n'
    printf 'Next steps:\n'
    printf '  1. Ensure compose.yaml pins the RomM version matching this backup.\n'
    printf '  2. Restore matching config.yml if schema changed.\n'
    printf '  3. Start RomM: sudo systemctl start romm.service\n'
}

case "${1:-}" in
    --check) check_updates ;;
    --check-paths) check_paths ;;
    --backup) backup_db ;;
    --apply) apply_update ;;
    --restore) restore_db "${2:-}" ;;
    *)
        echo "Usage: $0 {--check | --backup | --apply | --restore <backup.sql.gz> | --check-paths}" >&2
        exit 1
        ;;
esac
