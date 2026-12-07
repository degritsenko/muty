# muty workspace rules

- Work only in `degritsenko/muty` at `/Users/gritsenko/k8s/muty-public`. Check branch and status before editing, preserve unrelated changes, and use `slowhands/` for new branches. Reuse these instructions in the current chat until they change or you switch workspaces.
- Use disposable profiles, servers, and credentials for checks. Preserve user sessions, profiles, keys, the password vault, and Keychain items.
- Lead with the result or diff and relevant symbols. Keep full logs in files; read and report exit codes, summaries, and relevant excerpts. Read more only to diagnose a failure or unresolved risk. Link README.md and CHANGELOG.md when changed or preparing a release. Suggest a commit message for code changes.
- After each change, use the app's compact native change card with total added/deleted line counts and per-file details on hover. Scope it to that change. Omit a duplicate file list or diff table in the response.
- The lead runs routine builds, existing test commands, signature checks, and repeated verification directly. The lead works alone by default. Delegate only substantial independent work, and use at most one reviewer when a specific significant risk warrants independent review. Report delegated models and model changes; the lead verifies findings and integrates changes.
- Give subagents narrowly scoped context and deliverables. When delegation is warranted, use the lowest-cost model suitable for the task. Do not use Astra models. After a lower-cost executor's first failed attempt, the lead diagnoses the cause before any retry. Keep architecture, concurrency, security, UX, and release decisions on the lead agent.
- Get agreement before removing functionality or changing dependency sources, including vendoring or adopting a fork.

## Verification

| Scope | Required checks |
| --- | --- |
| Docs and instructions | `git diff --check` and changed links. |
| App changes | Smallest existing check covering the change. Add tests only on request, when CI or the release gate requires them, or for a concrete regression or critical security or data loss risk. Run full suites on request, when CI or the gate requires them, or when targeted checks are insufficient. |
| Runnable app handover | Build with `scripts/build-app.sh` and run `codesign --verify --deep --strict dist/muty.app` before handover. Reuse the same build number for retries and release gate runs in the same batch. Advance the build number in `VERSION` exactly once per batch. With `MUTY_RELEASE_VERSION` unset, increment it manually before building. With `MUTY_RELEASE_VERSION` set, the script increments it and writes `VERSION` after signature verification. Unset the variable for subsequent builds or release gate runs in the same batch. After a published release, advance the patch version by one for the next development build (for example, 0.9.4 → 0.9.5), unless the user specifies another version. Keep that version throughout development until its release. Continue incrementing the build number once per batch as described above. Honor explicit build deferrals. |
| Release | Follow the [release runbook](docs/release.md). Run `bash scripts/check-release.sh` before publication. |

Reviews start with the diff and targeted searches. For review-only tasks, build or test on request or to resolve a concrete risk. Reuse passing checks for unchanged code and inputs. Diagnose failures and rerun affected checks after fixing the cause.

Wait for running commands or agents with bounded waits. Poll for a concrete decision or failure; avoid repeated unchanged status checks and duplicate instructions.

## Git

Prepare locally first. Commit, push, create tags, push tags, and publish releases each require explicit authorization. “Делай” authorizes local preparation. Release-readiness discussion grants no publication authorization. Name the feature and concrete change in the commit subject. For multiple changes, explain the main changes and reasons in the body.
