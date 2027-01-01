# Ghost Cast

Ghost Cast is an MIT-licensed streaming and recording studio written in Blood.
The logo and app icon are reserved; `LICENSE` sets the scope.
Linux first, Windows next. The current app is a CLI for testing installation and
updates. Don't describe capture, recording, or streaming as shipped until they work.

## Pick up work

- Use the [Ghost Cast Linear project](https://linear.app/quietghost-dev/project/ghost-cast-682e4d6c5aab).
  Read the issue, acceptance criteria, and blockers first. Reuse existing issues.
  If Linear is unavailable, say so rather than inventing IDs or status changes.
- Before coding, and again before opening a PR, recheck the issue's scope and
  acceptance criteria. Then search open and closed GitHub issues and PRs with
  `gh issue list --state all --search "..."` and
  `gh pr list --state all --search "..."`. Link matches and explain how this work
  differs. If it duplicates one, stop and say so.
- Keep Linear current. Set In Progress before coding and post brief progress. At
  handoff, record actual check results and what remains. Keep private paths,
  machine details, and secrets out of Linear and public text.
- For implementation work, use one short-lived branch per issue in its own Git
  worktree under `~/dev/worktrees/`, based on up-to-date `master`. Example:
  `~/dev/worktrees/ghost-cast-DEV-123-linux-capture`. Reuse the assigned worktree
  if one exists. Check `git worktree list` and `git status` first. Keep the
  primary checkout on `master` and clean.
- Target `master` with PRs. `dev` is a distribution channel, **not** a branch.
  Never rewrite `master`: dev versions count first-parent commits.
- Reference the issue in the PR. Report checks, skips, and remaining blockers.
  Mark work Done only after merge, with its acceptance criteria met. Don't commit,
  push, open PRs, merge, or publish unless requested.

## Pull requests

- Follow [CONTRIBUTING.md](CONTRIBUTING.md) and the PR template. Keep one logical
  change per PR. Run `scripts/check-pr.py` before opening it, and report only
  checks you actually ran.
- Use closing words only when the PR finishes the whole issue. A branch name or
  title holding the ID also links it in Linear, so check the issue's status after
  merging partial work.
- After merge, check the PR state and merge commit to confirm the change is on
  `origin/master`. `git branch --merged` misses squash merges.
- Then confirm your worktree has no uncommitted or unpushed work, and clean up only
  what you created: `git worktree remove`, `git branch -d`, then the branch on
  origin. In that order, `-d` can check a squash-merged branch against its upstream.
- Never force cleanup. If a normal removal is refused, leave it and report why.

## Blood and architecture

- Use the toolchain pinned in `package.blood`. To change it, run
  `scripts/toolchain.sh bump X.Y.Z`, only to a version the owner named. Never edit
  the pins by hand. Use `blood guide` for the installed version's syntax.
- Follow `namespace ghost_cast` in `src/`. Default to `priv`. Declare dependencies
  with `needs` and recoverable errors with `fails`. Add sibling `*_tests.blood`
  files for behavior changes, including failure cases.
- Keep scene logic, timing, audio mixing, and output policy independent of the
  UI and operating system. Put device, GPU, and OS calls behind narrow services
  with platform-specific layers. See `Tools` and `Tools.Linux` in `src/tools.blood`.
- Keep blocking I/O off media callbacks. Bound queues and make dropped frames
  observable. Measure frame pacing and A/V drift on real hardware before claiming
  performance gains.
- Implement OBS compatibility independently. Study behavior, docs, protocols,
  and source for understanding. Don't copy or translate OBS code, bundle its
  assets, or depend on libobs. Review third-party licenses before shipping.

## Verify changes

Run from the repository root:

```sh
blood test          # iterate on Blood changes
blood run           # smoke-test the local CLI
scripts/check.sh    # full checks before handing off code
```

The full check runs the toolchain pin check, Blood check, lint, tests, the PR
check tests, the same checks for the `benchmarks/` package with `tests/bench.sh`
(its clip tests need `ffmpeg`), and `tests/update.sh`, which builds and exercises
both Linux packages. Report skipped tools separately from passes. For docs-only changes,
verify the referenced files, links, and commands instead.

## Packaging and privacy

- Follow the [release guide](release/README.md). Keep stable and dev installs,
  settings, and signing keys separate. Stable releases require explicit approval.
- Keep `src/build.blood` local and updates disabled in the checkout.
  `scripts/package.sh` injects release values into a temporary copy. Only public
  feed URLs and public keys belong in `release/channels.json`.
- Verify signed manifests and archive integrity before installing. Stage updates
  for the next launch, preserve rollback, and never interrupt a broadcast.
  Use temporary prefixes, test feeds, and throwaway keys for tests.
- `docs/` is private, ignored, and absent from fresh clones. Never force-add it,
  link it from public files, or include it in packages. Keep logs, recordings,
  user configs, credentials, and signing secrets out of Git and public reports.
- Test locally. Access another machine only with explicit permission. Read-only
  inspection must not change files or running applications.
