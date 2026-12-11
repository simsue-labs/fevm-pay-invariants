#!/usr/bin/env bash
# Run one of the external fuzzing engines against test/echidna/EchidnaProperties.sol.
#
#   bash scripts/engines.sh echidna
#   bash scripts/engines.sh medusa
#
# Both engines compile through crytic-compile, which needs a `solc` on PATH; this script takes
# the one Foundry already downloaded (0.8.30, the version foundry.toml pins) rather than a
# second copy. Tools land in .tools/ and are not committed.
set -euo pipefail

ENGINE="${1:-echidna}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

TOOLS="$ROOT/.tools"
BIN="$TOOLS/bin"
mkdir -p "$TOOLS" "$BIN"

# 1. The solc foundry.toml pins, exposed under the name crytic-compile looks for.
forge build >/dev/null
SOLC="$(ls "$HOME"/.svm/0.8.30/solc-0.8.30 2>/dev/null || true)"
if [ -z "$SOLC" ]; then
  echo "solc 0.8.30 not found under ~/.svm — run 'forge build' first" >&2
  exit 1
fi
ln -sf "$SOLC" "$BIN/solc"

# 2. crytic-compile, which both engines use to compile the project.
command -v crytic-compile >/dev/null || pip install --quiet crytic-compile

# 3. The engine itself.
case "$ENGINE" in
  echidna)
    VERSION="2.4.0"
    mkdir -p "$TOOLS/echidna"
    if [ ! -x "$TOOLS/echidna/echidna" ]; then
      curl -sL -o "$TOOLS/echidna.tar.gz" \
        "https://github.com/crytic/echidna/releases/download/v${VERSION}/echidna-${VERSION}-x86_64-linux.tar.gz"
      tar xzf "$TOOLS/echidna.tar.gz" -C "$TOOLS/echidna"
      chmod +x "$TOOLS/echidna/echidna"
    fi
    PATH="$BIN:$TOOLS/echidna:$PATH" exec echidna test/echidna/EchidnaProperties.sol \
      --contract EchidnaProperties --config echidna.yaml
    ;;
  medusa)
    VERSION="1.5.1"
    if [ ! -x "$TOOLS/medusa/medusa" ]; then
      curl -sL -o "$TOOLS/medusa.tar.gz" \
        "https://github.com/crytic/medusa/releases/download/v${VERSION}/medusa-linux-x64.tar.gz"
      mkdir -p "$TOOLS/medusa"
      tar xzf "$TOOLS/medusa.tar.gz" -C "$TOOLS/medusa"
      chmod +x "$TOOLS/medusa/medusa"
    fi
    PATH="$BIN:$TOOLS/medusa:$PATH" exec medusa fuzz --config medusa.json
    ;;
  *)
    echo "unknown engine: $ENGINE (expected echidna or medusa)" >&2
    exit 2
    ;;
esac
