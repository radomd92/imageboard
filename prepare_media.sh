#!/usr/bin/env bash
# Make the media containers run as the UID/GID that owns the mounted media.
#
# Veracrypt and many removable filesystems mount with owner-only permissions
# (for example 0700). The containers must use that same UID/GID to read the
# files; otherwise nginx returns 404 and the index worker cannot scan.
set -euo pipefail

project_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
env_file="$project_dir/.env"

usage() {
    cat <<'EOF'
Usage: ./prepare_media.sh [--check] [--no-restart]

Reads IMAGEBOARD_MEDIA_ROOT from .env, verifies that the configured container
UID/GID can read the mount, updates MEDIA_UID/MEDIA_GID in .env when needed,
and rebuilds/recreates the nginx, app, index-worker, and tor services.

  --check       Validate only; do not modify .env or restart containers.
  --no-restart  Update .env but do not rebuild or restart containers.
  -h, --help    Show this help.

Run with access to the Docker daemon (for example, as a user in the docker
group or with sudo). The script never reads image contents.
EOF
}

die() {
    printf 'error: %s\n' "$*" >&2
    exit 1
}

check_only=0
restart=1
for argument in "$@"; do
    case "$argument" in
        --check|-n) check_only=1; restart=0 ;;
        --no-restart) restart=0 ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; die "unknown argument: $argument" ;;
    esac
done

[[ -f "$env_file" ]] || die "missing $env_file; copy .env.example and configure it first"

