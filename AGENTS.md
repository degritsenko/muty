# muty workspace rules

- Work only in `degritsenko/muty` at `/Users/gritsenko/k8s/muty-public`. Before editing in each task, reread AGENTS.md and check the current branch and working tree. Preserve unrelated changes. Reread these instructions after any update in the current chat.
- Use disposable profiles, servers, and credentials for checks. Preserve user sessions, profiles, keys, the password vault, and Keychain items.
- In chat summaries, list changes within each section from most to least complex. This ordering applies only to chat. Follow the release runbook for `CHANGELOG.md` and GitHub release notes.
- Lead with the result or diff and relevant symbols. Keep full logs in files; read and report exit codes, summaries, and relevant excerpts. Read more only to diagnose a failure or unresolved risk. Link README.md and CHANGELOG.md when changed or preparing a release. Suggest a commit message for code changes.
- At the end of each task that changes files, use the app's compact native change card if available, with total added/deleted line counts and per-file details on hover. Count only this task's changes against the starting working tree, not HEAD. Omit duplicate file lists or diff tables. If the card is unavailable, report only the totals as `+N / −M`.
- The lead runs routine builds, existing test commands, signature checks, and repeated verification directly. The lead works alone by default. Delegate only substantial independent work, and use at most one reviewer when a specific significant risk warrants independent review. Report delegated models and model changes; the lead verifies findings and integrates changes.
- Give subagents narrowly scoped context and deliverables. When delegation is warranted, use the lowest-cost model suitable for the task. After a lower-cost executor's first failed attempt, the lead diagnoses the cause before any retry. Keep architecture, concurrency, security, UX, and release decisions on the lead agent.
- Get agreement before removing functionality or changing dependency sources, including vendoring or adopting a fork.

## Verification

- Build the app only when the user explicitly requests a build or a release gate that includes it. Reviews, risk investigation, and runnable handover requirements do not independently authorize a build. Without authorization, use checks that do not build the app and report any remaining verification gap.
- Follow the [build numbering and retry rules](docs/release.md#versioning-and-build-batches). Increment once per new build, never for a retry or a gate rerun on the same build.
- If Swift/Clang cache access is denied or `sandbox_apply: Operation not permitted` occurs, request approval to retry `scripts/build-app.sh` outside the sandbox. In the same environment, request that approval on the first attempt of subsequent builds.

| Scope | Required checks |
| --- | --- |
| Docs and instructions | `git diff --check` and changed links. |
| App changes | Smallest existing check covering the change. Add tests only on request, when CI or the release gate requires them, or for a concrete regression or critical security or data loss risk. Run full suites on request, when CI or the gate requires them, or when targeted checks are insufficient. |
| SSH dependency changes | On an authorized build, use `lipo -archs` and `vtool -show-build` to verify that `muty`, libssh, and libcrypto are arm64 and target macOS 14.0. Use `otool -L` to verify that non-system libraries resolve inside `dist/muty.app` without Homebrew or build-directory paths. Verify the bundle with `codesign --verify --deep --strict dist/muty.app`. |
| Runnable app handover | With build authorization, run `scripts/build-app.sh` and `codesign --verify --deep --strict dist/muty.app`. Honor explicit build deferrals; do not claim an unbuilt app is verified. |
| Release | Follow the [release runbook](docs/release.md). Run `bash scripts/check-release.sh` before publication. |

Reviews start with the diff and targeted searches. For review-only tasks, run tests on request or to resolve a concrete risk, subject to the build authorization rule above. Reuse passing checks for unchanged code and inputs. Diagnose failures and rerun affected checks after fixing the cause.

Wait for running commands or agents with bounded waits. Poll for a concrete decision or failure; avoid repeated unchanged status checks and duplicate instructions.

### GUI checks

Use GPT‑6.1 Terra for independent GUI runs requested by the user. Stop and report the blocker if any isolation check fails. Never read or modify production Keychain items.

1. Launch with `python3 -B Tests/Support/isolated_gui.py` outside the workspace sandbox through the approval flow. It copies `dist/muty.app` and blocks outbound networking. Use the launcher for every restart, including after ⌘Q. Never open the copy by name or via Finder.
2. On every launch, verify the unique bundle ID, temporary `HOME` and `CFFIXED_USER_HOME`, and isolation of preferences, profiles, vault files, SSH paths and Keychain services and access groups.
3. Before input, match the running app to the launcher's build, bundle ID, PID and executable path. Verify that the window belongs to that process and displays the matching `LAB-` profile.

## Git

Work on `main` by default. Keep an existing task branch when continuing its work. Create a branch only when needed and use the `slowhands/` prefix.

Prepare locally first. Commit, push, create tags, push tags, and publish releases each require explicit authorization. “Делай” authorizes local preparation. Release-readiness discussion grants no publication authorization. Name the feature and concrete change in the commit subject. For multiple changes, explain the main changes and reasons in the body.
