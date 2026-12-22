#!/usr/bin/env bash
# Encrypts the files listed in tools/secrets/secret_files_list.txt into
# tools/secrets/encrypted_secrets.tar.gz.enc and records the change in
# tools/secrets/CHANGELOG.md.
# See tools/secrets/README.md.

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

usage() {
  cat <<EOF
Usage: tools/secrets/encrypt_secrets.sh [-m "what changed"] [--new-password]

Encrypts the files listed in $LIST_FILE into $ARCHIVE_FILE,
and adds an entry with the next version to $CHANGELOG_FILE.
Does nothing when the files are the same as in the current archive.

Password, first one found: SECRETS_PASSWORD environment variable,
$PASSWORD_FILE, interactive prompt. It must decrypt the current archive.

Options:
  -m, --message TEXT  Describe the change for the changelog (asked for when omitted).
  --new-password      Change the password. Asks for the current one, then twice for the new one.
  -h, --help          Show this help.
EOF
}

message=""
new_password=false
while [ $# -gt 0 ]; do
  case "$1" in
    -m | --message)
      [ $# -ge 2 ] || die "$1 needs a value."
      message="$2"
      shift
      ;;
    --new-password) new_password=true ;;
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

require_commands openssl tar gzip cmp git
require_git_repo
read_secret_paths

for path in "${SECRET_PATHS[@]}"; do
  [ -e "$path" ] || die "'$path' does not exist. Run tools/secrets/decrypt_secrets.sh first, then make your changes."
  ensure_git_ignored "$path"
done
ensure_no_special_files "${SECRET_PATHS[@]}"

if ! current_version="$(read_changelog_version)"; then
  die "Cannot read the current version from $CHANGELOG_FILE. It needs the line '$CHANGELOG_MARKER' followed by entries starting with '## Version <number> - '. It is a generated file: restore it with git."
fi
new_version=$((current_version + 1))

# --- Password and the current archive -----------------------------------------

before_dir="$TMP_DIR/before"
mkdir "$before_dir"
notes_file="$TMP_DIR/notes.lst"
: >"$notes_file"

if [ -f "$ARCHIVE_FILE" ]; then
  load_password "Current secrets password: "
  if ! decrypt_file "$ARCHIVE_FILE" "$TMP_DIR/before.tar.gz"; then
    die "$(describe_password_source) does not decrypt the current $ARCHIVE_FILE. Encrypt only with the password everyone uses; to change it, run with --new-password."
  fi
  # The current archive is only compared with the new one, so it may hold a path that was
  # renamed or removed in the list since.
  extract_archive "$TMP_DIR/before.tar.gz" "$before_dir" --allow-unlisted
  if [ "$DECRYPTED_ITERATIONS" != "$PBKDF2_ITERATIONS" ]; then
    printf 'Re-encrypted with %s PBKDF2 iterations (was %s)\n' "$PBKDF2_ITERATIONS" "$DECRYPTED_ITERATIONS" >>"$notes_file"
  fi
  if [ "$new_password" = true ]; then
    is_interactive || die "--new-password needs an interactive terminal."
    PASSWORD_VALUE="$(prompt_new_password)"
    PASSWORD_SOURCE="prompt"
    printf 'Password changed\n' >>"$notes_file"
  fi
else
  log "$ARCHIVE_FILE does not exist yet, creating a new archive."
  if [ "$new_password" = true ] || { [ -z "${SECRETS_PASSWORD:-}" ] && [ ! -s "$PASSWORD_FILE" ]; }; then
    is_interactive || die "No password. Set SECRETS_PASSWORD or put the password in $PASSWORD_FILE."
    PASSWORD_VALUE="$(prompt_new_password)"
    PASSWORD_SOURCE="prompt"
  else
    load_password
  fi
fi

# --- New archive --------------------------------------------------------------

printf '%s\n' "${SECRET_PATHS[@]}" >"$TMP_DIR/paths.lst"
new_tar="$TMP_DIR/after.tar.gz"
tar -czf "$new_tar" --no-xattrs --exclude='.DS_Store' -T "$TMP_DIR/paths.lst"

after_dir="$TMP_DIR/after"
mkdir "$after_dir"
extract_archive "$new_tar" "$after_dir"
diff_trees "$before_dir" "$after_dir" >"$TMP_DIR/changes.lst"

if [ ! -s "$TMP_DIR/changes.lst" ] && [ ! -s "$notes_file" ]; then
  log "The secret files are the same as in $ARCHIVE_FILE. Nothing to do."
  exit 0
fi

log "Changes in version $new_version:"
cat "$TMP_DIR/changes.lst" "$notes_file" | sed 's/^/  /'

if [ -z "$message" ] && is_interactive; then
  read -r -p "Describe the change for $CHANGELOG_FILE (optional): " message || true
fi

# Write the archive next to the old one, check that it decrypts, and only then replace the old one.
encrypt_file "$new_tar" "$PARTIAL_ARCHIVE_FILE"
decrypt_file "$PARTIAL_ARCHIVE_FILE" "$TMP_DIR/check.tar.gz" ||
  die "The new archive does not decrypt. $ARCHIVE_FILE was left unchanged."
mv -f "$PARTIAL_ARCHIVE_FILE" "$ARCHIVE_FILE"

if [ "$PASSWORD_SOURCE" = "prompt" ]; then
  save_password
fi

# --- Version and changelog ----------------------------------------------------

changed_at="$(date '+%Y-%m-%d %H:%M %z')"
changed_by="$(git config user.name || true)"
changed_by="${changed_by:-${USER:-unknown}}"

entry_file="$TMP_DIR/changelog_entry.md"
{
  printf '## Version %s - %s - %s\n\n' "$new_version" "$changed_at" "$changed_by"
  if [ -n "$message" ]; then
    printf '%s\n\n' "$message"
  fi
  sed -E 's/^(Added|Changed|Removed) (.*)$/- \1 `\2`/' "$TMP_DIR/changes.lst"
  sed 's/^/- /' "$notes_file"
} >"$entry_file"

# Regenerate the header, add the new entry, keep the older entries.
{
  print_changelog_header
  printf '\n'
  cat "$entry_file"
  if [ -f "$CHANGELOG_FILE" ]; then
    awk -v marker="$CHANGELOG_MARKER" 'in_entries { print } $0 == marker { in_entries = 1 }' "$CHANGELOG_FILE"
  fi
} >"$TMP_DIR/CHANGELOG.md"
cat "$TMP_DIR/CHANGELOG.md" >"$CHANGELOG_FILE"

log "Encrypted secrets version $new_version into $ARCHIVE_FILE."
log "Commit $ARCHIVE_FILE and $CHANGELOG_FILE together."
