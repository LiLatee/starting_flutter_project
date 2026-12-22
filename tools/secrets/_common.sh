#!/usr/bin/env bash
# Shared helpers for the secrets scripts. Sourced by encrypt_secrets.sh, decrypt_secrets.sh
# and purge_secrets.sh; not meant to be run on its own.
#
# Works with macOS /bin/bash 3.2, so no mapfile, associative arrays or ${var,,}.

set -euo pipefail
umask 077

SECRETS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
PROJECT_ROOT="$(cd "$SECRETS_DIR/../.." && pwd -P)"
cd "$PROJECT_ROOT"

ARCHIVE_FILE="tools/secrets/encrypted_secrets.tar.gz.enc"
LIST_FILE="tools/secrets/secret_files_list.txt"
PASSWORD_FILE="tools/secrets/encryption_password.txt"
CHANGELOG_FILE="tools/secrets/CHANGELOG.md"
CHANGELOG_MARKER="<!-- encrypt_secrets.sh adds new entries below this line. -->"

# PBKDF2 iterations used for new archives. Archives created before this value was set
# explicitly used OpenSSL's default (10000); decryption still accepts them.
PBKDF2_ITERATIONS=600000
LEGACY_PBKDF2_ITERATIONS=10000
MIN_NEW_PASSWORD_LENGTH=16

# Stops macOS tar from adding AppleDouble (._*) files to the archive.
export COPYFILE_DISABLE=1

TMP_DIR="$(mktemp -d)"
PARTIAL_ARCHIVE_FILE="$ARCHIVE_FILE.partial"
cleanup() {
  rm -rf "$TMP_DIR"
  rm -f "$PARTIAL_ARCHIVE_FILE"
}
trap cleanup EXIT

log() { printf '%s\n' "$*"; }
warn() { printf 'Warning: %s\n' "$*" >&2; }
error() { printf 'Error: %s\n' "$*" >&2; }
die() {
  error "$@"
  exit 1
}

is_interactive() { [ -t 0 ]; }

confirm() {
  local answer
  read -r -p "$1 [y/N] " answer || true
  case "$answer" in
    y | Y | yes | YES) return 0 ;;
    *) return 1 ;;
  esac
}

require_commands() {
  local command_name
  for command_name in "$@"; do
    command -v "$command_name" >/dev/null 2>&1 || die "'$command_name' is required but not installed."
  done
}

require_git_repo() {
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "$PROJECT_ROOT is not a git repository."
}

# --- Secret paths -------------------------------------------------------------

# Prints an error and fails when the path from secret_files_list.txt is not a plain relative path.
validate_secret_path() {
  local path="$1"
  case "$path" in
    /*) error "Secret path '$path' in $LIST_FILE must be relative to the project root." ;;
    ./*) error "Secret path '$path' in $LIST_FILE must not start with './'." ;;
    . | .. | ../* | */.. | */../* | */./* | */.) error "Secret path '$path' in $LIST_FILE must not contain '.' or '..' segments." ;;
    *'*'* | *'?'* | *'['*) error "Secret path '$path' in $LIST_FILE must not contain wildcards." ;;
    *) return 0 ;;
  esac
  return 1
}

# Reads secret_files_list.txt into SECRET_PATHS. Skips empty lines and '#' comments,
# trims whitespace and Windows line endings. An invalid path stops the script, unless
# --skip-invalid is passed: then it is skipped and counted in INVALID_SECRET_PATHS.
read_secret_paths() {
  local skip_invalid="${1:-}" line
  [ -f "$LIST_FILE" ] || die "$LIST_FILE does not exist. Create it with one secret path per line."
  SECRET_PATHS=()
  INVALID_SECRET_PATHS=0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    line="$(printf '%s' "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    case "$line" in '' | '#'*) continue ;; esac
    if ! validate_secret_path "$line"; then
      [ "$skip_invalid" = "--skip-invalid" ] || exit 1
      INVALID_SECRET_PATHS=$((INVALID_SECRET_PATHS + 1))
      continue
    fi
    SECRET_PATHS+=("$line")
  done <"$LIST_FILE"
  [ "${#SECRET_PATHS[@]}" -gt 0 ] || die "$LIST_FILE does not list any paths."
}

