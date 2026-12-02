#!/usr/bin/env bash
# Create a full Git mirror of the VIVOLT repository, including refs and history.
# Read-only against GitHub: clone/fetch only; no push, PR, merge, or deployment.
set -Eeuo pipefail
umask 077

REPOSITORY_URL="https://github.com/bejoooo/alnesr-trading.git"

for cmd in git; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "Missing required command: $cmd" >&2; exit 1; }
done

if [[ $# -ne 1 ]]; then
  echo "Usage: $0 <new-output-directory>" >&2
  exit 2
fi

OUTPUT_DIR="$1"
if [[ -e "$OUTPUT_DIR" ]]; then
  echo "Output directory already exists; choose a new path." >&2
  exit 1
fi
mkdir -p "$(dirname "$OUTPUT_DIR")"
mkdir "$OUTPUT_DIR"
chmod 700 "$OUTPUT_DIR"

echo "Cloning every available Git ref and the full repository history..."
git clone --mirror "$REPOSITORY_URL" "$OUTPUT_DIR/alnesr-trading.git"

echo "Creating a portable Git bundle..."
git -C "$OUTPUT_DIR/alnesr-trading.git" bundle create "$OUTPUT_DIR/alnesr-trading.bundle" --all
git bundle verify "$OUTPUT_DIR/alnesr-trading.bundle"

echo
echo "Git mirror and bundle created:"
echo "$OUTPUT_DIR/alnesr-trading.git"
echo "$OUTPUT_DIR/alnesr-trading.bundle"
echo "This script did not push or change anything on GitHub."
