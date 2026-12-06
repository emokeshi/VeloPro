#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

if [[ -f ".env" ]]; then
    set -a
    # shellcheck disable=SC1091
    source ".env"
    set +a
fi

if [[ -z "${VELOPRO_API_KEY:-}" ]]; then
    echo "警告: 未检测到 VELOPRO_API_KEY 环境变量，所有 /api/* 接口将返回 401。"
    echo "请先执行: export VELOPRO_API_KEY=\"your-secret-key\" 或创建 .env 文件。"
fi

if [[ ! -d ".venv" ]]; then
    echo "创建 Python 虚拟环境 (.venv)..."
    python3 -m venv .venv
fi

# shellcheck disable=SC1091
source ".venv/bin/activate"
pip install --quiet --upgrade pip
pip install --quiet -r requirements.txt

mkdir -p data/users data/tts_cache

exec uvicorn main:app --host 0.0.0.0 --port 8765
