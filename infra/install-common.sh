#!/usr/bin/env bash
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
# Keep access credentials private; retain account data and downloads on upgrades.
state="$root/.commandwise"
mkdir -p "$state/models/llm" "$state/models/embedding"
chmod 700 "$state"
config="$state/compose.env"
(
    umask 077
    temporary="$(mktemp "$state/.env-XXXXXX")"
    trap 'rm -f -- "$temporary"' EXIT
    if [[ -s "$config" ]]; then
        # Drop obsolete TLS/domain restrictions while preserving DB and JWT passwords.
        sed -E '/^(CW_DOMAIN|CW_HOST|CW_BIND|CW_PORT|COOKIE_SECURE|PUBLIC_ORIGIN)=/d' "$config" > "$temporary"
    else
        printf 'POSTGRES_PASSWORD=%s\nJWT_SECRET=%s\n' "$(openssl rand -hex 32)" "$(openssl rand -hex 48)" > "$temporary"
    fi
    mv -f -- "$temporary" "$config"
)

./commandwise.sh config --quiet
./commandwise.sh pull postgres llm
./enable-cdi.sh

download() {
    local url="$1" dest="$2" sha="$3"
    if [[ -f "$dest" ]] && printf '%s  %s\n' "$sha" "$dest" | sha256sum --check --status; then
        return
    fi
    if [[ ! -f "$dest.part" ]] || ! printf '%s  %s\n' "$sha" "$dest.part" | sha256sum --check --status; then
        echo "Загрузка $(basename -- "$dest")"
        curl --fail --location --retry 3 --connect-timeout 20 --continue-at - --output "$dest.part" "$url"
    fi
    if ! printf '%s  %s\n' "$sha" "$dest.part" | sha256sum --check --status; then
        mv -f -- "$dest.part" "$dest.invalid"
        echo "Контрольная сумма модели не совпала. Запустите установщик ещё раз." >&2
        exit 1
    fi
    chmod 0644 "$dest.part"
    mv -f -- "$dest.part" "$dest"
}
qwen='https://huggingface.co/Qwen/Qwen3-14B-GGUF/resolve/530227a7d994db8eca5ab5ced2fb692b614357fd'
e5='https://huggingface.co/intfloat/multilingual-e5-small/resolve/614241f622f53c4eeff9890bdc4f31cfecc418b3/onnx'
download "$qwen/Qwen3-14B-Q4_K_M.gguf" "$state/models/llm/qwen3-14b.gguf" '500a8806e85ee9c83f3ae08420295592451379b4f8cf2d0f41c15dffeb6b81f0'
download "$e5/model.onnx" "$state/models/embedding/model.onnx" 'ca456c06b3a9505ddfd9131408916dd79290368331e7d76bb621f1cba6bc8665'
download "$e5/tokenizer.json" "$state/models/embedding/tokenizer.json" '0b44a9d7b51c3c62626640cda0e2c2f70fdacdc25bbbd68038369d14ebdf4c39'

./commandwise.sh config --quiet
./commandwise.sh build backend frontend search
bash "$root/infra/install-labs.sh"
./repair-db-auth.sh

if [[ ! -f "$state/admin.created" ]]; then
    if [[ ! -t 0 ]]; then
        echo "Запустите установщик из интерактивного терминала, чтобы задать реквизиты администратора." >&2
        exit 1
    fi
    read -r -p 'Логин администратора: ' admin_login
    IFS= read -rs -p 'Пароль администратора: ' admin_password
    printf '\n'
    IFS= read -rs -p 'Повторите пароль: ' admin_repeat
    printf '\n'
    if [[ "$admin_password" != "$admin_repeat" ]]; then
        echo "Пароли не совпадают." >&2
        exit 1
    fi
    if ! printf '%s\n' "$admin_password" | ./commandwise.sh run --no-deps --rm -T backend admin "$admin_login"; then
        echo "Не удалось создать администратора CommandWise. Причина указана выше." >&2
        exit 1
    fi
    unset admin_password admin_repeat
    touch "$state/admin.created"
fi

exec bash "$root/infra/start.sh" --postgres-ready
