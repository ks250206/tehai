#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
shiki --version
for pkg in . examples/orders; do
  shiki fmt --check "$pkg"
  shiki check "$pkg" --locked
  shiki lint "$pkg"
done
shiki test
