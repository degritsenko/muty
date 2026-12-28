# Contributing

Report vulnerabilities privately as described in the [security policy](SECURITY.md#reporting-a-vulnerability).

## Development

Use an Apple silicon Mac running macOS 14 or later with Xcode command-line tools, Swift 6.2 or later and CMake on your `PATH`.

From the repository root, build the SSH dependencies and the Swift package.

```sh
bash scripts/build-ssh-deps.sh
swift build --build-system native
```

The dependency script downloads pinned libssh and OpenSSL source archives, verifies their SHA-256 checksums and builds both libraries for macOS 14. No Homebrew libraries are required.

## Testing

Use disposable credentials, profiles, Keychain items and servers. Never use production data or systems. Add or extend tests only for changed behavior, concrete bug fixes or critical security and data-loss risks.

Run these checks before submitting a pull request.

```sh
for script in scripts/*.sh; do bash -n "$script"; done
git diff --check
bash scripts/test.sh
```

For SSH or SFTP changes, start Docker and run the integration checks **after** `scripts/test.sh` builds the test executable.

```sh
MUTY_TEST_PTY=1 bash scripts/test-integration.sh
```

## Pull requests

- Keep changes focused. Describe what changes for users and any security or data-loss risks.
- List the checks you ran, their results and any manual checks you skipped.
- Exclude generated builds, profiles, XML exports, credentials, private keys, logs and machine-specific paths.

## Packaging and releases

Run `bash scripts/build-app.sh` to build an ad-hoc-signed app at `dist/muty.app` using the current version and build number. For distribution, set `SIGN_IDENTITY` to a Developer ID Application identity.

Set `MUTY_RELEASE_VERSION` to the new version before running the build script. After a successful build and signature check, the script records the version and increments the build number.

Before publishing, run `bash scripts/check-release.sh`. This requires Docker, runs the test and integration checks, builds the app and verifies its signature.
