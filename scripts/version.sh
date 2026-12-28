#!/usr/bin/env bash
# Print or validate a release version.
set -euo pipefail
unset CDPATH

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P)"
num='(0|[1-9][0-9]{0,8})'
stable_form="^$num\\.$num\\.$num\$"
dev_form='^0\.0\.0-dev\.[1-9][0-9]{0,8}$'

die() {
    printf 'version: %s\n' "$1" >&2
    exit 1
}

usage() {
    printf 'usage: version.sh dev | stable X.Y.Z | channel VERSION\n' >&2
    exit 2
}

is_stable() {
    [[ $1 =~ $stable_form && $1 != 0.0.0 ]]
}

case "${1-}" in
    dev)
        [[ $# == 1 ]] || usage
        git -C "$root" rev-parse --verify --quiet HEAD >/dev/null ||
            die "no commits yet. Commit first: the dev version counts commits."
        # A shallow clone counts too few commits and gives an old version.
        [[ $(git -C "$root" rev-parse --is-shallow-repository) == false ]] ||
            die "this clone is shallow. Fetch the full history first."
        count="$(git -C "$root" rev-list --count --first-parent HEAD)"
        version="0.0.0-dev.$count"
        [[ $version =~ $dev_form ]] || die "commit count $count does not fit a dev version"
        printf '%s\n' "$version"
        ;;
    stable)
        [[ $# == 2 ]] || usage
        is_stable "$2" || die "not a stable version: $2 (use X.Y.Z, no leading zeros, not 0.0.0)"
        printf '%s\n' "$2"
        ;;
    channel)
        [[ $# == 2 ]] || usage
        if is_stable "$2"; then
            printf 'stable\n'
        elif [[ $2 =~ $dev_form ]]; then
            printf 'dev\n'
        else
            die "not a release version: $2"
        fi
        ;;
    *) usage ;;
esac
