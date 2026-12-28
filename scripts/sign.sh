#!/usr/bin/env bash
# Sign a manifest and check the signature against the channel's public keys.
set -euo pipefail
unset CDPATH

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P)"

die() {
    printf 'sign: %s\n' "$1" >&2
    exit 1
}

usage() {
    printf 'usage: sign.sh --manifest M --secret-key FILE [--channels FILE]\n' >&2
    exit 2
}

manifest=''
secret=''
channels="$root/release/channels.json"
while [[ $# -gt 0 ]]; do
    [[ $# -ge 2 ]] || usage
    case "$1" in
        --manifest) manifest="$2" ;;
        --secret-key) secret="$2" ;;
        --channels) channels="$2" ;;
        *) usage ;;
    esac
    shift 2
done
[[ -n $manifest && -n $secret ]] || usage
[[ -f $manifest ]] || die "manifest not found: $manifest"
[[ -f $secret ]] || die "secret key file not found"
[[ -f $channels ]] || die "channels file not found: $channels"

channel="$(jq -er '.channel | select(. == "stable" or . == "dev")' "$manifest")" ||
    die "the manifest has no release channel"
keys="$(jq -r --arg c "$channel" '.[$c].keys[]?' "$channels")"
[[ -n $keys ]] || die "no public keys for $channel in $channels"

signature="$manifest.minisig"
rm -f -- "$signature"
trap 'rm -f -- "$signature"' EXIT

# The password goes through stdin so it never shows in a process list.
if [[ -n ${MINISIGN_PASSWORD+set} ]]; then
    printf '%s\n' "$MINISIGN_PASSWORD" |
        minisign -S -H -s "$secret" -m "$manifest" -x "$signature" >&2
else
    minisign -S -H -s "$secret" -m "$manifest" -x "$signature" >&2
fi

while IFS= read -r key; do
    if minisign -V -q -H -P "$key" -m "$manifest" -x "$signature" >/dev/null 2>&1; then
        trap - EXIT
        printf '%s\n' "$signature"
        exit 0
    fi
done <<<"$keys"
die "the secret key matches no $channel public key; signature removed"
