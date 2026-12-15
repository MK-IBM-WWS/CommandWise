#!/usr/bin/env bash
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$root"
if (( $# != 0 )); then
    echo "Использование — ./install-astra.sh" >&2
    exit 2
fi
source /etc/os-release
version="${VERSION_ID:-}"
if [[ -r /etc/astra_version ]]; then
    read -r astra_version < /etc/astra_version || true
    version="${astra_version:-$version}"
fi
if [[ ( "${ID:-}" != astra && ! -f /etc/astra_version ) || ! "$version" =~ ^1\.8([._[:space:]]|$) || "$(dpkg --print-architecture)" != amd64 ]]; then
    echo "Установщик рассчитан на Astra Linux SE 1.8.x (в том числе 1.8.6), amd64." >&2
    exit 1
fi
if (( EUID != 0 )); then
    exec sudo -- bash "$root/install-astra.sh"
fi
bash "$root/infra/install-dependencies.sh" astra
exec bash "$root/infra/install-common.sh"
