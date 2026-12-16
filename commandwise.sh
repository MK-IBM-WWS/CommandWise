#!/usr/bin/env bash
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# The installer protects compose.env and the model directory with mode 0700.
# Check the configuration only after acquiring the Docker host's privileges.
if (( EUID != 0 )); then
    exec sudo -- bash "$root/commandwise.sh" "$@"
fi
config="$root/.commandwise/compose.env"
unset POSTGRES_PASSWORD JWT_SECRET CW_GPU_MODE CW_GPU_DEVICE CW_GPU_LAYERS CW_HTTP_PORT CW_DOMAIN LLAMA_IMAGE CW_LAB_GID
if [[ ! -s "$config" ]]; then
    if [[ ${1:-} != down ]]; then
        echo "Не найден $config. Выполните ./install-astra.sh или ./install-debian.sh из каталога установленного проекта." >&2
        exit 1
    fi
    # Compose still interpolates the definitions when removing the project.
    config="$(mktemp)"
    trap 'rm -f -- "$config"' EXIT
    printf 'POSTGRES_PASSWORD=unused-for-down\nJWT_SECRET=unused-for-down\n' > "$config"
fi
mode="$(sed -n 's/^CW_GPU_MODE=//p' "$config" | tail -n 1)"
case "${mode:-runtime}" in
    cdi|runtime) mode="${mode:-runtime}" ;;
    *) echo "Неверный CW_GPU_MODE в $config." >&2; exit 1 ;;
esac
docker --host unix:///var/run/docker.sock compose --project-name commandwise \
    --project-directory "$root" -f "$root/infra/compose.yaml" -f "$root/infra/gpu-$mode.yaml" \
    --env-file "$config" "$@"
