#!/usr/bin/env bash
# Remote-only logical database export for VIVOLT.
# Does not run supabase start, db reset, db push, or any database write.
set -Eeuo pipefail
umask 077

PROJECT_REF="hxwcjbmlxbqrurrmjbpf"

for cmd in supabase docker openssl tar sha256sum grep; do
  command -v "$cmd" >/dev/null 2>&1 || { echo "Missing required command: $cmd" >&2; exit 1; }
done

echo "Supabase CLI:"
supabase --version
docker info >/dev/null 2>&1 || {
  echo "Docker engine is not available. The Supabase CLI uses a Docker container for pg_dump." >&2
  echo "This is not a request to start a local Supabase database; only the Docker engine is needed for the export tool." >&2
  exit 1
}
supabase db dump --help | grep -q -- '--remote' || {
  echo "This Supabase CLI does not expose the required --remote flag. Update the CLI before continuing." >&2
  exit 1
}

read -r -s -p "Paste the VIVOLT PRODUCTION database connection string (input hidden): " DATABASE_URL
echo
if [[ "$DATABASE_URL" != postgresql://* && "$DATABASE_URL" != postgres://* ]]; then
  echo "The connection string must start with postgresql:// or postgres://." >&2
  exit 1
fi
if [[ "$DATABASE_URL" != *"$PROJECT_REF"* ]]; then
  echo "The connection string does not contain the expected VIVOLT project reference. Stopping." >&2
  unset DATABASE_URL
  exit 1
fi

read -r -p "New output directory (outside the Git repository): " OUTPUT_DIR
if [[ -z "$OUTPUT_DIR" || -e "$OUTPUT_DIR" ]]; then
  echo "Choose a non-empty path that does not already exist." >&2
  unset DATABASE_URL
  exit 1
fi
mkdir -p "$(dirname "$OUTPUT_DIR")"
mkdir "$OUTPUT_DIR"
chmod 700 "$OUTPUT_DIR"

WORK_DIR="$(mktemp -d)"
ARCHIVE_TMP="$(mktemp)"
cleanup() {
  rm -rf "$WORK_DIR"
  rm -f "$ARCHIVE_TMP"
  unset DATABASE_URL BACKUP_PASSPHRASE
}
trap cleanup EXIT

run_dump() {
  local name="$1"
  shift
  echo
  echo "Exporting $name ..."
  supabase db dump "--remote=$DATABASE_URL" "$@" 2>&1 | tee "$WORK_DIR/$name.log"
  test -s "$WORK_DIR/$name"
}

run_dump "roles.sql" --role-only -f "$WORK_DIR/roles.sql"
run_dump "schema.sql" -f "$WORK_DIR/schema.sql"
run_dump "data.sql" --data-only --use-copy \
  -x "storage.buckets_vectors" -x "storage.vector_indexes" \
  -f "$WORK_DIR/data.sql"
run_dump "migration-history-schema.sql" --schema supabase_migrations \
  -f "$WORK_DIR/migration-history-schema.sql"
run_dump "migration-history-data.sql" --schema supabase_migrations \
  --data-only --use-copy -f "$WORK_DIR/migration-history-data.sql"

AUTH_USERS="not found in data.sql — separate Auth export/review required"
AUTH_IDENTITIES="not found in data.sql — separate Auth export/review required"
if grep -Eiq 'COPY[[:space:]]+"?auth"?\."?users"?|INSERT[[:space:]]+INTO[[:space:]]+"?auth"?\."?users"?' "$WORK_DIR/data.sql"; then
  AUTH_USERS="found in data.sql"
fi
if grep -Eiq 'COPY[[:space:]]+"?auth"?\."?identities"?|INSERT[[:space:]]+INTO[[:space:]]+"?auth"?\."?identities"?' "$WORK_DIR/data.sql"; then
  AUTH_IDENTITIES="found in data.sql"
fi

{
  echo "VIVOLT FULL DATABASE BACKUP"
  echo "Project ref: $PROJECT_REF"
  echo "Created UTC: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "CLI version: $(supabase --version)"
  echo "Auth users: $AUTH_USERS"
  echo "Auth identities: $AUTH_IDENTITIES"
  echo
  echo "File sizes and SHA-256:"
  (cd "$WORK_DIR" && sha256sum roles.sql schema.sql data.sql migration-history-schema.sql migration-history-data.sql)
} > "$WORK_DIR/MANIFEST.txt"

tar -czf "$ARCHIVE_TMP" -C "$WORK_DIR" \
  roles.sql schema.sql data.sql migration-history-schema.sql migration-history-data.sql \
  MANIFEST.txt roles.sql.log schema.sql.log data.sql.log \
  migration-history-schema.sql.log migration-history-data.sql.log

read -r -s -p "Choose an encryption passphrase for the backup archive: " BACKUP_PASSPHRASE
echo
if [[ ${#BACKUP_PASSPHRASE} -lt 16 ]]; then
  echo "Use a passphrase of at least 16 characters." >&2
  exit 1
fi

printf '%s' "$BACKUP_PASSPHRASE" | openssl enc -aes-256-cbc -pbkdf2 -salt \
  -in "$ARCHIVE_TMP" -out "$OUTPUT_DIR/database-backup.tar.gz.enc" -pass stdin

printf '%s' "$BACKUP_PASSPHRASE" | openssl enc -d -aes-256-cbc -pbkdf2 \
  -in "$OUTPUT_DIR/database-backup.tar.gz.enc" -pass stdin | tar -tzf - >/dev/null

echo
echo "Encrypted database archive created:"
echo "$OUTPUT_DIR/database-backup.tar.gz.enc"
echo "Archive verification: passed"
echo "Auth users: $AUTH_USERS"
echo "Auth identities: $AUTH_IDENTITIES"
echo "Keep the encryption passphrase separately. This script did not modify Production."
