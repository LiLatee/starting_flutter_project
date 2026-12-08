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
read_secret_paths

# Check every path before deleting anything.
for path in "${SECRET_PATHS[@]}"; do
  ensure_git_ignored "$path"
done

for path in "${SECRET_PATHS[@]}"; do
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

log "Purge complete."
