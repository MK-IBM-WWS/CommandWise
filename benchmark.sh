#!/usr/bin/env bash
# Benchmark an installed CommandWise without modifying its production RAG volume.
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
cd "$root"
mode="${1:-full}"
usage() {
    cat <<'HELP'
Использование — ./benchmark.sh [unit|cpu|retrieval|full]
                ./benchmark.sh score <каталог-прогона>
  unit       тесты поиска (pytest)
  cpu        unit + три лексических бенчмарка BM25
  retrieval  cpu + BM25/E5 на контрольном наборе
  full       retrieval + генерация на работающем llama.cpp (два параллельных запроса)
  score      метрики по вручную заполненному review.jsonl
Параметры full: CW_BENCH_JOBS=2, CW_BENCH_MAX_TOKENS=128.
Нужен установленный CommandWise. Python на хосте не требуется.
HELP
}
case "$mode" in
    -h|--help) usage; exit 0 ;;
    unit|cpu|retrieval|full) [[ $# -le 1 ]] || { usage >&2; exit 2; } ;;
    score) [[ $# == 2 && -d "$2" ]] || { usage >&2; exit 2; } ;;
    *) usage >&2; exit 2 ;;
esac
if [[ "$mode" == score ]]; then
    run="$(cd -- "$2" && pwd)"
    [[ -s "$run/checkpoint-answers.json" && -s "$run/review.jsonl" ]] || {
        echo "Не найдены checkpoint-answers.json и review.jsonl." >&2; exit 1;
    }
else
    umask 077
    mkdir -p "$root/benchmark/results/runs"
    run="$(mktemp -d "$root/benchmark/results/runs/$(date -u +%Y%m%dT%H%M%SZ)-XXXXXX")"
fi
printf 'Результаты: %s\n' "$run"
exec > >(tee -a "$run/run.log") 2>&1

# Separate one-off container, same dependency lock and E5 model as production.
# The result directory belongs to the invoking user. Only source inputs are
# mounted read-only and the index goes to /bench-out, outside the RAG volume.
cw_bench() {
    ./commandwise.sh run --rm --no-deps -T \
        --user "$(id -u):$(id -g)" \
        --env RUNTIME_DIR= --env INDEX_DIR=/bench-out/index \
        --env EMBEDDING_DIR=/models --env SEED_CORPUS=/bench-src/corpus \
        --env HOME=/tmp --env NO_PROXY=llm,localhost,127.0.0.1 --env no_proxy=llm,localhost,127.0.0.1 \
        --volume "$root/search:/bench-src/search:ro" \
        --volume "$root/corpus:/bench-src/corpus:ro" \
        --volume "$root/benchmark:/bench-src/benchmark:ro" \
        --volume "$root/backend/rag_system.txt:/bench-src/backend/rag_system.txt:ro" \
        --volume "$run:/bench-out" --workdir /bench-src/search \
        search python -B "$@"
}
if [[ "$mode" == score ]]; then
    cw_bench -m app.benchmark_checkpoint score --answers /bench-out/checkpoint-answers.json \
        --review /bench-out/review.jsonl --output /bench-out/checkpoint-reviewed.json
    exit 0
fi
jobs="${CW_BENCH_JOBS:-2}"
max_tokens="${CW_BENCH_MAX_TOKENS:-128}"
if [[ "$mode" == full ]]; then
    [[ "$jobs" =~ ^[12]$ && "$max_tokens" =~ ^[1-9][0-9]{0,3}$ ]] && (( max_tokens <= 1024 )) || {
        echo "CW_BENCH_JOBS: 1 или 2. CW_BENCH_MAX_TOKENS: от 1 до 1024." >&2; exit 2;
    }
    cw_bench -c 'from urllib.request import urlopen; from json import load; assert load(urlopen("http://llm:8080/health", timeout=10))["status"] == "ok"'
fi
cw_bench -m pytest -q -p no:cacheprovider --junitxml=/bench-out/pytest.xml
if [[ "$mode" == unit ]]; then
    exit 0
fi
cw_bench -c 'import shutil; shutil.copytree("/bench-src/corpus", "/bench-out/corpus")'
cw_bench -m app.indexer --corpus /bench-out/corpus --output /bench-out/index
cw_bench -m app.benchmark_retrieval --output /bench-out/retrieval-dev.json
cw_bench -m app.benchmark_retrieval --questions /bench-src/benchmark/questions_new_dev.jsonl --output /bench-out/retrieval-new-dev.json
cw_bench -m app.benchmark_sections --output /bench-out/sections-dev.json
if [[ "$mode" == cpu ]]; then
    exit 0
fi
cw_bench -m app.benchmark_checkpoint prepare --embedding-dir /models --k 5 \
    --output /bench-out/checkpoint-retrieval.json
if [[ "$mode" == retrieval ]]; then
    exit 0
fi
cw_bench -m app.benchmark_checkpoint generate --retrieval /bench-out/checkpoint-retrieval.json \
    --llm-url http://llm:8080 --model qwen3-14b --method hybrid \
    --max-tokens "$max_tokens" --jobs "$jobs" --output /bench-out/checkpoint-answers.json
cw_bench -m app.benchmark_checkpoint review-template --answers /bench-out/checkpoint-answers.json \
    --output /bench-out/review.jsonl
printf 'Готово: %s\nЗаполните review.jsonl и выполните ./benchmark.sh score "%s".\n' "$run" "$run"
