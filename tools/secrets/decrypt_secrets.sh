#!/usr/bin/env bash
# Decrypts tools/secrets/encrypted_secrets.tar.gz.enc and puts the secret files in place.
# See tools/secrets/README.md.

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

usage() {
  cat <<EOF
Usage: tools/secrets/decrypt_secrets.sh [--dry-run] [--force]

Decrypts $ARCHIVE_FILE into the project.

Password, first one found: SECRETS_PASSWORD environment variable,
$PASSWORD_FILE, interactive prompt (saved to $PASSWORD_FILE when it works).

Options:
  --dry-run   Only show which local files would be added or overwritten.
  --force     Overwrite local secret files that differ from the archive without asking.
  -h, --help  Show this help.
EOF
}

dry_run=false
force=false
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) dry_run=true ;;
    --force) force=true ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      die "Unknown option: $1"
      ;;
  esac
  shift
done

require_commands openssl tar gzip cmp
[ -f "$ARCHIVE_FILE" ] || die "$ARCHIVE_FILE does not exist. Create it with tools/secrets/encrypt_secrets.sh."
read_secret_paths

load_password
decrypted_archive="$TMP_DIR/secrets.tar.gz"
if ! decrypt_file "$ARCHIVE_FILE" "$decrypted_archive"; then
  die "Could not decrypt $ARCHIVE_FILE with $(describe_password_source). The password is wrong or the archive is damaged."
fi
if [ "$PASSWORD_SOURCE" = "prompt" ]; then
  save_password
fi
if [ "$DECRYPTED_ITERATIONS" != "$PBKDF2_ITERATIONS" ]; then
  warn "The archive uses the old, weaker key derivation ($DECRYPTED_ITERATIONS PBKDF2 iterations). Run tools/secrets/encrypt_secrets.sh to upgrade it."
fi

# Extract into a temporary directory first, to see what would change in the project.
extracted_dir="$TMP_DIR/extracted"
mkdir "$extracted_dir"
extract_archive "$decrypted_archive" "$extracted_dir"

list_files "$extracted_dir" >"$TMP_DIR/archive_files.lst"
: >"$TMP_DIR/added.lst"
: >"$TMP_DIR/overwritten.lst"
while IFS= read -r file; do
  if [ ! -e "$file" ]; then
    printf '%s\n' "$file" >>"$TMP_DIR/added.lst"
  elif ! cmp -s "$extracted_dir/$file" "$file"; then
    printf '%s\n' "$file" >>"$TMP_DIR/overwritten.lst"
  fi
done <"$TMP_DIR/archive_files.lst"

archive_version="unknown"
if [ -f "$VERSION_FILE" ]; then
  archive_version="$(head -n 1 "$VERSION_FILE")"
fi
log "Secrets archive version: $archive_version (see $CHANGELOG_FILE)."

if [ ! -s "$TMP_DIR/added.lst" ] && [ ! -s "$TMP_DIR/overwritten.lst" ]; then
  log "Local secret files are already up to date."
  exit 0
fi

if [ -s "$TMP_DIR/added.lst" ]; then
  log "New files:"
  sed 's/^/  /' "$TMP_DIR/added.lst"
fi
if [ -s "$TMP_DIR/overwritten.lst" ]; then
  log "Local files that differ from the archive and will be overwritten:"
  sed 's/^/  /' "$TMP_DIR/overwritten.lst"
fi

if [ "$dry_run" = true ]; then
  log "Dry run, nothing was changed."
  exit 0
fi

if [ -s "$TMP_DIR/overwritten.lst" ] && [ "$force" = false ]; then
  if ! is_interactive; then
    die "Local secret files differ from the archive. Run again with --force to overwrite them, or encrypt your local changes first."
  fi
  confirm "Overwrite these local files? Changes you have not encrypted will be lost." || die "Cancelled, nothing was changed."
fi

# Copy only regular files, so nothing from the archive can write outside the listed paths.
cat "$TMP_DIR/added.lst" "$TMP_DIR/overwritten.lst" | while IFS= read -r file; do
  mkdir -p "$(dirname "$file")"
  cp "$extracted_dir/$file" "$file"
done

log "Decryption complete."
