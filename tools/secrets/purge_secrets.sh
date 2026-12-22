#!/usr/bin/env bash
# Deletes the decrypted secret files listed in tools/secrets/secret_files_list.txt.
# Only deletes paths that git ignores and does not track, so it cannot remove project files.
# See tools/secrets/README.md.

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

usage() {
  cat <<EOF
Usage: tools/secrets/purge_secrets.sh [--include-password]

Deletes the secret files and directories listed in $LIST_FILE.
The encrypted archive is kept.

Options:
  --include-password  Also delete $PASSWORD_FILE.
  -h, --help          Show this help.
EOF
}

include_password=false
while [ $# -gt 0 ]; do
  case "$1" in
    --include-password) include_password=true ;;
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

require_commands git
require_git_repo
# A wrong line must not stop the purge: every valid path is still deleted, and the script
# fails at the end, so no decrypted secret stays on disk because of another path.
read_secret_paths --skip-invalid
skipped=$INVALID_SECRET_PATHS

for path in "${SECRET_PATHS[@]}"; do
  if ! check_git_ignored "$path"; then
    skipped=$((skipped + 1))
    continue
  fi
  if [ -e "$path" ] || [ -L "$path" ]; then
    rm -rf -- "$path"
    log "Deleted: $path"
  else
    log "Not present: $path"
  fi
done

if [ "$include_password" = true ] && [ -e "$PASSWORD_FILE" ]; then
  rm -f -- "$PASSWORD_FILE"
  log "Deleted: $PASSWORD_FILE"
fi

if [ "$skipped" -gt 0 ]; then
  die "Skipped $skipped path(s) from $LIST_FILE, see the errors above. Every other secret was deleted."
fi
log "Purge complete."
