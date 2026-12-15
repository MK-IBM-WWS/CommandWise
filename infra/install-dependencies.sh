#!/usr/bin/env bash
set -euo pipefail

platform="${1:?expected debian or astra}"
if ! command -v nvidia-smi >/dev/null || ! nvidia-smi -L; then
    echo "Установите совместимый драйвер NVIDIA и убедитесь, что nvidia-smi -L видит GPU." >&2
    exit 1
fi

docker_local() { docker --host unix:///var/run/docker.sock "$@"; }

work="$(mktemp -d)"
trap 'rm -rf -- "$work"' EXIT

if [[ ! -s /etc/ssl/certs/ca-certificates.crt ]] || ! command -v curl >/dev/null ||
   ! command -v gpg >/dev/null || ! command -v openssl >/dev/null; then
    apt-get update
    apt-get install -y ca-certificates curl gnupg openssl
fi

if ! docker_local compose version >/dev/null 2>&1 || ! docker_local buildx version >/dev/null 2>&1; then
    if dpkg-query -W -f='${db:Status-Status}\n' podman-docker 2>/dev/null | grep -qx installed; then
        echo "Команду docker предоставляет пакет podman-docker. Для этого установщика нужен Docker Engine." >&2
        exit 1
    fi

    if [[ "$platform" == astra ]]; then
        # Astra provides its own patched Engine and Compose v2 packages.
        apt-get update
        apt-get install -y --no-remove docker.io docker-compose-v2 docker-buildx
    elif dpkg-query -W -f='${db:Status-Status}\n' docker.io 2>/dev/null | grep -qx installed; then
        apt-get update
        apt-get install -y --no-remove docker-compose docker-buildx
    else
        if ! grep -qsR 'https://download.docker.com/linux/debian' /etc/apt/sources.list /etc/apt/sources.list.d; then
            install -d -m 0755 /etc/apt/keyrings
            curl --fail --silent --show-error --location --retry 3 \
                https://download.docker.com/linux/debian/gpg -o "$work/docker.asc"
            install -m 0644 "$work/docker.asc" /etc/apt/keyrings/docker.asc
            cat > "$work/docker.sources" <<'APT'
Types: deb
URIs: https://download.docker.com/linux/debian
Suites: trixie
Components: stable
Architectures: amd64
Signed-By: /etc/apt/keyrings/docker.asc
APT
            install -m 0644 "$work/docker.sources" /etc/apt/sources.list.d/docker.sources
        fi
        apt-get update
        apt-get install -y --no-remove docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    fi
fi
systemctl enable --now docker

if ! command -v nvidia-ctk >/dev/null || ! nvidia-ctk cdi list --help >/dev/null 2>&1; then
    if ! grep -qsR 'nvidia.github.io/libnvidia-container/stable/deb' /etc/apt/sources.list /etc/apt/sources.list.d; then
        curl --fail --silent --show-error --location --retry 3 \
            https://nvidia.github.io/libnvidia-container/gpgkey -o "$work/nvidia.asc"
        gpg --batch --dearmor --output "$work/nvidia.gpg" "$work/nvidia.asc"
        install -m 0644 "$work/nvidia.gpg" /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
        curl --fail --silent --show-error --location --retry 3 \
            https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list -o "$work/nvidia.list"
        sed 's#^deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' \
            "$work/nvidia.list" > "$work/nvidia-signed.list"
        install -m 0644 "$work/nvidia-signed.list" /etc/apt/sources.list.d/nvidia-container-toolkit.list
    fi
    apt-get update
    apt-get install -y --no-remove nvidia-container-toolkit
fi

docker_local compose version
docker_local buildx version
