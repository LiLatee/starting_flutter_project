# Secrets

Secret files (API keys, signing keys, Firebase configs, Fastlane credentials) are never committed as they are.
They are kept in one encrypted archive, `encrypted_secrets.tar.gz.enc`, which is committed, and everyone
with the password decrypts it locally.

| File | What it is | In git |
| --- | --- | --- |
| `secret_files_list.txt` | Files and directories that are secrets, one path per line, relative to the project root. `#` starts a comment. | yes |
| `encrypted_secrets.tar.gz.enc` | The encrypted archive of those files. | yes |
| `CHANGELOG.md` | When, by whom and what changed in the archive; its newest entry is the archive's version. Generated, do not edit. | yes |
| `encryption_password.txt` | Your local copy of the password. | **no** (ignored) |

## Password

Every script looks for the password in this order:

1. the `SECRETS_PASSWORD` environment variable (used on CI),
2. the first line of `encryption_password.txt`,
3. a prompt in the terminal. When the password works, it is saved to `encryption_password.txt`.

Ask the project maintainer for the password, and keep it in the team's password manager.
On GitHub it is the `SECRETS_PASSWORD` repository secret.

## Get the secrets

```bash
./tools/secrets/decrypt_secrets.sh
```

If some of your local secret files differ from the archive, the script lists them and asks
before it overwrites them. Encrypt your changes first if you want to keep them.

- `--dry-run` shows what would be added or overwritten and changes nothing.
- `--force` overwrites without asking (needed when there is no terminal to ask in).

## Change a secret

1. Run `decrypt_secrets.sh` so you start from the latest secrets.
2. Edit, add or remove the files. A new file has to be inside a listed directory, or listed in
   `secret_files_list.txt` and ignored in `.gitignore`.
3. Encrypt:

   ```bash
   ./tools/secrets/encrypt_secrets.sh -m "Add the staging Sentry DSN"
   ```

   The script shows which files were added, changed or removed, encrypts them and adds an entry
   with the next version to `CHANGELOG.md`. If nothing changed, it does nothing.
4. Commit `encrypted_secrets.tar.gz.enc` and `CHANGELOG.md` together.

The archive is binary, so git cannot merge two people's changes. If the archive or `CHANGELOG.md`
conflict after a pull or rebase, someone else changed the secrets too: take their archive and
their `CHANGELOG.md`, run `decrypt_secrets.sh`, apply your change again and encrypt. The script
adds your entry again, so never merge the changelog by hand.

## Add a new secret file

1. Add its path to `secret_files_list.txt`.
2. Add the same path to `.gitignore`. The scripts refuse paths that git tracks or does not ignore.
3. Run `encrypt_secrets.sh` and commit as above.

## Change the password

```bash
./tools/secrets/encrypt_secrets.sh --new-password -m "Rotate the secrets password"
```

It asks for the current password (or takes it from `encryption_password.txt`), then twice for the
new one (at least 16 characters, for example from `openssl rand -base64 24`). Afterwards update the
`SECRETS_PASSWORD` secret on GitHub and share the new password with the team.

Old versions of the archive stay in the git history, encrypted with the old password. If you change
the password because it leaked, also replace the secrets themselves (keys, keystores, service accounts).

## Delete the decrypted secrets

```bash
./tools/secrets/purge_secrets.sh
```

Deletes every listed file and directory; the encrypted archive stays. `--include-password` also
deletes `encryption_password.txt`. It only deletes paths that git ignores and does not track,
so a wrong line in `secret_files_list.txt` cannot remove project files. Such a line is skipped
with an error, the other secrets are still deleted, and the script fails at the end.

## CI

The workflows set `SECRETS_PASSWORD` from the repository secret and run `decrypt_secrets.sh`.
The password is passed to OpenSSL through the environment and is not written to disk. If the password
is wrong or the archive is damaged, the script fails, and so does the workflow step.

## How it works

- The listed paths are packed with `tar` and gzip, then encrypted with
  `openssl enc -aes-256-cbc -pbkdf2 -iter 600000 -md sha256`.
- Decryption checks the gzip checksum and the tar listing, so a wrong password is reported as an
  error, not as an empty or broken result. Archives from before this change (10 000 PBKDF2
  iterations) still decrypt; the next `encrypt_secrets.sh` run upgrades them.
- Before anything is written, the scripts check that every listed path and every archive entry is a
  relative path inside the project, without `..`. Secrets may only be regular files and directories:
  symlinks are refused, both locally and in the archive.
- The archive is extracted into a temporary directory and only its files are copied into the project,
  so `tar` never writes into the project directly.
- `encrypt_secrets.sh` writes the new archive to a temporary file, checks that it decrypts, and only
  then replaces the old one.
- `CHANGELOG.md` is generated: on every run `encrypt_secrets.sh` rewrites its header, reads the current
  version from the newest `## Version <number> - ...` entry and adds the next one on top.
- AES-CBC does not authenticate the data, so the archive is protected against reading, not against
  deliberate tampering by someone who can push to the repository.

The shared code is in `_common.sh`.

## Platforms

The scripts need `bash` (3.2 or newer), `openssl`, `tar`, `gzip`, `cmp` and, except for decryption, `git`.

- **macOS:** tested with the system bash 3.2 and Homebrew bash 5, BSD tar and OpenSSL 3.
  LibreSSL (`/usr/bin/openssl` on macOS) also supports `-pbkdf2 -iter`.
- **Linux and WSL:** should work with GNU tar and OpenSSL 1.1.1 or newer; used on the Ubuntu CI runners.
  In WSL, run the scripts from the WSL shell on a checkout made by WSL's git, not from Windows tools.
- **Windows:** not natively (no bash). Use WSL. Git Bash has every tool the scripts need but is not
  tested; its terminal may not support the password prompt, so put the password in
  `encryption_password.txt` there.

`tools/secrets/.gitattributes` keeps the scripts' line endings as LF on every checkout: with Windows
line endings (CRLF) bash cannot run them.
