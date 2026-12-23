# muty workspace rules

- Work only in `degritsenko/muty` at `/Users/gritsenko/k8s/muty-public`. Before editing in each task, reread AGENTS.md and check branch and status; preserve unrelated changes and use `slowhands/` for new branches. Reread these instructions after any update in the current chat.
- Use disposable profiles, servers, and credentials for checks. Preserve user sessions, profiles, keys, the password vault, and Keychain items.
- In chat summaries, list changes within each section from most to least complex. This ordering applies only to chat. Follow the release runbook for `CHANGELOG.md` and GitHub release notes.
- Lead with the result or diff and relevant symbols. Keep full logs in files; read and report exit codes, summaries, and relevant excerpts. Read more only to diagnose a failure or unresolved risk. Link README.md and CHANGELOG.md when changed or preparing a release. Suggest a commit message for code changes.
- At the end of each task that changes files, use the app's compact native change card if available, with total added/deleted line counts and per-file details on hover. Count only this task's changes against the starting working tree, not HEAD. Omit duplicate file lists or diff tables. If the card is unavailable, report only the totals as `+N / −M`.
- The lead runs routine builds, existing test commands, signature checks, and repeated verification directly. The lead works alone by default. Delegate only substantial independent work, and use at most one reviewer when a specific significant risk warrants independent review. Report delegated models and model changes; the lead verifies findings and integrates changes.
- Give subagents narrowly scoped context and deliverables. When delegation is warranted, use the lowest-cost model suitable for the task. After a lower-cost executor's first failed attempt, the lead diagnoses the cause before any retry. Keep architecture, concurrency, security, UX, and release decisions on the lead agent.
- Get agreement before removing functionality or changing dependency sources, including vendoring or adopting a fork.

## Verification

- Build the app only when the user explicitly requests a build or a release gate that includes it. Reviews, risk investigation, and runnable handover requirements do not independently authorize a build. Without authorization, use checks that do not build the app and report any remaining verification gap.
- Use GPT‑6.1 Terra for independent GUI runs requested by the user. Run a separate `.app` with a unique bundle ID and temporary `HOME` and `CFFIXED_USER_HOME`. Verify that preferences, profiles, vault files, SSH paths, and Keychain service/access-group identifiers cannot resolve to production data; environment variables and bundle ID alone do not guarantee isolation. Never read or modify production Keychain items during checks. Before interacting with the GUI, verify that the window belongs to the test process by matching its PID and executable path, and confirm a disposable test-profile marker is visible. After every relaunch, repeat these checks before resuming the run. If isolation cannot be verified, stop the GUI run and report the blocker. After quitting it with ⌘Q, explicitly relaunch the test copy with both variables set and verify the PID, executable path, and environment before resuming the run.
- For macOS GUI checks of an existing build, run `python3 -B Tests/Support/isolated_gui.py` outside the workspace sandbox through the approval flow. It launches a disposable copy of `dist/muty.app` with outbound networking blocked. Match the printed build, PID, bundle ID and executable path to the running app and verify its visible `LAB-` profile before input. Never open the copy by name or via Finder. After ⌘Q rerun the launcher and repeat verification with the fresh identifiers.
- Each new authorized build request starts one batch and advances the build number exactly once. Retries after failure and release gate reruns for that same build reuse its version and build number. A gate request validating the current build does not start another batch unless the user requests a new build.
- When this environment has already denied Swift/Clang cache access or reported `sandbox_apply: Operation not permitted`, request elevated execution outside the sandbox for `scripts/build-app.sh` from the first attempt of subsequent builds. Do not repeat the known-failing sandbox attempt. Otherwise, if either error first occurs, retry outside the sandbox. Follow the execution approval flow; this rule does not bypass permission checks. Preserve `VERSION` and the build number when retrying the same batch, then verify the app signature.

| Scope | Required checks |
| --- | --- |
| Docs and instructions | `git diff --check` and changed links. |
| App changes | Smallest existing check covering the change. Add tests only on request, when CI or the release gate requires them, or for a concrete regression or critical security or data loss risk. Run full suites on request, when CI or the gate requires them, or when targeted checks are insufficient. |
| SSH dependency changes | On an authorized build, use `lipo -archs` and `vtool -show-build` to verify that `muty`, libssh, and libcrypto are arm64 and target macOS 14.0. Use `otool -L` to verify that non-system libraries resolve inside `dist/muty.app` without Homebrew or build-directory paths. Verify the bundle with `codesign --verify --deep --strict dist/muty.app`. |
| Runnable app handover | With build authorization, run `scripts/build-app.sh` and `codesign --verify --deep --strict dist/muty.app`. Follow [versioning and retry rules](docs/release.md#versioning-and-build-batches). Honor explicit build deferrals; do not claim an unbuilt app is verified. |
| Release | Follow the [release runbook](docs/release.md). Run `bash scripts/check-release.sh` before publication. |

Reviews start with the diff and targeted searches. For review-only tasks, run tests on request or to resolve a concrete risk, subject to the build authorization rule above. Reuse passing checks for unchanged code and inputs. Diagnose failures and rerun affected checks after fixing the cause.

Wait for running commands or agents with bounded waits. Poll for a concrete decision or failure; avoid repeated unchanged status checks and duplicate instructions.

## Git

Prepare locally first. Commit, push, create tags, push tags, and publish releases each require explicit authorization. “Делай” authorizes local preparation. Release-readiness discussion grants no publication authorization. Name the feature and concrete change in the commit subject. For multiple changes, explain the main changes and reasons in the body.
