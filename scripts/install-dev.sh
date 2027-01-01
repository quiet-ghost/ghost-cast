#!/usr/bin/env bash
# Download the published dev build, check its signature and install it.
# Trusts only the feed and public keys in this checkout.
set -euo pipefail
unset CDPATH

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P)"
channels="$root/release/channels.json"
manifest=ghost-cast-dev-linux-x86_64.json

die() {
    printf 'install-dev: %s\n' "$1" >&2
    exit 1
}

prefix=()
if [[ $# == 2 && $1 == --prefix && -n $2 ]]; then
    prefix=(--prefix "$2")
elif [[ $# != 0 ]]; then
    printf 'usage: install-dev.sh [--prefix DIR]\n' >&2
    exit 2
fi
for tool in curl jq minisign; do
    command -v "$tool" >/dev/null || die "$tool is not installed"
done

feed="$(jq -r '.dev.feed' "$channels")"
keys="$(jq -r '.dev.keys[]' "$channels")"
[[ -n $feed && -n $keys ]] || die "there is no public dev build yet"
# Only the tests use a file:// feed.
proto='=https'
[[ $feed != file://* ]] || proto='=file'

tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT

get() { # NAME MAX_BYTES
    curl --disable --fail --silent --show-error --location --proto "$proto" --proto-redir "$proto" \
        --tlsv1.2 --connect-timeout 10 --max-time 900 --max-filesize "$2" \
        --output "$tmp/$1" -- "$feed/$1" || die "cannot download $1"
}

get "$manifest" 65536
get "$manifest.minisig" 4096
trusted=''
while IFS= read -r key; do
    if minisign -V -q -H -P "$key" -m "$tmp/$manifest" -x "$tmp/$manifest.minisig" >/dev/null 2>&1; then
        trusted="$key"
        break
    fi
done <<<"$keys"
[[ -n $trusted ]] || die "the signature does not match any dev public key"

# The name is a path below, so it must be exact even in a signed manifest.
archive="$(jq -r '.artifact' "$tmp/$manifest")"
[[ $archive =~ ^ghost-cast-dev-0\.0\.0-dev\.[1-9][0-9]{0,8}-linux-x86_64\.tar\.gz$ ]] ||
    die "the manifest names an unexpected archive"
get "$archive" 1073741824
"$root/packaging/linux/install.sh" --package "$tmp/$archive" --manifest "$tmp/$manifest" \
    --key "$trusted" "${prefix[@]}"
