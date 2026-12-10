#!/usr/bin/env bash
# Mutation check: break the contract on purpose and prove the suite notices.
#
# RFP 1 asks for tests that close real gaps; a suite that cannot fail proves nothing.
# This script applies one mutant at a time to the pinned FilecoinPayV1, runs the suite
# that must catch it, and fails if a mutant declared `caught` survives. A mutant
# declared `equivalent` is expected to survive and its reason is printed. The source is
# restored before exit, including on interruption.
#
# Usage: bash scripts/mutation_check.sh [--verbose]
set -uo pipefail

VERBOSE="${1:-}"
BACKUP=".mutant-backup.sol"

restore() {
  if [ -f "$BACKUP" ]; then
    cp "$BACKUP" src/FilecoinPayV1.sol
    rm -f "$BACKUP"
    echo "restored src/FilecoinPayV1.sol"
  fi
}
trap restore EXIT INT TERM

if [ ! -f src/FilecoinPayV1.sol ]; then
  echo "src/FilecoinPayV1.sol is missing; run 'bash setup.sh' first" >&2
  exit 2
fi

failures=0
while IFS=$'\t' read -r name test_file expectation why; do
  python3 scripts/mutants.py apply "$name" >/dev/null
  set +e
  if [ "$VERBOSE" = "--verbose" ]; then
    forge test --match-path "$test_file"
  else
    forge test --match-path "$test_file" >/dev/null 2>&1
  fi
  status=$?
  set -e
  python3 scripts/mutants.py restore >/dev/null

  if [ $status -ne 0 ] && [ "$expectation" = "caught" ]; then
    echo "caught      $name  ($test_file)"
  elif [ $status -ne 0 ] && [ "$expectation" = "equivalent" ]; then
    echo "caught      $name  (unexpected: declared equivalent but a test noticed)"
  elif [ $status -eq 0 ] && [ "$expectation" = "equivalent" ]; then
    echo "equivalent  $name  — survives as expected: $why"
  else
    echo "SURVIVED    $name  ($test_file) — not covered"
    failures=$((failures + 1))
  fi
done < <(python3 scripts/mutants.py list)

if [ $failures -ne 0 ]; then
  echo "$failures mutant(s) survived"
  exit 1
fi
echo "mutation check passed: every non-equivalent mutant caught"
