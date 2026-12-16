#!/usr/bin/env bash
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
if (( EUID != 0 )); then
    exec sudo -- bash "$root/infra/start.sh" "$@"
fi
if [[ ! -s .commandwise/compose.env || ! -s .commandwise/models/llm/qwen3-14b.gguf ||
      ! -s .commandwise/models/embedding/model.onnx || ! -s .commandwise/models/embedding/tokenizer.json ]]; then
    echo "Выполните ./install-astra.sh или ./install-debian.sh." >&2
    exit 1
fi
# If a persistent driver specification is missing after reboot, re-run the GPU probe.
gpu="$(sed -n 's/^CW_GPU_DEVICE=//p' .commandwise/compose.env | tail -n 1)"
uuid="$(sed -n 's/^CW_GPU_UUID=//p' .commandwise/compose.env | tail -n 1)"
if [[ -z "$gpu" || -z "$uuid" ]] ||
   [[ "$(nvidia-smi -i "$gpu" --query-gpu=uuid --format=csv,noheader 2>/dev/null | tr -d '[:space:]' || true)" != "$uuid" ]] ||
   ! nvidia-ctk cdi list 2>/dev/null | grep -Fxq "nvidia.com/gpu=$gpu"; then
    ./enable-cdi.sh
fi

chmod 0755 .commandwise/models/embedding .commandwise/models/llm
chmod 0644 .commandwise/models/embedding/{model.onnx,tokenizer.json}
chmod 0644 .commandwise/models/llm/qwen3-14b.gguf
if [[ ${1:-} != --postgres-ready ]]; then
    ./repair-db-auth.sh
fi
if systemctl cat commandwise-lab.service >/dev/null 2>&1; then
    systemctl enable --now commandwise-lab-firewall.service
    /usr/local/lib/commandwise-lab/firewall
    loginctl enable-linger commandwise-lab
    systemctl enable --now commandwise-lab.service
fi
if ! ./commandwise.sh up -d --no-build; then
    ./commandwise.sh ps -a >&2 || true
    ./commandwise.sh logs --tail=100 frontend backend search llm >&2 || true
    exit 1
fi
port="$(sed -n 's/^CW_HTTP_PORT=//p' .commandwise/compose.env | tail -n 1)"
url="http://127.0.0.1:${port:-80}"
printf 'Ожидаем готовности модели и поискового индекса.\n'
for ((attempt=1; attempt<=180; attempt++)); do
    if curl --noproxy '*' --fail --silent --max-time 5 "$url/api/v1/ready" >/dev/null; then
        printf 'CommandWise — %s\nПанель администратора — %s/admin\n' "$url" "$url"
        echo "Для доступа из сети используйте IP или DNS-имя сервера и HTTP-порт ${port:-80}."
        exit 0
    fi
    sleep 2
done
./commandwise.sh ps -a >&2 || true
./commandwise.sh logs --tail=80 frontend backend search llm >&2 || true
echo "Сервисы не успели перейти в состояние готовности." >&2
exit 1
