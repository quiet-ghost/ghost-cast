# Contributing

Ghost Cast is pre-alpha and small. Focused changes are easiest to review.

## Before you start

- Search open and closed [issues](https://github.com/quiet-ghost/ghost-cast/issues?q=is%3Aissue)
  and [pull requests](https://github.com/quiet-ghost/ghost-cast/pulls?q=is%3Apr).
- If work already matches yours, build on it, or link it and explain the
  difference. Don't duplicate it.
- For larger features, open or comment on an issue first. Small docs fixes can go
  straight to a pull request.
- Use GitHub issues. Linear is for maintainers, and you never need an account.

## Set up

Install the Blood toolchain as described in [Run locally](README.md#run-locally).
The full check also needs `jq`, `minisign`, `curl`, `flock`, and Python 3.
`shellcheck`, `actionlint` and `ffmpeg` are optional locally.

```sh
scripts/check.sh
```

## Update Blood

```sh
scripts/toolchain.sh bump X.Y.Z
```

This checks the official release checksum, then updates `package.blood` and CI's
checksum together. It never picks a version for you. Then:

1. Run `blood toolchain install X.Y.Z`. Read `UPGRADE.md` from every
   [release](https://github.com/anomalyco/blood/releases) after OLD, up to X.Y.Z.
2. Preview code changes with `blood rewrite --to X.Y.Z --from OLD`. To write them,
   commit the bump and add `--apply`, or add `--apply --allow-dirty`.
3. Run `scripts/check.sh`.

Keep a bump in its own pull request.

## Pull requests

Keep each pull request to one logical change and target `master`.

Titles use `type(scope): summary`. The scope is optional, and `!` may go before
the colon. Types are `feat`, `fix`, `perf`, `refactor`, `docs`, `test`, `build`,
`ci`, `chore`, `style`, and `revert`.

```text
fix(updater): keep the old version when a download fails
docs: explain how to uninstall
feat!: change the settings file format
```

Fill in the template:

- **Issue.** `feat`, `fix`, `perf`, and `refactor` need an issue (`#123`, or
  `DEV-123` for maintainers) or a reason, such as `Issue: none, typo in a log line`.
- **Closing words.** Use `Closes #123` only if the pull request finishes the whole
  issue. Otherwise use `Refs #123` or `Part of #123`.
- **Related PRs.** The same four types need links, or `none` after you search.
- **Testing.** Every pull request needs it. List what you ran and what happened.
  Say what you did not test, and why.
- **Evidence.** Add screenshots or a recording for UI changes. For performance
  changes, give before and after numbers and the hardware. For recording, use the
  [benchmark tool](benchmarks/README.md).

## What `Check` does

`Check` must pass before a merge. It runs the code checks and checks the form of
the title and description. It reruns when you edit either one.

It checks form only. Reviewers still judge scope, duplicate work, whether test
results hold up, and whether screenshots are needed.

To try the form check locally, write your description to `pr.md`:

```sh
scripts/check-pr.py --title "fix: ..." --body-file pr.md
gh pr create --base master --title "fix: ..." --body-file pr.md
```

## OBS and licensing

Ghost Cast is an independent implementation. You may study OBS behavior, docs,
protocols, and source. Don't copy or translate OBS code, or bundle its assets.

Contributions are under the repository's [MIT License](LICENSE). The logo and app
icon are not covered by it.

## Security

Never post stream keys, tokens, passwords, or private paths in issues, pull
requests, logs, or screenshots.
