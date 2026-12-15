# Запуск тестов CommandWise на Debian 13 (NVIDIA, 12 ГБ VRAM)

Инструкция для отдельного тестового компьютера. Сервисный профиль приложения (Compose) не меняется. Для проверки поиска и генерации не требуется запускать веб-сайт, Go backend, PostgreSQL, настраивать сеть или создавать администратора. Скрипт использует тот же закреплённый GGUF Qwen3-14B Q4_K_M и тот же multilingual-e5-small ONNX, что и установщик проекта; E5 выполняется на CPU.

Для тестирования уже установленного CommandWise (на Debian или Astra Linux) используйте `./benchmark.sh full` по [общей инструкции](README.md).

## 1. Подготовка компьютера

- Debian 13 (Trixie), amd64, Python 3.13; права sudo для установки пакетов.
- NVIDIA с 12 ГБ VRAM и совместимый с CUDA 12.8 драйвер (ветка зависит от конкретного GPU). Желательно 16 ГБ оперативной памяти или больше, при частичном переносе слоёв на CPU лучше 32 ГБ. Это ориентиры, не гарантированные минимумы.
- Интернет при первой установке, около 9,5 ГБ для моделей и дополнительное место для образа llama.cpp, Python и результатов; рекомендуется минимум 25–30 ГБ свободного пространства.

Проверьте ОС и ресурсы:

```bash
cat /etc/os-release
uname -m
free -h
df -h .
```

Установите инструменты:

```bash
sudo apt update
sudo apt install -y git unzip python3 python3-venv ca-certificates curl gnupg libgomp1
python3 --version
```

Для `unit`, `cpu` и `retrieval` этого достаточно; Docker и NVIDIA нужны только для `full`.

### NVIDIA и Docker для полного теста

Проверьте драйвер:

```bash
nvidia-smi
nvidia-smi --query-gpu=index,name,memory.total,memory.free,driver_version --format=csv
```

