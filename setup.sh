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
  git -C "$VENDOR" submodule update --init --recursive --depth 1 -q
fi

rm -rf src lib upstream
cp -R "$VENDOR/src" src
cp -R "$VENDOR/lib" lib
mkdir -p upstream
cp -R "$VENDOR/test/mocks" upstream/mocks
echo "filecoin-pay pinned at $PIN -> src/ lib/ upstream/mocks/"
