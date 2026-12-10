# Release runbook

- Before publishing, run `bash scripts/check-release.sh` from the repository root.
- Verify the release ZIP and SHA-256 checksum. Unpack the ZIP and verify the app signature, version, and architecture.
- Report skipped manual checks and include validation logs in the handover. Broad GUI, sleep/wake, and Keychain-denial checks require an explicit request.
- Group changelog entries and release notes under **Added**, **Fixed**, and **Changed**. Derive release notes from the matching changelog section and preserve its headings.
- Include the release version and substantive change in the release commit. Use the exact tag as the GitHub release title (for example, `v0.9.8`).

## Versioning and build batches

- Build only on an explicit build or release-gate request. `scripts/check-release.sh` builds the app; do not run it without that authorization. Release preparation alone is not authorization to build or publish.
- Each new authorized build request starts one batch: advance the build number exactly once. Retries after failure and gate reruns for that build retain the same version and build number. A gate request validating the current build does not advance the number unless a new build is requested.
- With `MUTY_RELEASE_VERSION` unset, increment the build number in `VERSION` manually before the batch's first build.
- With `MUTY_RELEASE_VERSION` set, `scripts/build-app.sh` computes the next build number and writes `VERSION` only after successful signature verification. Do not also increment it manually. After success, unset the variable for subsequent builds and gate runs in the same batch. If a build fails before `VERSION` is written, retry with the same variable and unchanged `VERSION` to reuse the same number.
- After a published release, advance the patch version for the next development build (for example, `0.9.12` → `0.9.13`), unless the user specifies another version. Keep it throughout development until release.
- Build with `scripts/build-app.sh` and verify `codesign --verify --deep --strict dist/muty.app` before runnable app handover. Follow the workspace's sandbox approval rules; a retry outside the sandbox remains in the same batch.