# Read a single .env assignment without sourcing the file (it contains secrets).
read_env() {
    local key="$1" value
    value=$(grep -E "^[[:space:]]*${key}[[:space:]]*=" "$env_file" | tail -n 1 | cut -d= -f2- || true)
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    if [[ ${#value} -ge 2 && ( "$value" == \"*\" || "$value" == \'*\' ) ]]; then
        value=${value:1:${#value}-2}
    fi
    printf '%s' "$value"
}

set_env() {
    local key="$1" value="$2" tmp
    if [[ $(read_env "$key") == "$value" ]]; then
        return 1
    fi
    tmp=$(mktemp "$project_dir/.env.tmp.XXXXXX")
    chmod --reference="$env_file" "$tmp" 2>/dev/null || chmod 600 "$tmp"
    KEY="$key" VALUE="$value" awk '
        BEGIN { found = 0 }
        $0 ~ "^[[:space:]]*" ENVIRON["KEY"] "[[:space:]]*=" {
            print ENVIRON["KEY"] "=" ENVIRON["VALUE"]
            found = 1
            next
        }
        { print }
        END {
            if (!found) {
                print ENVIRON["KEY"] "=" ENVIRON["VALUE"]
            }
        }
    ' "$env_file" > "$tmp"
    chown --reference="$env_file" "$tmp" 2>/dev/null || true
    mv -f -- "$tmp" "$env_file"
    return 0
}

media_root=$(read_env IMAGEBOARD_MEDIA_ROOT)
[[ -n "$media_root" ]] || die "IMAGEBOARD_MEDIA_ROOT is not set in .env"
[[ "$media_root" == /* ]] || die "IMAGEBOARD_MEDIA_ROOT must be an absolute path"
[[ -d "$media_root" ]] || die "media root does not exist or is not a directory: $media_root"
media_root=$(realpath -e -- "$media_root") || die "cannot resolve media root"

media_uid=$(read_env MEDIA_UID)
media_gid=$(read_env MEDIA_GID)
media_uid=${media_uid:-1000}
media_gid=${media_gid:-1000}
[[ "$media_uid" =~ ^[0-9]+$ ]] || die "MEDIA_UID must be numeric"
[[ "$media_gid" =~ ^[0-9]+$ ]] || die "MEDIA_GID must be numeric"
(( media_uid != 0 )) || die "MEDIA_UID must not be 0; containers must not run as root"

env_mode=$((8#$(stat -c '%a' -- "$env_file")))
if (( (env_mode & 077) != 0 )); then
    printf 'warning: %s is readable by group/other; consider chmod 600 %s\n' "$env_file" "$env_file" >&2
fi

owner_uid=$(stat -c '%u' -- "$media_root")
owner_gid=$(stat -c '%g' -- "$media_root")
root_mode=$((8#$(stat -c '%a' -- "$media_root")))

# Permission bits the media user receives for a file or directory.
effective_bits() {
    local mode="$1" file_uid="$2" file_gid="$3" uid="$4" gid="$5"
    if (( uid == file_uid )); then
        printf '%s' "$(( (mode >> 6) & 7 ))"
    elif (( gid == file_gid )); then
        printf '%s' "$(( (mode >> 3) & 7 ))"
    else
        printf '%s' "$(( mode & 7 ))"
    fi
}

can_use() {
    local uid="$1" gid="$2" root_bits sample mode sample_uid sample_gid sample_bits
    root_bits=$(effective_bits "$root_mode" "$owner_uid" "$owner_gid" "$uid" "$gid")
    # Directories need read and execute; 5 is r-x.
    (( (root_bits & 5) == 5 )) || return 1

    sample=$(find "$media_root" -xdev -maxdepth 2 -type f -print -quit 2>/dev/null || true)
    if [[ -n "$sample" ]]; then
        mode=$((8#$(stat -c '%a' -- "$sample")))
        sample_uid=$(stat -c '%u' -- "$sample")
        sample_gid=$(stat -c '%g' -- "$sample")
        sample_bits=$(effective_bits "$mode" "$sample_uid" "$sample_gid" "$uid" "$gid")
        (( (sample_bits & 4) == 4 )) || return 1
    fi
    return 0
}

original_uid=$media_uid
original_gid=$media_gid

if ! can_use "$media_uid" "$media_gid"; then
    if (( owner_uid > 0 )) && can_use "$owner_uid" "$owner_gid"; then
        media_uid=$owner_uid
        media_gid=$owner_gid
    else
        die "media at $media_root is not readable by UID:GID $media_uid:$media_gid and cannot be read as its owner ($owner_uid:$owner_gid); remount it with readable permissions or choose a different MEDIA_UID/MEDIA_GID"
    fi
fi

mount_target=$(findmnt -n -o TARGET -T "$media_root" 2>/dev/null | tail -n 1 || true)
mount_fstype=$(findmnt -n -o FSTYPE -T "$media_root" 2>/dev/null | tail -n 1 || true)

printf 'media root:          %s\n' "$media_root"
printf 'filesystem:          %s (mounted at %s)\n' "${mount_fstype:-unknown}" "${mount_target:-unknown}"
printf 'mount owner:         %s:%s mode %s\n' "$owner_uid" "$owner_gid" "$(stat -c '%a' -- "$media_root")"
printf 'container media uid: %s:%s\n' "$media_uid" "$media_gid"

if [[ -z $(find "$media_root" -xdev -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null || true) ]]; then
    printf 'warning: media root is empty (is the encrypted volume mounted?)\n' >&2
fi

if (( media_uid != owner_uid || media_gid != owner_gid )); then
    printf 'note: mount is readable via group/other permissions, so the owner UID is not required\n'
fi

if (( media_uid != original_uid || media_gid != original_gid )); then
    if (( check_only )); then
        printf 'would update .env: MEDIA_UID=%s MEDIA_GID=%s\n' "$media_uid" "$media_gid"
    else
        set_env MEDIA_UID "$media_uid" || true
        set_env MEDIA_GID "$media_gid" || true
        printf 'updated .env: MEDIA_UID=%s MEDIA_GID=%s\n' "$media_uid" "$media_gid"
    fi
elif [[ $(read_env MEDIA_UID) != "$media_uid" || $(read_env MEDIA_GID) != "$media_gid" ]]; then
    if (( check_only )); then
        printf 'would add to .env: MEDIA_UID=%s MEDIA_GID=%s\n' "$media_uid" "$media_gid"
    else
        set_env MEDIA_UID "$media_uid" || true
        set_env MEDIA_GID "$media_gid" || true
        printf 'updated .env: MEDIA_UID=%s MEDIA_GID=%s\n' "$media_uid" "$media_gid"
    fi
fi

if (( ! restart )); then
    if (( check_only )); then
        printf 'check complete; no changes made\n'
    else
        printf 'done; rebuild/recreate nginx, app, index-worker, and tor to apply\n'
    fi
    exit 0
fi

if docker compose version >/dev/null 2>&1; then
    compose=(docker compose)
elif command -v docker-compose >/dev/null 2>&1 && docker-compose version >/dev/null 2>&1; then
    compose=(docker-compose)
else
    die "Docker Compose is not available; update .env did not complete the deployment, rerun with access to Docker"
fi

printf 'rebuilding nginx and recreating media services...\n'
# Recreate tor too: it shares nginx's network namespace and must follow a
# recreated nginx container.
"${compose[@]}" up -d --build --force-recreate --no-deps nginx app index-worker tor
printf 'done\n'