# Succeeds when the archive member is one of the listed paths or lies inside one of them.
is_listed_path() {
  local member="${1%/}" path
  for path in "${SECRET_PATHS[@]}"; do
    case "$member" in "$path" | "$path"/*) return 0 ;; esac
  done
  return 1
}

# A secret must be ignored by git and must not be tracked, so it can never be committed
# and purge_secrets.sh can never delete a file that belongs to the repository.
# Prints an error and fails when the path is tracked or not ignored.
check_git_ignored() {
  local path="$1"
  if [ -n "$(git ls-files -- "$path")" ]; then
    error "'$path' is tracked by git. Remove it from the repository (git rm --cached) before treating it as a secret."
    return 1
  fi
  if ! git check-ignore -q -- "$path"; then
    error "'$path' is not ignored by git. Add it to .gitignore so it is never committed."
    return 1
  fi
}

ensure_git_ignored() {
  check_git_ignored "$1" || exit 1
}

# Secret paths may hold only regular files and directories. A symlink could make the scripts
# read or write files outside the listed paths.
ensure_no_special_files() {
  local unexpected
  unexpected="$(find "$@" ! -type f ! -type d)"
  [ -z "$unexpected" ] || die "Secrets must be regular files or directories, but these are not (for example symlinks): $unexpected"
}

# --- Password -----------------------------------------------------------------

# Sets PASSWORD_VALUE and PASSWORD_SOURCE (env, file or prompt).
# Order: SECRETS_PASSWORD environment variable, encryption_password.txt, interactive prompt.
load_password() {
  local prompt_text="${1:-Secrets password: }"
  if [ -n "${SECRETS_PASSWORD:-}" ]; then
    PASSWORD_VALUE="$SECRETS_PASSWORD"
    PASSWORD_SOURCE="env"
    return
  fi
  if [ -s "$PASSWORD_FILE" ]; then
    PASSWORD_VALUE=""
    IFS= read -r PASSWORD_VALUE <"$PASSWORD_FILE" || true
    PASSWORD_VALUE="${PASSWORD_VALUE%$'\r'}"
    [ -n "$PASSWORD_VALUE" ] || die "The first line of $PASSWORD_FILE is empty."
    PASSWORD_SOURCE="file"
    return
  fi
  is_interactive || die "No password. Set SECRETS_PASSWORD or put the password in $PASSWORD_FILE."
  PASSWORD_VALUE="$(prompt_password "$prompt_text")"
  PASSWORD_SOURCE="prompt"
}

prompt_password() {
  local password=""
  IFS= read -r -s -p "$1" password || true
  printf '\n' >&2
  [ -n "$password" ] || die "The password must not be empty."
  printf '%s' "$password"
}

# Asks for a new password twice, so a typo cannot lock everyone out of the archive.
prompt_new_password() {
  # Command substitutions do not inherit `set -e` in bash 3.2, hence the explicit `|| exit 1`.
  local first second
  first="$(prompt_password "New secrets password: ")" || exit 1
  [ "${#first}" -ge "$MIN_NEW_PASSWORD_LENGTH" ] ||
    die "The new password must have at least $MIN_NEW_PASSWORD_LENGTH characters. Generate one with: openssl rand -base64 24"
  second="$(prompt_password "Repeat the new password: ")" || exit 1
  [ "$first" = "$second" ] || die "The passwords do not match."
  printf '%s' "$first"
}

save_password() {
  printf '%s\n' "$PASSWORD_VALUE" >"$PASSWORD_FILE"
  chmod 600 "$PASSWORD_FILE"
  log "Saved the password to $PASSWORD_FILE."
}

describe_password_source() {
  case "$PASSWORD_SOURCE" in
    env) printf 'the SECRETS_PASSWORD environment variable' ;;
    file) printf '%s' "$PASSWORD_FILE" ;;
    *) printf 'the password you typed' ;;
  esac
}

# --- Encryption ---------------------------------------------------------------

# The password goes to openssl through the environment of that one process,
# never through the command line or a file.
encrypt_file() {
  OPENSSL_SECRETS_PASSWORD="$PASSWORD_VALUE" openssl enc -aes-256-cbc -salt -pbkdf2 \
    -iter "$PBKDF2_ITERATIONS" -md sha256 \
    -in "$1" -out "$2" -pass env:OPENSSL_SECRETS_PASSWORD
}

# Checks the gzip checksum of $1. Exit code 2 of `gzip -t` is only a warning:
# macOS tar pads its output with zeros, which gzip reports as "trailing garbage".
is_valid_gzip() {
  local status=0
  gzip -t "$1" 2>/dev/null || status=$?
  [ "$status" -ne 1 ]
}

# Decrypts archive $1 into the gzipped tar $2 and checks it is a valid archive.
# AES-CBC alone cannot tell a wrong password apart from a right one reliably,
# so the gzip checksum and the tar listing are the real check.
# Sets DECRYPTED_ITERATIONS to the PBKDF2 iterations that worked.
decrypt_file() {
  local input="$1" output="$2" iterations
  for iterations in "$PBKDF2_ITERATIONS" "$LEGACY_PBKDF2_ITERATIONS"; do
    if OPENSSL_SECRETS_PASSWORD="$PASSWORD_VALUE" openssl enc -d -aes-256-cbc -salt -pbkdf2 \
      -iter "$iterations" -md sha256 \
      -in "$input" -out "$output" -pass env:OPENSSL_SECRETS_PASSWORD 2>/dev/null &&
      is_valid_gzip "$output" &&
      tar -tzf "$output" >/dev/null 2>&1; then
      DECRYPTED_ITERATIONS="$iterations"
      return 0
    fi
  done
  rm -f "$output"
  return 1
}

# Every member of the archive must be a relative path inside one of the listed secret paths.
# With --allow-unlisted it only has to be a relative path inside the project.
validate_archive_members() {
  local archive="$1" allow_unlisted="${2:-}" member
  tar -tzf "$archive" >"$TMP_DIR/members.lst"
  while IFS= read -r member || [ -n "$member" ]; do
    case "$member" in
      /* | .. | ../* | */.. | */../*) die "The archive contains an unsafe path: '$member'." ;;
    esac
    [ "$allow_unlisted" = "--allow-unlisted" ] || is_listed_path "$member" ||
      die "The archive contains '$member', which is not listed in $LIST_FILE."
  done <"$TMP_DIR/members.lst"
}

# Checks archive $1 and extracts it into the existing directory $2, which must not be the project:
# files are copied into the project from there, so tar never writes into it directly.
# $3 is passed to validate_archive_members.
extract_archive() {
  local archive="$1" destination="$2"
  validate_archive_members "$archive" "${3:-}"
  tar -xzf "$archive" -C "$destination"
  (cd "$destination" && ensure_no_special_files .)
}

# --- Changelog ----------------------------------------------------------------

# Prints everything above the entries. encrypt_secrets.sh rewrites it on every run,
# so the whole changelog is generated.
print_changelog_header() {
  cat <<EOF
<!-- GENERATED FILE - DO NOT EDIT. Written by tools/secrets/encrypt_secrets.sh. -->

# Secrets changelog

> **Generated file, do not edit it by hand.** \`tools/secrets/encrypt_secrets.sh\` adds an entry
> every time it encrypts the secrets. The newest entry is the version of the committed archive.

When and by whom the secrets changed, newest first.

$CHANGELOG_MARKER
EOF
}

# Prints the version of the newest changelog entry, or 0 when there is no changelog or no entry yet.
# Fails when the marker is missing or the newest heading is not "## Version <number> - ...".
read_changelog_version() {
  [ -f "$CHANGELOG_FILE" ] || {
    printf '0\n'
    return 0
  }
  awk -v marker="$CHANGELOG_MARKER" '
    $0 == marker { in_entries = 1; next }
    in_entries && /^## / {
      if ($0 ~ /^## Version [0-9]+ - /) { split($0, words, " "); version = words[3] } else { invalid = 1 }
      found = 1
      exit
    }
    END {
      if (!in_entries || invalid) exit 1
      print (found ? version : 0)
    }
  ' "$CHANGELOG_FILE"
}

# --- File comparison ----------------------------------------------------------

# Prints the regular files under directory $1, relative to it and sorted.
list_files() {
  [ -d "$1" ] || return 0
  (cd "$1" && find . -type f ! -name .DS_Store | sed 's|^\./||' | LC_ALL=C sort)
}

# Compares the files under directory $1 (before) with directory $2 (after).
# Prints one line per difference: "Added <path>", "Changed <path>" or "Removed <path>".
diff_trees() {
  local before="$1" after="$2" file
  list_files "$before" >"$TMP_DIR/before.lst"
  list_files "$after" >"$TMP_DIR/after.lst"
  LC_ALL=C comm -13 "$TMP_DIR/before.lst" "$TMP_DIR/after.lst" | sed 's/^/Added /'
  LC_ALL=C comm -12 "$TMP_DIR/before.lst" "$TMP_DIR/after.lst" | while IFS= read -r file; do
    cmp -s "$before/$file" "$after/$file" || printf 'Changed %s\n' "$file"
  done
  LC_ALL=C comm -23 "$TMP_DIR/before.lst" "$TMP_DIR/after.lst" | sed 's/^/Removed /'
}
