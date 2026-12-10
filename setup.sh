#!/usr/bin/env bash
# Fetch the pinned upstream Filecoin Pay sources and place them next to the tests.
# The upstream repository is never committed here: this script is the only link to it.
set -euo pipefail

PIN="04ded6af6c15c4b5d98545f393dc656004d4aede"
VENDOR=".vendor/filecoin-pay"

if [ ! -f "$VENDOR/src/FilecoinPayV1.sol" ]; then
  rm -rf .vendor
  mkdir -p "$VENDOR"
  git init -q "$VENDOR"
  git -C "$VENDOR" remote add origin https://github.com/FilOzone/filecoin-pay.git
  git -C "$VENDOR" fetch -q --depth 1 origin "$PIN"
  git -C "$VENDOR" checkout -q FETCH_HEAD
  # Recursive fetch can stop on a test-only submodule of OpenZeppelin; fetch each
  # top-level library on its own so a 403 on one does not leave prb-math empty.
  git -C "$VENDOR" submodule update --init --recursive --depth 1 -q || true
  for m in $(grep 'path = ' "$VENDOR/.gitmodules" | sed 's/^[[:space:]]*path = //'); do
    git -C "$VENDOR" submodule update --init --depth 1 -q "$m" || true
  done
fi

for need in lib/forge-std/src lib/openzeppelin-contracts/contracts lib/prb-math/src; do
  [ -d "$VENDOR/$need" ] || { echo "missing $need after submodule fetch; run: git -C .vendor/filecoin-pay submodule update --init --depth 1" >&2; exit 1; }
done

rm -rf src lib upstream
cp -R "$VENDOR/src" src
cp -R "$VENDOR/lib" lib
mkdir -p upstream
cp -R "$VENDOR/test/mocks" upstream/mocks
echo "filecoin-pay pinned at $PIN -> src/ lib/ upstream/mocks/"
