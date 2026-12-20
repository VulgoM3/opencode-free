#!/usr/bin/env bash
# Instalador do opencode-free (Linux, sem root).
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="${OPENCODE_FREE_HOME:-$HOME/.local/share/opencode-free}"
BIN_DIR="$HOME/.local/bin"
PLUGIN_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/opencode/plugins"
USQUE_VERSION="v5.0.0"
USQUE_BASE_URL="https://github.com/Diniboy1123/usque/releases/download/${USQUE_VERSION}"

say() { echo "[opencode-free] $*"; }
die() { echo "[opencode-free] erro: $*" >&2; exit 1; }

for cmd in curl flock timeout; do
  command -v "$cmd" >/dev/null 2>&1 || die "dependência ausente: $cmd"
done
if ! command -v unzip >/dev/null 2>&1 && ! command -v python3 >/dev/null 2>&1; then
  die "precisa de unzip ou python3 para extrair o usque"
fi
if ! command -v opencode >/dev/null 2>&1; then
  say "aviso: 'opencode' não está no PATH; instale o OpenCode v2 antes de usar"
fi

mkdir -p "$ROOT/bin" "$ROOT/warp" "$ROOT/run" "$ROOT/logs" "$BIN_DIR" "$PLUGIN_DIR"

install -m 755 "$REPO_DIR/rotate.sh" "$ROOT/rotate.sh"
install -m 755 "$REPO_DIR/opencode-free" "$BIN_DIR/opencode-free"
install -m 644 "$REPO_DIR/plugin/opencode-free-rotate.ts" "$PLUGIN_DIR/opencode-free-rotate.ts"
chmod 600 "$ROOT/warp/config.json" 2>/dev/null || true

if [ ! -x "$ROOT/bin/usque" ]; then
  case "$(uname -m)" in
    x86_64|amd64) arch="amd64" ;;
    aarch64|arm64) arch="arm64" ;;
    armv7l|armv7) arch="armv7" ;;
    armv6l|armv6) arch="armv6" ;;
    *) die "arquitetura não suportada pelo instalador: $(uname -m)" ;;
  esac
  url="${USQUE_BASE_URL}/usque_5.0.0_linux_${arch}.zip"
  say "baixando usque ${USQUE_VERSION} (${arch})..."
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT
  curl -fsSL -o "$tmp/usque.zip" "$url"
  if command -v unzip >/dev/null 2>&1; then
    unzip -q "$tmp/usque.zip" -d "$tmp"
  else
    python3 -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' "$tmp/usque.zip" "$tmp"
  fi
  [ -f "$tmp/usque" ] || die "usque não encontrado no zip baixado"
  install -m 755 "$tmp/usque" "$ROOT/bin/usque"
  rm -rf "$tmp"
  trap - EXIT
fi

if [ -f "$HOME/.bashrc" ]; then
  if ! grep -q 'HOME/.local/bin' "$HOME/.bashrc"; then
    printf '\nexport PATH="$HOME/.local/bin:$PATH"\n' >> "$HOME/.bashrc"
  fi
  if ! grep -q "alias opencode='opencode-free'" "$HOME/.bashrc"; then
    printf "# opencode -> wrapper com WARP rotativo\nalias opencode='opencode-free'\n" >> "$HOME/.bashrc"
  fi
fi

say "instalado:"
say "  wrapper: $BIN_DIR/opencode-free"
say "  rotator: $ROOT/rotate.sh"
say "  plugin:  $PLUGIN_DIR/opencode-free-rotate.ts"
say "  usque:   $ROOT/bin/usque"
say ""
say "próximos passos:"
say "  source ~/.bashrc   # ou abra um terminal novo"
say "  opencode-free      # sobe o WARP, registra se preciso e abre o OpenCode"
