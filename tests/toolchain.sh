#!/usr/bin/env bash
# Offline test of scripts/toolchain.sh on a throwaway tree, with a fake curl.
set -euo pipefail
unset CDPATH
export LC_ALL=C
umask 022

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P)
tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
export FAKE="$tmp"
tree="$tmp/a tree" # The space checks quoting.
pkg="$tree/package.blood"
sums="$tree/.github/actions/setup-blood/blood.sha256"
status=0
passed=0

fail() {
    printf 'FAIL case %s: %s\n' "$((passed + 1))" "$1" >&2
    cat -- "$tmp/out" "$tmp/err" >&2 2>/dev/null || true
    exit 1
}
pass() {
    passed=$((passed + 1))
    printf 'ok %s %s\n' "$passed" "$1"
}

mkdir -- "$tmp/bin" "$tmp/bad-mv"
cat >"$tmp/bin/curl" <<'EOF'
#!/usr/bin/env bash
url=${*: -1}
args=" $* "
bad() { printf '%s\n' "$args" >>"$FAKE/misuse"; exit 99; }
for want in --fail --silent --show-error --location '--proto =https' '--proto-redir =https' "-- $url"; do
    [[ $args == *" $want "* ]] || bad
done
[[ $args != *' --output '* && $args != *' -o '* ]] || bad
form='^https://github\.com/anomalyco/blood/releases/download/v([0-9.]+)/(SHA256SUMS\.txt|blood-([0-9.]+)-linux-x86_64\.tar\.gz)$'
[[ $url =~ $form ]] || bad
[[ -z ${BASH_REMATCH[3]} || ${BASH_REMATCH[3]} == "${BASH_REMATCH[1]}" ]] || bad
printf '%s\n' "$url" >>"$FAKE/curl.log"
file="$FAKE/releases/v${BASH_REMATCH[1]}/${BASH_REMATCH[2]}"
[[ -f $file ]] || exit 22
cat -- "$file"
[[ ! -e $file.cut ]] || exit 18 # All the bytes, then a failure.
EOF
cat >"$tmp/bin/blood" <<'EOF'
#!/bin/sh
touch "$FAKE/misuse"
exit 99
EOF
cat >"$tmp/bad-mv/mv" <<EOF
#!/usr/bin/env bash
if [[ \${*: -1} == */package.blood ]]; then touch "\$FAKE/mv-failed"; exit 1; fi
exec $(printf '%q' "$(command -v mv)") "\$@"
EOF
chmod 0755 "$tmp/bin/curl" "$tmp/bin/blood" "$tmp/bad-mv/mv"

archive() { printf 'blood-%s-linux-x86_64.tar.gz' "$1"; }
sum_line() { # VERSION: the line for the archive as first published
    local hash
    hash=$(printf 'pretend Blood %s\n' "$1" | sha256sum)
    printf '%s  %s\n' "${hash%% *}" "$(archive "$1")"
}
publish() { # VERSION
    local dir="$tmp/releases/v$1"
    rm -rf -- "$dir"
    mkdir -p -- "$dir"
    printf 'pretend Blood %s\n' "$1" >"$dir/$(archive "$1")"
    printf '%064d  blood-%s-linux-aarch64.tar.gz\n' 0 "$1" >"$dir/SHA256SUMS.txt"
    sum_line "$1" >>"$dir/SHA256SUMS.txt"
}
package() {
    printf 'Package {\n    name: "ghost_cast"\n    version: "0.0.0"\n    entry: "ghost_cast.main"\n'
    printf '    toolchain: "%s"\n    caps: [.Fs, .Process, .Env, .Stdio]\n}\n' "$1"
}
reset() { # VERSION: a fresh tree pinned to it
    rm -rf -- "$tree"
    mkdir -p -- "$tree/scripts" "${sums%/*}"
    cp -- "$repo/scripts/toolchain.sh" "$tree/scripts/"
    package "$1" >"$pkg"
    sum_line "$1" >"$sums"
    chmod 0640 "$pkg"
    chmod 0604 "$sums"
}
run() {
    status=0
    : >"$tmp/curl.log"
    (cd -- "$tmp" && PATH="$tmp/bin:$PATH" "$tree/scripts/toolchain.sh" "$@") \
        >"$tmp/out" 2>"$tmp/err" </dev/null || status=$?
    [[ ! -e $tmp/misuse ]] || fail "blood was run, or curl was called wrongly"
}
exits() { [[ $status == "$1" ]] || fail "$2: exit $status, not $1"; }
has() { grep -q -F -- "$1" "$tmp/out" "$tmp/err" || fail "no '$1' in the output"; }
# Names, modes and contents, so a leftover temp file shows too.
state() { (cd -- "$tree" && find . ! -type d -printf '%m %p\n' -exec sha256sum {} \; | sort); }
refused() { # STATUS ARGS...: the command fails and changes nothing
    local want=$1 before
    shift
    before=$(state)
    run "$@"
    exits "$want" "$*"
    [[ $(state) == "$before" ]] || fail "$* changed the tree"
}
bumped() { # VERSION [MODE]: both pins name it; nothing else changed
    cmp -s -- "$pkg" <(package "$1") || fail "wrong package.blood"
    cmp -s -- "$sums" <(sum_line "$1") || fail "wrong blood.sha256"
    [[ $(stat -c %a -- "$pkg" "$sums") == $'640\n'"${2:-604}" ]] || fail "file modes changed"
    [[ $(find "$tree" ! -type d | wc -l) == 3 ]] || fail "temp files were left"
    run check
    exits 0 "check after bump"
}

