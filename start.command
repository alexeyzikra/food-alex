#!/bin/zsh

cd "$(dirname "$0")" || exit 1

if [ -x "/opt/homebrew/bin/node" ]; then
  NODE_BIN="/opt/homebrew/bin/node"
elif [ -x "/usr/local/bin/node" ]; then
  NODE_BIN="/usr/local/bin/node"
elif command -v node >/dev/null 2>&1; then
  NODE_BIN="$(command -v node)"
else
  echo ""
  echo "Не найден Node.js."
  echo "Установите Node.js 24 LTS или новее с сайта https://nodejs.org и запустите start.command снова."
  echo ""
  read -r "?Нажмите Enter, чтобы закрыть окно..."
  exit 1
fi

NODE_VERSION="$("$NODE_BIN" -p "process.versions.node" 2>/dev/null)"
NODE_MAJOR="${NODE_VERSION%%.*}"
if [ -z "$NODE_MAJOR" ] || [ "$NODE_MAJOR" -lt 24 ]; then
  echo ""
  echo "Найден Node.js ${NODE_VERSION:-неизвестной версии}, но нужен Node.js 24 или новее."
  echo "Обновите Node.js (например, через Homebrew: brew install node) и запустите start.command снова."
  echo ""
  read -r "?Нажмите Enter, чтобы закрыть окно..."
  exit 1
fi

exec "$NODE_BIN" server.mjs
