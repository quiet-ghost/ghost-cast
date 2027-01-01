#!/usr/bin/env bash
# Print, check or bump the pinned Blood toolchain.
set -euo pipefail
unset CDPATH
export LC_ALL=C

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P)"
package="$root/package.blood"
sums="$root/.github/actions/setup-blood/blood.sha256"
releases=https://github.com/anomalyco/blood/releases/download
target=linux-x86_64
num='(0|[1-9][0-9]{0,8})'
version_form="^$num\\.$num\\.$num\$"
pin_form="^    toolchain: \"($num\\.$num\\.$num)\"\$"
sum_form="^([0-9a-f]{64})  (blood-($num\\.$num\\.$num)-$target\\.tar\\.gz)\$"

die() {
    printf 'toolchain: %s\n' "$1" >&2
    exit 1
}

usage() {
    printf 'usage: toolchain.sh version | check | bump X.Y.Z\n' >&2
    exit 2
}

# Sets pin.
read_pin() {
    local lines
    mapfile -t lines < <(grep -E '^[[:space:]]*toolchain[[:space:]]*:' -- "$package")
    [[ ${#lines[@]} == 1 && ${lines[0]} =~ $pin_form ]] ||
        die "$package needs exactly one line like: '    toolchain: \"X.Y.Z\"'"
    pin="${BASH_REMATCH[1]}"
}

# Sets sum_hash, sum_archive and sum_version. Fails if the file is not one good line.
read_sum() {
    local lines
    [[ -f $sums ]] || return 1
    mapfile -t lines <"$sums"
    [[ ${#lines[@]} == 1 && ${lines[0]} =~ $sum_form ]] || return 1
    sum_hash="${BASH_REMATCH[1]}"
    sum_archive="${BASH_REMATCH[2]}"
    sum_version="${BASH_REMATCH[3]}"
    # The size also catches a missing newline and stray bytes that mapfile drops.
    [[ $(stat -c %s -- "$sums") == $((${#lines[0]} + 1)) ]]
}

# Is version $1 older than version $2?
older() {
    local a b i
    IFS=. read -r -a a <<<"$1"
    IFS=. read -r -a b <<<"$2"
    for i in 0 1 2; do
        if ((a[i] != b[i])); then
            ((a[i] < b[i]))
            return
        fi
    done
    return 1
}

fetch() {
    curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' -- "$1"
}

check() {
    local fix
    read_pin
    read_sum ||
        die "$sums is missing or malformed, but $package pins $pin. Run: scripts/toolchain.sh bump $pin"
    if [[ $sum_version != "$pin" ]]; then
        # A bump stopped halfway leaves the newer version in one file only.
        fix="$pin"
        if older "$pin" "$sum_version"; then
            fix="$sum_version"
        fi
        die "$package pins $pin but $sums names $sum_version. Run: scripts/toolchain.sh bump $fix"
    fi
    printf 'Blood %s is pinned for %s\n' "$pin" "$target"
}

tmp_package=''
tmp_sums=''
tmp_old=''

cleanup() {
    rm -f -- "$tmp_package" "$tmp_sums" "$tmp_old"
}

bump() {
    local new="$1" archive listing matches hash actual had_sums=0

    [[ $new =~ $version_form ]] || die "not a version: $new (use X.Y.Z, no leading zeros)"
    read_pin
    ! older "$new" "$pin" ||
        die "$new is older than the pinned $pin. To go back, revert the commit that raised the pin."

    archive="blood-$new-$target.tar.gz"
    listing="$(fetch "$releases/v$new/SHA256SUMS.txt")" || die "could not fetch SHA256SUMS.txt for $new"
    mapfile -t matches < <(grep -E -x -e "[0-9a-f]{64}  ${archive//./\\.}" <<<"$listing")
    [[ ${#matches[@]} == 1 ]] || die "SHA256SUMS.txt for $new needs exactly one line for $archive"
    hash="${matches[0]%% *}"

    if read_sum && [[ $sum_archive == "$archive" ]]; then
        [[ $sum_hash == "$hash" ]] ||
            die "the release file $archive changed after it was pinned"
        if [[ $pin == "$new" ]]; then
            printf 'Blood %s is already pinned\n' "$new"
            return
        fi
    fi

    actual="$(fetch "$releases/v$new/$archive" | sha256sum)" || die "could not download $archive"
    [[ ${actual%% *} == "$hash" ]] || die "$archive does not match SHA256SUMS.txt"

    # Temp files sit next to their targets, so each rename is atomic.
    trap cleanup EXIT
    tmp_sums="$(mktemp "$sums.XXXXXX")"
    tmp_package="$(mktemp "$package.XXXXXX")"
    printf '%s  %s\n' "$hash" "$archive" >"$tmp_sums"
    sed -E "s/^(    toolchain: )\"[^\"]*\"\$/\\1\"$new\"/" "$package" >"$tmp_package"
    chmod --reference="$package" -- "$tmp_package"
    if [[ -f $sums ]]; then
        had_sums=1
        chmod --reference="$sums" -- "$tmp_sums"
        tmp_old="$(mktemp "$sums.XXXXXX")"
        cp -p -- "$sums" "$tmp_old"
    else
        chmod 0644 -- "$tmp_sums"
    fi

    mv -f -T -- "$tmp_sums" "$sums"
    if ! mv -f -T -- "$tmp_package" "$package"; then
        if [[ $had_sums == 1 ]]; then
            mv -f -T -- "$tmp_old" "$sums"
        else
            rm -f -- "$sums"
        fi
        die "could not write $package"
    fi

    printf 'Blood pin: %s -> %s\n' "$pin" "$new"
    printf 'Next:\n'
    printf '  1. blood toolchain install %s, then read the upgrade notes of each release after %s\n' "$new" "$pin"
    printf '  2. blood rewrite --to %s --from %s (a preview; --apply --allow-dirty writes)\n' "$new" "$pin"
    printf '  3. scripts/check.sh\n'
}

case "${1-}" in
    version)
        [[ $# == 1 ]] || usage
        read_pin
        printf '%s\n' "$pin"
        ;;
    check)
        [[ $# == 1 ]] || usage
        check
        ;;
    bump)
        [[ $# == 2 ]] || usage
        bump "$2"
        ;;
    *) usage ;;
esac
