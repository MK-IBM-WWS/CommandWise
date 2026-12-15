#!/usr/bin/env bash
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$root"
if [[ $# != 0 ]]; then
    echo "Использование — ./install-debian.sh" >&2
    exit 2
fi

source /etc/os-release
if [[ "$ID" != debian || "${VERSION_ID:-}" != 13 || "$(dpkg --print-architecture)" != amd64 ]]; then
    echo "Установщик рассчитан на Debian 13 (Trixie), amd64." >&2
    exit 1
fi

if (( EUID != 0 )); then
    exec sudo -- bash "$root/install-debian.sh"
fi
bash "$root/infra/install-dependencies.sh" debian
exec bash "$root/infra/install-common.sh"
