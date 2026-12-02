#!/usr/bin/env bash
# Create and verify an encrypted archive of a local backup folder.
# The source folder is never modified or deleted.
set -Eeuo pipefail
umask 077

if [[ $# -ne 2 ]]; then
  echo "Usage: $0 <source-folder> <new-output-file.enc>" >&2
  exit 2
fi

SOURCE_DIR="$1"
OUTPUT_FILE="$2"

for cmd in tar openssl wc; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "Missing required command: $cmd" >&2; exit 1; }
done
if [[ ! -d "$SOURCE_DIR" ]]; then
  echo "Source folder does not exist: $SOURCE_DIR" >&2
  exit 1
fi
if [[ -e "$OUTPUT_FILE" ]]; then
  echo "Output file already exists; choose a new path." >&2
  exit 1
fi

mkdir -p "$(dirname "$OUTPUT_FILE")"
ARCHIVE_TMP="$(mktemp)"
cleanup() {
  rm -f "$ARCHIVE_TMP"
  unset BACKUP_PASSPHRASE
}
trap cleanup EXIT

tar -czf "$ARCHIVE_TMP" -C "$SOURCE_DIR" .
read -r -s -p "Choose an encryption passphrase (at least 16 characters): " BACKUP_PASSPHRASE
echo
if [[ $(printf '%s' "$BACKUP_PASSPHRASE" | wc -c) -lt 16 ]]; then
  echo "Use a passphrase of at least 16 characters." >&2
  exit 1
fi

printf '%s' "$BACKUP_PASSPHRASE" | openssl enc -aes-256-cbc -pbkdf2 -salt \
  -in "$ARCHIVE_TMP" -out "$OUTPUT_FILE" -pass stdin
printf '%s' "$BACKUP_PASSPHRASE" | openssl enc -d -aes-256-cbc -pbkdf2 \
  -in "$OUTPUT_FILE" -pass stdin | tar -tzf - >/dev/null

echo "Encrypted archive created and verified: $OUTPUT_FILE"
echo "The original source folder was left unchanged."
