#!/usr/bin/env bash
# Check release/channels.json, or put the dev public keys in it.
set -euo pipefail
unset CDPATH

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P)"
channels="$root/release/channels.json"
# The feeds scripts/publish.sh uploads to. A wrong one would be built into the app.
releases=https://github.com/quiet-ghost/ghost-cast/releases
dev_feed="$releases/download/dev"
stable_feed="$releases/latest/download"
key_form='^RW[QRST][A-Za-z0-9+/]{53}$'

die() {
    printf 'channels: %s\n' "$1" >&2
    exit 1
}

usage() {
    printf 'usage: channels.sh check | set-dev MAIN.pub SPARE.pub\n' >&2
    exit 2
}

check() { # FILE
    local channel feed count want
    jq -e '
        type == "object" and keys == ["dev", "stable"]
        and all(.[]; type == "object" and keys == ["feed", "keys"]
            and (.feed | type == "string")
            and (.keys | type == "array" and all(type == "string")))
    ' "$1" >/dev/null 2>&1 || die "channels.json must hold only dev and stable, each with a feed and keys"
    jq -e --arg form "$key_form" '
        [.[].keys[]] | all((contains("\n") | not) and test($form)) and length == (unique | length)
    ' "$1" >/dev/null || die "a key is not a minisign public key, or is used twice"
    for channel in dev stable; do
        feed="$(jq -r --arg c "$channel" '.[$c].feed' "$1")"
        count="$(jq -r --arg c "$channel" '.[$c].keys | length' "$1")"
        [[ -n $feed || $count != 0 ]] || continue
        want="$dev_feed"
        [[ $channel == dev ]] || want="$stable_feed"
        [[ $feed == "$want" ]] || die "the $channel feed must be $want"
        [[ $count == 2 || ($channel == stable && $count == 1) ]] ||
            die "$channel needs 2 keys, the main one and a spare"
    done
}

# Prints the key in a .pub file. Never prints anything from a file it refuses.
public_key() { # FILE
    local -a lines=()
    [[ -f $1 ]] || die "no such file: $1"
    mapfile -t -n 4 lines < <(head -c 1024 -- "$1" | tr -d '\0\r')
    if [[ ${lines[0]-} == *'secret key'* || ${lines[1]-} =~ ^RW.{150} ]]; then
        die "$1 is a SECRET key. Use the .pub file, and keep this one out of the checkout"
    fi
    [[ ${#lines[@]} == 2 && ${lines[0]} == 'untrusted comment: '* && ${lines[1]} =~ $key_form ]] ||
        die "$1 is not a minisign public key file"
    printf '%s\n' "${lines[1]}"
}

set_dev() { # MAIN.pub SPARE.pub
    local main spare temp
    main="$(public_key "$1")"
    spare="$(public_key "$2")"
    [[ $main != "$spare" ]] || die "the main key and the spare are the same"
    check "$channels"
    # Installed copies trust only the keys they were built with.
    jq -e --arg main "$main" '.dev.keys | length == 0 or index([$main]) != null' "$channels" >/dev/null ||
        die "installed copies don't trust this main key. Use the current spare as the main key"

    temp="$(mktemp "$channels.XXXXXX")"
    # shellcheck disable=SC2064 # the path is known now
    trap "rm -f -- $(printf '%q' "$temp")" EXIT
    jq -r --arg feed "$dev_feed" --arg main "$main" --arg spare "$spare" '
        def row: "{ \"feed\": \(.feed | tojson), \"keys\": [\(.keys | map(tojson) | join(", "))] }";
        .dev = {feed: $feed, keys: [$main, $spare]}
        | "{\n  \"stable\": \(.stable | row),\n  \"dev\": \(.dev | row)\n}"
    ' "$channels" >"$temp"
    check "$temp"
    chmod 0644 -- "$temp"
    mv -f -- "$temp" "$channels"
    printf 'dev feed   %s\nmain key   %s\nspare key  %s\n' "$dev_feed" "$main" "$spare"
}

case "${1-}" in
    check)
        [[ $# == 1 ]] || usage
        check "$channels"
        ;;
    set-dev)
        [[ $# == 3 ]] || usage
        set_dev "$2" "$3"
        ;;
    *) usage ;;
esac