Если GPU не виден, установите подходящий драйвер по [инструкции Debian](https://wiki.debian.org/NvidiaGraphicsDrivers) и перезагрузите компьютер. Используйте драйвер, поддерживающий конкретную модель GPU и CUDA 12.8; не заменяйте исправно работающий драйвер вслепую. Дополнительно устанавливать CUDA Toolkit на хост для контейнера не требуется. [Матрица совместимости NVIDIA](https://docs.nvidia.com/datacenter/tesla/drivers/latest/cuda-toolkit-driver-and-architecture-matrix.html).

Если Docker Engine ещё не установлен, можно использовать пакет Debian:

```bash
sudo apt install -y docker.io
sudo systemctl enable --now docker
sudo docker version
```

Если уже установлен Docker CE, не устанавливайте `docker.io` поверх него. Альтернативный вариант: [официальная инструкция Docker для Debian](https://docs.docker.com/engine/install/debian/).

Если NVIDIA Container Toolkit отсутствует (`command -v nvidia-ctk`), добавьте официальный репозиторий NVIDIA:

```bash
curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey \
  | sudo gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
curl -fsSL https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list \
  | sed 's#^deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' \
  | sudo tee /etc/apt/sources.list.d/nvidia-container-toolkit.list >/dev/null
sudo apt update
sudo apt install -y nvidia-container-toolkit
```

Настройте GPU runtime (только если он ещё не настроен; перезапуск Docker может прервать работающие контейнеры, поэтому делайте это на тестовом компьютере):

```bash
sudo nvidia-ctk runtime configure --runtime=docker
sudo systemctl restart docker
sudo docker info --format '{{json .Runtimes}}'
sudo docker run --rm --gpus all ubuntu:24.04 nvidia-smi
```

Последняя команда должна показать GPU внутри контейнера. [Документация NVIDIA Container Toolkit](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/install-guide.html).

## 2. Получение проекта

Распакуйте обновлённый архив или клонируйте ваш репозиторий после отправки исправлений. В терминале перейдите в корень проекта (папка с `README.md`, `search/`, `corpus/`, `test-debian.sh`):

```bash
cd /путь/к/CommandWise
bash test-debian.sh --help
```

Не запускайте весь скрипт через `sudo`: он сам вызовет sudo при необходимости доступа к Docker. Для архива с Windows при необходимости используйте `bash test-debian.sh`, не требуется делать файл исполняемым вручную. Исходник скрипта сохранён в LF.

## 3. Режимы проверки

| Режим | Команда | Что проверяет |
| --- | --- | --- |
| Unit | `bash test-debian.sh unit` | pytest (включая API, фильтрацию систем, восстановление индекса в локальном режиме и сохранение загруженных документов); без GPU |
| CPU | `bash test-debian.sh cpu` | unit + временный индекс всего корпуса + три dev-benchmark BM25; без GPU |
| Retrieval | `bash test-debian.sh retrieval` | CPU + контрольный набор из 30 фрагментов/15 вопросов, BM25 и BM25+E5; без GPU |
| Full | `bash test-debian.sh full` | Retrieval + генерация ответов через Qwen3-14B с NVIDIA GPU |

Режим без аргументов — `cpu`. При первом запуске скрипт создаёт отдельное виртуальное окружение `.commandwise/test-venv`, устанавливает зависимости из `search/requirements.lock.txt`, а при изменении этого файла обновляет зависимости. Если уже есть корректное окружение с Python 3.13 и зависимостями, можно указать его явно:

```bash
CW_TEST_PYTHON="$PWD/search/.venv/bin/python" bash test-debian.sh cpu
```

Этот вариант не устанавливает пакеты автоматически. При проблеме установки зависимостей используйте закреплённые версии проекта и разберите сообщение pip, не заменяйте версии молча.

Модели в режимах `retrieval` и `full` загружаются по закреплённым ревизиям Hugging Face и проверяются по SHA-256. Уже скачанные файлы из `.commandwise/models` переиспользуются. При несовпадении контрольной суммы существующий файл не перезаписывается. Если модели хранятся отдельно, задайте `CW_MODELS_DIR=/absolute/path` (внутри нужны `embedding/` и `llm/`).

## 4. Полный прогон на 12 ГБ VRAM

Проверьте, что видеокарта свободна. Если уже работает обычный CommandWise на том же GPU, остановите только его LLM после согласования с пользователями либо выберите другую GPU. Скрипт сам рабочий сервис не останавливает. Например, на отдельной тестовой машине с запущенным Compose:

```bash
bash commandwise.sh stop llm
```

Запустите:

```bash
bash test-debian.sh full
```

Настройки по умолчанию:

| Параметр | Значение |
| --- | --- |
| Модель | Qwen3-14B Q4_K_M (GGUF) |
| Вычисления эмбеддингов | CPU (ONNX Runtime) |
| GPU | NVIDIA, индекс 0 |
| Слои на GPU | `all` |
| Контекст | 4096 токенов на единственный слот |
| Параллельность | 1 (`--parallel 1`, `--jobs 1`) |
| Лимит ответа | 256 токенов |
| Температура, seed | 0, 42 |
| Thinking | отключён |
| Top-k | 5 |

Обычная сборка использует два слота и общий контекст 8192, восьмибитный KV-кеш K/V и batch/ubatch 256/128; уменьшенный тестовый профиль снижает потребление памяти. 12 ГБ VRAM не гарантируют успешную загрузку всех слоёв: зависит от GPU, драйвера, занятости памяти и runtime. Если контейнер завершился с CUDA OOM, сначала освободите GPU, затем попробуйте частичный перенос слоёв на CPU:

```bash
CW_GPU_LAYERS=32 bash test-debian.sh full
```

При необходимости уменьшайте число слоёв дальше (например, до 24) и обеспечьте запас RAM. Для другой видеокарты: `CW_GPU_ID=1 bash test-debian.sh full`. Если сервер не готов за 300 секунд, допустимо увеличить `CW_LLM_READY_TIMEOUT=600`. Уменьшение `CW_CTX_SIZE` может привести к переполнению контекста: не делайте это без проверки запросов. Лимит генерации можно изменить через `CW_MAX_TOKENS`, например `128` для сравнения с прежним отчётом; ограничения и условия сравнения обязательно указывайте в отчёте. Таймаут каждого запроса в benchmark составляет 240 секунд; частичный CPU offload может оказаться слишком медленным.

Скрипт запускает отдельный контейнер llama.cpp (тот же pinned digest, что в `infra/compose.yaml`, либо явный `LLAMA_IMAGE`), публикует временный порт только на `127.0.0.1`, ждёт `/health`, проверяет список моделей, выполняет генерацию и удаляет именно этот контейнер при выходе. Не изменяет рабочие тома БД и корпуса, не публикует LLM наружу. При принудительном завершении процесса SIGKILL автоматическая уборка не гарантируется: проверьте `sudo docker ps -a` и удалите только тестовый контейнер, если он остался. Если вы вручную остановили рабочий LLM, после теста восстановите его `bash commandwise.sh start llm`.

## 5. Результаты

Каждый запуск создаёт новый каталог `.commandwise/test-runs/<UTC-время>-<суффикс>/` (точный путь выводится в терминале). Он исключён из Git. В режиме `cpu` и выше индекс строится из отдельной копии корпуса, оригинальный manifest не меняется.

| Файл | Содержание |
| --- | --- |
| `run.log`, `pytest.xml` | Журнал запуска и отчёт тестов JUnit |
| `python-packages.txt`, `git-revision.txt`, `git-status.txt` | Версии зависимостей и состояние Git (если запущено в клоне) |
| `retrieval-dev.json`, `retrieval-new-dev.json`, `sections-dev.json` | Dev-метрики по командам и разделам полного корпуса |
| `checkpoint-retrieval.json` | Recall@5 и MRR@5 для BM25 и hybrid на фиксированном наборе |
| `checkpoint-answers.json` | Ответы модели, ID фрагментов, времена, причины завершения и хеши |
| `review.jsonl` | Шаблон ручной проверки, поле `correct` изначально `null` |
| `llama-config.txt`, `llama-models.json`, `llama.log`, `gpu-before.csv`, `gpu-loaded.csv` | Параметры, модель и диагностика GPU (не пиковая VRAM; это снимки до/после загрузки) |

На исправленной копии при проверке CPU были получены 20 passed, 52 команды, 415 фрагментов, Recall@5 по разделам 100%, MRR@5 0,877. Это dev-набор, не независимая оценка. Метрики и время на другом компьютере могут отличаться. Контрольный набор checkpoint из 30 фрагментов не менялся — его нельзя смешивать с результатом на полном корпусе.

Если любой этап завершается с ошибкой, скрипт останавливается; частичные отчёты сохраняются. Успешные тесты CPU не подтверждают качество LLM. Прогон `full` проверяет поиск и генерацию напрямую, но не полный пользовательский путь через Go, PostgreSQL и React. CI дополнительно проверяет Go и React.

## 6. Ручная оценка и итоговые метрики

После успешного `full` откройте `checkpoint-answers.json`: для каждого Q01–Q15 есть вопрос, эталон `reference_answer`, фактический `answer`, контекст и `finish_reason`. Проверьте ответы согласно [протоколу](README.md). Для каждой строки в `review.jsonl` заполните `correct` значением `true` или `false` и запишите обоснование в `note`. Не меняйте ID или `answer_sha256`; не используйте старый review для новых ответов. Шаблон с `null` намеренно не является выставленной оценкой.

Из корня проекта задайте точный путь к результатам (показан в терминале), затем вычислите метрики:

```bash
RUN="$PWD/.commandwise/test-runs/ВСТАВЬТЕ-ИМЯ-КАТАЛОГА"
PY="$PWD/.commandwise/test-venv/bin/python"
cd search
"$PY" -m app.benchmark_checkpoint score \
  --answers "$RUN/checkpoint-answers.json" \
  --review "$RUN/review.jsonl" \
  --output "$RUN/checkpoint-reviewed.json"
```

Если использовали `CW_TEST_PYTHON`, укажите тот же интерпретатор в `PY`. Программа проверяет полноту прогона и хеш каждого ответа. После этого в `checkpoint-reviewed.json` будут Accuracy (10 обычных вопросов) и Correct Rejection Rate (5 ловушек). До ручной оценки эти показатели неизвестны. Для отчёта сохраните конфигурацию, версию Git, тип GPU, лимит токенов, метрики, примеры ошибок; не подменяйте архивный `benchmark/results/checkpoint.json` без отдельного согласованного обновления.

## 7. Другие компоненты

На GitHub проверки Python, Go и React автоматически запускаются при push/pull request. Локально при наличии Go версии из `backend/go.mod` и Node.js 22:

```bash
(cd backend && go test ./... && go build ./...)
(cd frontend && npm ci && npm run build)
```

Эти команды не заменяют интеграционную проверку работающего веб-приложения. Для неё используйте обычную инструкцию в корневом README.
