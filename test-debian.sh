#!/usr/bin/env bash
# Independent test run: never starts/stops the production Compose project.
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
mode="${1:-cpu}"
usage() {
    cat <<'HELP'
Usage: bash test-debian.sh [unit|cpu|retrieval|full]
  unit       Python regression tests only, no models or Docker
  cpu        unit + build a temporary index + three lexical benchmarks (default)
  retrieval  cpu + fixed checkpoint BM25/E5 on CPU
  full       retrieval + Qwen3-14B Q4_K_M via isolated NVIDIA llama.cpp container
Environment: CW_TEST_PYTHON (existing Python 3.13 env), CW_MODELS_DIR,
  CW_GPU_ID=0, CW_GPU_LAYERS=all, CW_CTX_SIZE=4096, CW_MAX_TOKENS=256,
  CW_LLM_READY_TIMEOUT=300, LLAMA_IMAGE (same pinned image as Compose by default).
See benchmark/TESTING-DEBIAN.md for setup and manual review.
HELP
}
case "$mode" in
    -h|--help) usage; exit 0 ;;
    unit|cpu|retrieval|full) ;;
    *) usage >&2; exit 2 ;;
esac
[[ $# -le 1 ]] || { usage >&2; exit 2; }
fail() { printf 'Ошибка: %s\n' "$*" >&2; exit 1; }
cd "$root"

# Use a private, ignored output folder. Do not change the checked-in manifest.
umask 077
mkdir -p .commandwise/test-runs
run="$(mktemp -d "$root/.commandwise/test-runs/$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")"
printf 'Результаты: %s\n' "$run"
exec > >(tee -a "$run/run.log") 2>&1

# Run tests in a dedicated environment, or use an explicitly supplied one.
if [[ -n ${CW_TEST_PYTHON:-} ]]; then
    python="$(command -v "$CW_TEST_PYTHON")" || fail "Python не найден: $CW_TEST_PYTHON"
    # Preserve the venv interpreter path (do not resolve its symlink to system Python).
    [[ "$python" = /* ]] || python="$root/$python"
else
    venv="$root/.commandwise/test-venv"
    if [[ ! -x "$venv/bin/python" ]]; then
        python3 -m venv "$venv"
    fi
    python="$venv/bin/python"
fi
"$python" -c 'import sys; assert sys.version_info[:2] == (3, 13), "Python 3.13 is required"'
if [[ -z ${CW_TEST_PYTHON:-} ]]; then
    lock_hash="$(sha256sum search/requirements.lock.txt | cut -d ' ' -f1)"
    if [[ $(cat "$venv/.requirements-sha256" 2>/dev/null || true) != "$lock_hash" ]]; then
        "$python" -m pip install -r search/requirements.lock.txt
        printf '%s\n' "$lock_hash" > "$venv/.requirements-sha256"
    fi
fi
"$python" --version
"$python" -m pip freeze > "$run/python-packages.txt"
if command -v git >/dev/null && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    git rev-parse HEAD > "$run/git-revision.txt"
    git status --short > "$run/git-status.txt"
fi
unset RUNTIME_DIR EMBEDDING_DIR SEED_CORPUS
export INDEX_DIR="$run/index"
cd "$root/search"
"$python" -m pytest -q --junitxml="$run/pytest.xml"
if [[ "$mode" == unit ]]; then
    printf 'Готово: %s\n' "$run"; exit 0
fi
cp -a "$root/corpus" "$run/corpus"
"$python" -m app.indexer --corpus "$run/corpus" --output "$INDEX_DIR"
"$python" -m app.benchmark_retrieval --output "$run/retrieval-dev.json"
"$python" -m app.benchmark_retrieval --questions "$root/benchmark/questions_new_dev.jsonl" --output "$run/retrieval-new-dev.json"
"$python" -m app.benchmark_sections --output "$run/sections-dev.json"
if [[ "$mode" == cpu ]]; then
    printf 'Готово: %s\n' "$run"; exit 0
fi

# The exact upstream revisions and SHA-256 values match infra/install-common.sh.
command -v curl >/dev/null || fail 'Установите curl.'
models="${CW_MODELS_DIR:-$root/.commandwise/models}"
mkdir -p "$models/embedding" "$models/llm"
models="$(cd "$models" && pwd)"
fetch() {
    local url="$1" dest="$2" hash="$3"
    if [[ -f "$dest" ]]; then
        printf '%s  %s\n' "$hash" "$dest" | sha256sum --check --status || fail "Контрольная сумма $dest не совпала. Не перезаписываем существующую модель."
        return
    fi
    printf 'Загрузка %s\n' "$dest"
    curl --fail --location --retry 3 --connect-timeout 20 --continue-at - --output "$dest.part" "$url"
    printf '%s  %s\n' "$hash" "$dest.part" | sha256sum --check --status || fail "Контрольная сумма $dest.part не совпала; проверьте или удалите повреждённый .part и повторите."
    chmod 0644 "$dest.part"
    mv -- "$dest.part" "$dest"
}
e5='https://huggingface.co/intfloat/multilingual-e5-small/resolve/614241f622f53c4eeff9890bdc4f31cfecc418b3/onnx'
fetch "$e5/model.onnx" "$models/embedding/model.onnx" 'ca456c06b3a9505ddfd9131408916dd79290368331e7d76bb621f1cba6bc8665'
fetch "$e5/tokenizer.json" "$models/embedding/tokenizer.json" '0b44a9d7b51c3c62626640cda0e2c2f70fdacdc25bbbd68038369d14ebdf4c39'
"$python" -m app.benchmark_checkpoint prepare --embedding-dir "$models/embedding" --k 5 --output "$run/checkpoint-retrieval.json"
if [[ "$mode" == retrieval ]]; then
    printf 'Готово: %s\n' "$run"; exit 0
fi

# 12 GiB VRAM profile: one request, one slot, 4096 tokens of total context.
command -v nvidia-smi >/dev/null || fail 'Нужны NVIDIA GPU и рабочий драйвер.'
gpu="${CW_GPU_ID:-0}"
layers="${CW_GPU_LAYERS:-all}"
context="${CW_CTX_SIZE:-4096}"
max_tokens="${CW_MAX_TOKENS:-256}"
ready_timeout="${CW_LLM_READY_TIMEOUT:-300}"
[[ "$gpu" =~ ^[0-9]+$ && ( "$layers" == all || "$layers" =~ ^[0-9]+$ ) ]] || fail 'Неверный CW_GPU_ID или CW_GPU_LAYERS.'
for value in "$context" "$max_tokens" "$ready_timeout"; do
    [[ "$value" =~ ^[1-9][0-9]*$ ]] || fail 'Размер контекста, лимит ответа и таймаут должны быть положительными целыми числами.'
done
(( max_tokens < context )) || fail 'CW_MAX_TOKENS должен быть меньше CW_CTX_SIZE.'
nvidia-smi -i "$gpu" --query-gpu=name,driver_version,memory.total,memory.free --format=csv | tee "$run/gpu-before.csv"
free="$(nvidia-smi -i "$gpu" --query-gpu=memory.free --format=csv,noheader,nounits | tr -d '[:space:]')"
if [[ "$free" =~ ^[0-9]+$ ]] && (( free < 10240 )); then
    printf 'Внимание: свободно %s MiB VRAM. При OOM освободите GPU или уменьшите CW_GPU_LAYERS (например, до 32).\n' "$free"
fi
command -v docker >/dev/null || fail 'Установите Docker Engine и NVIDIA Container Toolkit.'
docker_cmd=(docker --host unix:///var/run/docker.sock)
if (( EUID != 0 )) && ! "${docker_cmd[@]}" info >/dev/null 2>&1; then
    sudo -v
    docker_cmd=(sudo "${docker_cmd[@]}")
fi
"${docker_cmd[@]}" info >/dev/null
qwen='https://huggingface.co/Qwen/Qwen3-14B-GGUF/resolve/530227a7d994db8eca5ab5ced2fb692b614357fd'
fetch "$qwen/Qwen3-14B-Q4_K_M.gguf" "$models/llm/qwen3-14b.gguf" '500a8806e85ee9c83f3ae08420295592451379b4f8cf2d0f41c15dffeb6b81f0'
image="${LLAMA_IMAGE:-ghcr.io/ggml-org/llama.cpp@sha256:6b1c681b535a15d406c7270fd2730f5bd36d3598fbb0ca894bfa47857a700fe3}"
container=''
cleanup() {
    if [[ -n "$container" ]]; then
        "${docker_cmd[@]}" logs "$container" > "$run/llama.log" 2>&1 || true
        "${docker_cmd[@]}" rm -f "$container" >/dev/null 2>&1 || true
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
printf 'image=%s\ngpu=%s\ngpu_layers=%s\ncontext=%s\nparallel=1\nmax_tokens=%s\n' "$image" "$gpu" "$layers" "$context" "$max_tokens" > "$run/llama-config.txt"
container="$("${docker_cmd[@]}" run -d --gpus "device=$gpu" \
    -p 127.0.0.1::8080 \
    --mount "type=bind,source=$models/llm/qwen3-14b.gguf,target=/models/qwen3-14b.gguf,readonly" \
    "$image" --host 0.0.0.0 --port 8080 \
    --model /models/qwen3-14b.gguf --alias qwen3-14b \
    --n-gpu-layers "$layers" --ctx-size "$context" --parallel 1 \
    --flash-attn on --no-context-shift --jinja \
    --chat-template-kwargs '{"enable_thinking":false}')"
port_mapping="$("${docker_cmd[@]}" port "$container" 8080/tcp)"
[[ "$port_mapping" =~ ^127\.0\.0\.1:[0-9]+$ ]] || fail "Неожиданное отображение порта: $port_mapping"
url="http://$port_mapping"
printf 'Тестовый llama.cpp: %s\n' "$url"
deadline=$((SECONDS + ready_timeout))
while ! curl --noproxy '*' --fail --silent --max-time 3 "$url/health" >/dev/null; do
    [[ $("${docker_cmd[@]}" inspect --format '{{.State.Running}}' "$container") == true ]] || fail "llama.cpp завершился; смотрите $run/llama.log"
    (( SECONDS < deadline )) || fail "llama.cpp не готов; смотрите $run/llama.log"
    sleep 2
done
curl --noproxy '*' --fail --silent --show-error --max-time 10 "$url/v1/models" > "$run/llama-models.json"
nvidia-smi -i "$gpu" --query-gpu=name,driver_version,memory.total,memory.free,memory.used --format=csv > "$run/gpu-loaded.csv"
# Avoid routing the loopback benchmark through a configured HTTP proxy.
export NO_PROXY="127.0.0.1,localhost${NO_PROXY:+,$NO_PROXY}"
export no_proxy="$NO_PROXY"
"$python" -m app.benchmark_checkpoint generate --retrieval "$run/checkpoint-retrieval.json" \
    --llm-url "$url" --model qwen3-14b --method hybrid --max-tokens "$max_tokens" \
    --jobs 1 --output "$run/checkpoint-answers.json"
"$python" - "$run/checkpoint-answers.json" "$run/review.jsonl" <<'PY'
import json
from pathlib import Path
import sys
report = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
with Path(sys.argv[2]).open("w", encoding="utf-8") as file:
    for row in report["rows"]:
        item = {"id": row["id"], "answer_sha256": row["answer_sha256"], "correct": None, "note": ""}
        file.write(json.dumps(item, ensure_ascii=False) + "\n")
print("Заполните review.jsonl вручную: correct = true/false, note = обоснование.")
PY
printf 'Готово: %s\n' "$run"