for v in 0.0.9 0.0.10 0.0.29 0.0.30; do publish "$v"; done

reset 0.0.29
run version
exits 0 version
cmp -s -- "$tmp/out" <(echo 0.0.29) || fail "wrong version output"
refused 0 check
has 'Blood 0.0.29 is pinned for linux-x86_64'
pass "version and check read good pins"

for broken in mismatch missing malformed two-lines; do
    reset 0.0.29
    case $broken in
        mismatch) sum_line 0.0.30 >"$sums" ;;
        missing) rm -- "$sums" ;;
        malformed) echo 'not a checksum' >"$sums" ;;
        two-lines) sum_line 0.0.29 >>"$sums" ;;
    esac
    refused 1 check
    has 'toolchain: '
    has 'blood.sha256'
    has 'scripts/toolchain.sh bump'
done
pass "check rejects a bad or mismatched sum file"

for edit in '/toolchain:/d' '/toolchain:/p' 's/0\.0\.29/0.0/'; do
    reset 0.0.29
    sed -i "$edit" "$pkg"
    refused 1 version
    refused 1 check
    has 'toolchain: '
done
pass "a missing, repeated or malformed toolchain line is rejected"

reset 0.0.29
run bump 0.0.30
exits 0 bump
has 0.0.29
has 0.0.30
has scripts/check.sh
bumped 0.0.30
pass "bump updates both pins and nothing else"

reset 0.0.9
run bump 0.0.10
exits 0 "bump 0.0.9 to 0.0.10"
bumped 0.0.10
refused 1 bump 0.0.9
[[ ! -s $tmp/curl.log ]] || fail "a downgrade called curl"
pass "versions compare as numbers and never go back"

reset 0.0.29
for bad in '' latest v0.0.30 0.0 0.0.030 '0.0.30 ' 0.0.30-dev.1 ../0.0.30 $'0.0.30\n' $'0.0.30\n0.0.31'; do
    refused 1 bump "$bad"
    [[ ! -s $tmp/curl.log ]] || fail "curl was called for '$bad'"
done
pass "bad versions are refused before any download"

for broken in no-sums unlisted duplicate bad-hash no-archive cut-archive wrong-archive; do
    reset 0.0.29
    publish 0.0.30
    dir="$tmp/releases/v0.0.30"
    file="$dir/$(archive 0.0.30)"
    case $broken in
        no-sums) rm -- "$dir/SHA256SUMS.txt" ;;
        unlisted) sed -i '/x86_64/d' "$dir/SHA256SUMS.txt" ;;
        duplicate) sum_line 0.0.30 >>"$dir/SHA256SUMS.txt" ;;
        bad-hash) sed -i '/x86_64/s/^./z/' "$dir/SHA256SUMS.txt" ;;
        no-archive) rm -- "$file" ;;
        cut-archive) touch "$file.cut" ;;
        wrong-archive) echo tampered >>"$file" ;;
    esac
    refused 1 bump 0.0.30
    has 'toolchain: '
done
publish 0.0.30
pass "a bad release or download leaves both pins alone"

reset 0.0.29
refused 0 bump 0.0.29
has 'Blood 0.0.29 is already pinned'
! grep -q '\.tar\.gz$' "$tmp/curl.log" || fail "the archive was downloaded again"
printf '%064d  %s\n' 1 "$(archive 0.0.29)" >"$sums"
refused 1 bump 0.0.29
pass "a re-bump is a no-op unless the published hash changed"

reset 0.0.29
sum_line 0.0.30 >"$sums"
refused 1 check
run bump 0.0.30
exits 0 "repair"
bumped 0.0.30
pass "an interrupted bump is caught and repaired"

for broken in missing malformed; do
    reset 0.0.29
    mode=604
    case $broken in
        missing)
            rm -- "$sums"
            mode=644
            ;;
        malformed) echo 'not a checksum' >"$sums" ;;
    esac
    run bump 0.0.29
    exits 0 "bump with a $broken sum file"
    bumped 0.0.29 "$mode"
done
pass "a missing or malformed sum file is repaired"

reset 0.0.29
before=$(state)
PATH="$tmp/bad-mv:$PATH" run bump 0.0.30
exits 1 "bump with a failing rename"
[[ -e $tmp/mv-failed ]] || fail "the package.blood rename was not tried"
[[ $(state) == "$before" ]] || fail "the old pins were not restored"
rm -- "$sums"
before=$(state)
PATH="$tmp/bad-mv:$PATH" run bump 0.0.30
exits 1 "bump with a failing rename and no sum file"
[[ $(state) == "$before" ]] || fail "a sum file was left behind"
pass "a failed second rename restores the sum file"

reset 0.0.29
for args in '' frob 'version x' 'check x' bump 'bump 0.0.30 x'; do
    read -r -a words <<<"$args"
    refused 2 "${words[@]}"
    grep -q usage "$tmp/err" || fail "no usage on stderr for '$args'"
done
pass "wrong usage exits 2"

printf 'all %s toolchain tests passed\n' "$passed"