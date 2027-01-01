#!/usr/bin/env bash
# Tests scripts/channels.sh on a copy, with throwaway keys.
# shellcheck disable=SC2016 # $a and $c in single quotes belong to jq
set -euo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
mkdir -p -- "$tmp/repo/scripts" "$tmp/repo/release" "$tmp/keys"
cp -- "$repo/scripts/channels.sh" "$tmp/repo/scripts/"
tool="$tmp/repo/scripts/channels.sh"
file="$tmp/repo/release/channels.json"
feed=https://github.com/quiet-ghost/ghost-cast/releases/download/dev
off='{
  "stable": { "feed": "", "keys": [] },
  "dev": { "feed": "", "keys": [] }
}'

fail() {
    printf 'FAIL channels: %s\n' "$1" >&2
    exit 1
}

refuses() { # MESSAGE ARGUMENTS...: fails with the message and leaves the file alone
    local want=$1 before output
    shift
    before=$(cat -- "$file")
    if output=$("$tool" "$@" 2>&1); then fail "should have failed: $*"; fi
    [[ $output == *"$want"* ]] || fail "expected '$want', got '$output'"
    [[ $(cat -- "$file") == "$before" ]] || fail "a refusal changed channels.json"
    [[ $(printf '%s\n' "$file"*) == "$file" ]] || fail "a refusal left a temporary file"
    [[ -z ${hidden-} || $output != *"$hidden"* ]] || fail "the output shows a secret key"
}

keys="$tmp/keys"
for name in a b c; do
    minisign -G -W -p "$keys/$name.pub" -s "$keys/$name.key" >/dev/null
done
a=$(sed -n 2p "$keys/a.pub")
b=$(sed -n 2p "$keys/b.pub")
c=$(sed -n 2p "$keys/c.pub")

printf '%s\n' "$off" >"$file"
"$tool" check
refuses "no such file" set-dev "$keys/a.pub" "$keys/missing.pub"
refuses "are the same" set-dev "$keys/a.pub" "$keys/a.pub"
hidden=$(sed -n 2p "$keys/b.key")
refuses "SECRET key" set-dev "$keys/a.pub" "$keys/b.key"
sed '1s/.*/untrusted comment: x/' "$keys/b.key" >"$keys/disguised.pub"
refuses "SECRET key" set-dev "$keys/disguised.pub" "$keys/a.pub"
hidden=''
printf 'untrusted comment: x\nRW...\n' >"$keys/placeholder.pub"
refuses "not a minisign public key file" set-dev "$keys/placeholder.pub" "$keys/a.pub"
printf '%s\n' "$a" >"$keys/bare.pub"
refuses "not a minisign public key file" set-dev "$keys/bare.pub" "$keys/b.pub"

"$tool" set-dev "$keys/a.pub" "$keys/b.pub" >/dev/null
want="{
  \"stable\": { \"feed\": \"\", \"keys\": [] },
  \"dev\": { \"feed\": \"$feed\", \"keys\": [\"$a\", \"$b\"] }
}"
[[ $(cat -- "$file") == "$want" ]] || fail "set-dev wrote: $(cat -- "$file")"
"$tool" check
refuses "don't trust this main key" set-dev "$keys/c.pub" "$keys/a.pub"
"$tool" set-dev "$keys/b.pub" "$keys/c.pub" >/dev/null
[[ $(jq -c '.dev.keys' "$file") == "[\"$b\",\"$c\"]" ]] || fail "the rotation kept the wrong keys"

minisign -G -W -p "$keys/d.pub" -s "$keys/d.key" >/dev/null
minisign -G -W -p "$keys/e.pub" -s "$keys/e.key" >/dev/null
stable=$(jq -n -c --arg d "$(sed -n 2p "$keys/d.pub")" --arg e "$(sed -n 2p "$keys/e.pub")" \
    '{feed: "https://github.com/quiet-ghost/ghost-cast/releases/latest/download", keys: [$d, $e]}')
for count in 1 2; do
    printf '%s\n' "$want" |
        jq --argjson stable "$stable" --argjson n "$count" '.stable = ($stable | .keys |= .[:$n])' >"$file"
    "$tool" check
    before=$(jq -c .stable "$file")
    "$tool" set-dev "$keys/b.pub" "$keys/c.pub" >/dev/null
    [[ $(jq -c .stable "$file") == "$before" ]] || fail "set-dev changed stable"
done

bad() { # MESSAGE JQ_FILTER: a hand edit that check refuses
    printf '%s\n' "$want" | jq --arg a "$a" --arg c "$c" "$2" >"$file"
    refuses "$1" check
}
bad "dev feed must be" '.dev.feed = "https://github.com/quiet-ghost/ghost-cast/releases/download/dev/"'
bad "dev feed must be" '.dev.feed = ""'
bad "needs 2 keys" '.dev.keys = []'
bad "needs 2 keys" '.dev.keys = [$a]'
bad "needs 2 keys" '.dev.keys += [$c]'
bad "used twice" '.dev.keys = [$a, $a]'
bad "used twice" '.stable.keys = [$a]'
bad "not a minisign public key" '.dev.keys[1] = "RW..."'
bad "not a minisign public key" '.dev.keys[1] += "\n"'
bad "stable feed must be" '.stable = {feed: .dev.feed, keys: [$c]}'
bad "must hold only" '.beta = .dev'
bad "must hold only" '.dev.key = $a'
printf 'not json\n' >"$file"
refuses "must hold only" check
printf 'channel tests passed\n'
