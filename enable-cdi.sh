#!/usr/bin/env bash
# Probe CommandWise's own LLM container with CDI, then persist the working mode.
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$root"
if (( $# > 1 )); then
    echo "Использование — ./enable-cdi.sh [индекс GPU]" >&2
    exit 2
fi
if (( EUID != 0 )); then
    exec sudo -- bash "$root/enable-cdi.sh" "$@"
fi
config="$root/.commandwise/compose.env"
[[ -s "$config" ]] || { echo "Сначала выполните установщик CommandWise." >&2; exit 1; }
command -v nvidia-ctk >/dev/null || { echo "Не установлен NVIDIA Container Toolkit." >&2; exit 1; }
docker_local() { docker --host unix:///var/run/docker.sock "$@"; }

gpu="${1:-0}"
previous="$(sed -n 's/^CW_GPU_UUID=//p' "$config" | tail -n 1)"
if [[ $# == 0 && "$previous" == GPU-* ]] && nvidia-smi -i "$previous" --query-gpu=uuid --format=csv,noheader >/dev/null 2>&1; then
    gpu="$previous"
fi
uuid="$(nvidia-smi -i "$gpu" --query-gpu=uuid --format=csv,noheader | tr -d '[:space:]')"
index="$(nvidia-smi -i "$gpu" --query-gpu=index --format=csv,noheader | tr -d '[:space:]')"
[[ "$uuid" =~ ^GPU-[a-fA-F0-9-]+$ && "$index" =~ ^[0-9]+$ ]] || {
    echo "Не удалось однозначно определить GPU $gpu." >&2; exit 1;
}
nvidia-smi -i "$gpu" --query-gpu=name,driver_version,memory.total,memory.free --format=csv

# Regenerate after driver/GPU replacement. Modern Toolkit maintains the dynamic
# file via systemd; older versions use a persistent specification in /etc/cdi.
if ! systemctl cat nvidia-cdi-refresh.service >/dev/null 2>&1 ||
   ! systemctl restart nvidia-cdi-refresh.service; then
    install -d -m 0755 /etc/cdi
    spec=/etc/cdi/nvidia.yaml
    if [[ -f /var/run/cdi/nvidia.yaml ]]; then
        spec=/var/run/cdi/nvidia.yaml
    fi
    stage="$(mktemp -d "$(dirname "$spec")/.commandwise-XXXXXX")"
    trap 'rm -rf -- "$stage"' EXIT
    nvidia-ctk cdi generate --output="$stage/nvidia.yaml"
    chmod 0644 "$stage/nvidia.yaml"
    mv -f -- "$stage/nvidia.yaml" "$spec"
    rm -rf -- "$stage"
    trap - EXIT
fi
devices="$(nvidia-ctk cdi list)"
# Older Toolkit releases expose index-based names. Verify the actual UUID
# inside the container regardless of the naming scheme.
if grep -Fxq "nvidia.com/gpu=$uuid" <<< "$devices"; then
    device="$uuid"
elif grep -Fxq "nvidia.com/gpu=$index" <<< "$devices"; then
    device="$index"
else
    printf '%s\n' "$devices" >&2
    echo "В CDI отсутствует выбранная видеокарта $uuid." >&2
    exit 1
fi

unset POSTGRES_PASSWORD JWT_SECRET CW_GPU_MODE CW_GPU_DEVICE CW_GPU_LAYERS CW_HTTP_PORT LLAMA_IMAGE
probe() {
    local mode="$1" output
    if output="$(CW_GPU_DEVICE="$device" docker_local compose --project-name commandwise \
        --project-directory "$root" -f "$root/infra/compose.yaml" -f "$root/infra/gpu-$mode.yaml" \
        --env-file "$config" run --rm --no-deps -T --entrypoint nvidia-smi llm \
        --query-gpu=uuid --format=csv,noheader 2>&1)"; then
        printf '%s\n' "$output"
        # Require exactly the selected GPU, even if a runtime exposes more devices.
        local found
        found="$(grep -E '^GPU-[a-fA-F0-9-]+[[:space:]]*$' <<< "$output" | tr -d '[:blank:]\r' || true)"
        [[ "$found" == "$uuid" ]]
    else
        printf '%s\n' "$output" >&2
        return 1
    fi
}

mode=cdi
echo "Проверяем прямой доступ через CDI."
if ! probe "$mode"; then
    mode=runtime
    echo "Проверяем CDI через NVIDIA Runtime."
    if ! docker_local info --format '{{json .Runtimes}}' | grep -q '"nvidia"'; then
        nvidia-ctk runtime configure --runtime=docker
        systemctl restart docker
    fi
    if ! probe "$mode"; then
        echo "Не удалось запустить контейнер с GPU через CDI. Проверьте драйвер, Toolkit и journalctl -u docker." >&2
        exit 1
    fi
fi
umask 077
temporary="$(mktemp "$root/.commandwise/.env-XXXXXX")"
trap 'rm -f -- "$temporary"' EXIT
sed -E '/^(CW_GPU_MODE|CW_GPU_DEVICE|CW_GPU_UUID)=/d' "$config" > "$temporary"
printf '\nCW_GPU_MODE=%s\nCW_GPU_DEVICE=%s\nCW_GPU_UUID=%s\n' "$mode" "$device" "$uuid" >> "$temporary"
mv -f -- "$temporary" "$config"
printf 'GPU проверен: %s (%s). Режим: %s.\n' "$uuid" "$device" "$mode"
