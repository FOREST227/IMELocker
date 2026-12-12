#!/usr/bin/env bash
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"
source "$ROOT_DIR/scripts/toolchain.sh"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
SOURCES=()
for source in src/*.swift tests/*.swift; do
  case "$source" in src/main.swift|tests/IconTests.swift) continue ;; esac
  SOURCES+=("$source")
done
swiftc "${IME_SWIFT_FLAGS[@]}" -framework Cocoa -framework Carbon -framework ServiceManagement \
  "${SOURCES[@]}" -o "$TEST_DIR/regression-tests"
"$TEST_DIR/regression-tests"
swift tests/IconTests.swift
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s tests -p 'test_*.py'
