#!/usr/bin/env bash
# Run every check. Stops at the first failure.
set -euo pipefail
unset CDPATH

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P)"
cd -- "$root"

die() {
    printf 'check: %s\n' "$1" >&2
    exit 1
}

step() {
    printf '== %s\n' "$1"
}

step 'private folders stay out of git'
git check-ignore -q --no-index docs/probe || die "docs/ is not ignored by git"
git check-ignore -q --no-index benchmarks/results/probe || die "benchmarks/results/ is not ignored by git"
private="$(git ls-files --cached --others --exclude-standard -- docs reports research_notes)"
if [[ -n $private ]]; then
    printf '%s\n' "$private" >&2
    die "private files are tracked or not ignored"
fi

shopt -s nullglob
scripts=(scripts/*.sh packaging/linux/*.sh tests/*.sh)

step 'shell syntax'
for script in "${scripts[@]}"; do
    bash -n "$script"
done

step 'shellcheck'
if command -v shellcheck >/dev/null; then
    shellcheck "${scripts[@]}"
elif [[ ${CI-} == true ]]; then
    die "shellcheck is missing"
else
    printf 'skipped: shellcheck is not installed\n'
fi

step 'actionlint'
if command -v actionlint >/dev/null; then
    actionlint
else
    printf 'skipped: actionlint is not installed\n'
fi

step 'blood toolchain pin'
scripts/toolchain.sh check
pin="$(scripts/toolchain.sh version)"
[[ "$(blood --version)" == "blood $pin "* ]] ||
    die "blood --version is not $pin: the checks would run on another compiler than the pinned one"
bash tests/toolchain.sh

step 'pr check tests'
if command -v python3 >/dev/null; then
    python3 -I -B tests/check-pr.py
elif [[ ${CI-} == true ]]; then
    die "python3 is missing"
else
    printf 'skipped: python3 is not installed\n'
fi

step 'release channels'
scripts/channels.sh check
bash tests/channels.sh

step 'blood check'
blood check
step 'blood lint'
blood lint
step 'blood test'
blood test

step 'benchmark tool'
# Its own package, so it stays out of the app. It has no pin of its own to drift.
(cd -- benchmarks && export BLOOD_TOOLCHAIN="$pin" && blood check && blood lint && blood test)
BLOOD_TOOLCHAIN="$pin" bash tests/bench.sh

step 'update tests'
bash tests/update.sh
