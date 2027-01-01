#!/usr/bin/env bash
# End-to-end test of the real scripts, launcher, installer and program.
# Uses file:// feeds and throwaway keys. Writes only inside one temp folder.
set -euo pipefail
set -E

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P)

# Start from a clean environment so no setting can point outside the temp folder.
# Find the toolchain first: a shim may need the real HOME.
blood_dir=''
if blood_path=$(command -v blood); then
    blood_dir=$(dirname -- "$(readlink -f -- "$blood_path")")
fi
# The clean HOME below can hide other toolchains, so prefer the pinned sibling.
pin=$("$repo/scripts/toolchain.sh" version)
if [[ -n $blood_dir && -x ${blood_dir%/*}/v$pin/blood ]]; then
    blood_dir=${blood_dir%/*}/v$pin
fi
for name in $(compgen -e); do
    case $name in
        PATH | TERM) ;;
        *) unset "$name" 2>/dev/null || true ;;
    esac
done
export LC_ALL=C
if [[ -n $blood_dir ]]; then export PATH="$blood_dir:$PATH"; fi
umask 022

for tool in blood minisign jq curl flock setsid timeout pgrep pkill tar gzip git; do
    if ! command -v "$tool" >/dev/null; then
        printf 'update test: %s is not installed\n' "$tool" >&2
        exit 1
    fi
done

# Always /tmp: the packaged program holds the feed path, which must not look like a home path.
tmp=$(mktemp -d /tmp/ghost-cast-test.XXXXXXXX)
tmp=$(cd -- "$tmp" >/dev/null && pwd -P)
holder=''
cleanup() {
    trap - ERR
    if [[ -n $holder ]]; then kill "$holder" 2>/dev/null || true; fi
    pkill -f -- "$tmp/" 2>/dev/null || true
    chmod -R u+rwX -- "$tmp" 2>/dev/null || true
    rm -rf -- "$tmp"
}
trap cleanup EXIT

# The space checks quoting.
export HOME="$tmp/a home"
export TMPDIR="$tmp/tmp"
export XDG_CONFIG_HOME="$tmp/xdg/config"
export XDG_DATA_HOME="$tmp/xdg/data"
export XDG_STATE_HOME="$tmp/xdg/state"
export XDG_CACHE_HOME="$tmp/xdg/cache"
export XDG_RUNTIME_DIR="$tmp/xdg/runtime"
export XDG_CONFIG_DIRS="$tmp/xdg/config-dirs"
export XDG_DATA_DIRS="$tmp/xdg/data-dirs"
export BLOOD_CACHE_DIR="$tmp/xdg/cache/blood"
mkdir -p -- "$HOME" "$TMPDIR" "$XDG_RUNTIME_DIR" "$tmp/keys" "$tmp/feed"
chmod 0700 "$XDG_RUNTIME_DIR"
cd -- "$tmp"

bin="$HOME/.local/bin"
lib="$HOME/.local/lib"
stable="$bin/ghost-cast"
dev="$bin/ghost-cast-dev"
stable_root="$lib/ghost-cast"
dev_root="$lib/ghost-cast-dev"
dev_state="$XDG_STATE_HOME/ghost-cast-dev"
install_sh="$repo/packaging/linux/install.sh"
channels="$tmp/channels.json"
out="$tmp/out"
status=0
passed=0

fail() {
    trap - ERR
    printf 'FAIL case %s: %s\n' "$((passed + 1))" "$1" >&2
    if [[ -s $out ]]; then
        printf -- '--- last command output ---\n' >&2
        cat -- "$out" >&2
    fi
    exit 1
}
trap 'fail "line $LINENO: $BASH_COMMAND"' ERR

pass() {
    passed=$((passed + 1))
    printf 'ok %s %s\n' "$passed" "$1"
}

run() {
    status=0
    "$@" >"$out" 2>&1 </dev/null || status=$?
}

must() {
    run "$@"
    [[ $status == 0 ]] || fail "exit $status from: $*"
}

must_not() {
    run "$@"
    [[ $status != 0 ]] || fail "should have failed: $*"
}

exits() { # CODE WHAT
    [[ $status == "$1" ]] || fail "$2: expected exit $1, got $status"
}

same() { # WHAT EXPECTED ACTUAL
    [[ $2 == "$3" ]] || fail "$1"$'\nexpected:\n'"$2"$'\ngot:\n'"$3"
}

has() { # TEXT: the last output holds it
    grep -q -F -- "$1" "$out" || fail "output lacks: $1"
}

read_file() {
    if [[ -f $1 ]]; then cat -- "$1"; fi
}

expect() { # ROOT CURRENT PREVIOUS PENDING, empty means absent
    same "$1 current" "$2" "$(read_file "$1/current")"
    same "$1 previous" "$3" "$(read_file "$1/previous")"
    same "$1 pending" "$4" "$(read_file "$1/pending")"
}

rejected() { # ROOT VERSION
    grep -q -x -F -- "$2" "$1/rejected" || fail "$2 is not in $1/rejected"
}

versions() { # ROOT
    (
        cd -- "$1/versions"
        printf '%s\n' *
    )
}

state() { # ROOT
    local name
    for name in current previous pending rejected; do
        printf '%s:\n' "$name"
        if [[ -e $1/$name ]]; then cat -- "$1/$name"; else printf '(absent)\n'; fi
    done
    printf 'versions:\n'
    versions "$1"
}

tree_sum() { # DIR
    (
        cd -- "$1"
        find . -printf '%y %m %p %l\n' | sort
        find . -type f -print0 | sort -z | xargs -0 sha256sum
    )
}

# A start leaves a detached update behind. Wait for it before looking or changing the feed.
settled() {
    local try lock busy
    for ((try = 0; try < 1200; try++)); do
        sleep 0.05
        if pgrep -f -- "$tmp/.*update --background" >/dev/null; then continue; fi
        busy=0
        for lock in "$lib"/*/update.lock; do
            if [[ -f $lock ]] && ! flock -n "$lock" true; then busy=1; fi
        done
        if [[ $busy == 0 ]]; then return 0; fi
    done
    fail "a background update is still running"
}

start() { # LAUNCHER
    run "$1"
    settled
}

policy() { # LAUNCHER VALUE
    must "$1" update policy "$2"
}

version_is() { # LAUNCHER APP VERSION
    local got
    got=$("$1" --version)
    same "$2 --version" "$2 $3 linux-x86_64" "$got"
}

channel_of() {
    case $1 in
        0.0.0-dev.*) printf 'dev\n' ;;
        *) printf 'stable\n' ;;
    esac
}

app_of() {
    case $1 in
        0.0.0-dev.*) printf 'ghost-cast-dev\n' ;;
        *) printf 'ghost-cast\n' ;;
    esac
}

archive_of() { # VERSION
    printf '%s/dist/%s/%s-%s-linux-x86_64.tar.gz\n' "$tmp" "$1" "$(app_of "$1")" "$1"
}

manifest_of() { # VERSION
    printf '%s/dist/%s/%s-linux-x86_64.json\n' "$tmp" "$1" "$(app_of "$1")"
}

packaged_notice() { # VERSION: the archive holds exactly the allowed files and the repo's LICENSE
    local app name
    app=$(app_of "$1")
    name="$app-$1"
    same "archive members of $name" "$(printf '%s\n' "$name/$app" "$name/$app.desktop" \
        "$name/LICENSE" "$name/icon.png" "$name/launcher" | sort)" \
        "$(tar -t -z -f "$(archive_of "$1")" | sed '\|/$|d' | sort)"
    tar -x -z -O -f "$(archive_of "$1")" "$name/LICENSE" | cmp -- "$repo/LICENSE" - ||
        fail "the LICENSE in $name differs from the repo's"
}

installed_notice() { # ROOT VERSION: the installed version holds the repo's LICENSE
    local file="$1/versions/$2/LICENSE"
    [[ -f $file && ! -L $file ]] || fail "no LICENSE in $1/versions/$2"
    cmp -- "$repo/LICENSE" "$file" || fail "the LICENSE in $1/versions/$2 differs from the repo's"
    same "mode of $file" 644 "$(stat -c %a -- "$file")"
}

sign_with() { # MANIFEST KEY_NAME
    minisign -S -H -s "$tmp/keys/$2.key" -m "$1" -x "$1.minisig" >/dev/null
}

package() { # VERSION DIR
    must "$repo/scripts/package.sh" --version "$1" --out "$2" --channels "$channels"
}

publish_feed() { # VERSION: the channel's feed holds exactly this release
    local folder
    folder="$tmp/feed/$(channel_of "$1")"
    rm -rf -- "$folder"
    mkdir -p -- "$folder"
    cp -- "$tmp/dist/$1"/* "$folder/"
}

sign_release() { # VERSION
    must "$repo/scripts/sign.sh" --manifest "$(manifest_of "$1")" \
        --secret-key "$tmp/keys/$(channel_of "$1").key" --channels "$channels"
    publish_feed "$1"
}

release() { # VERSION
    package "$1" "$tmp/dist/$1"
    sign_release "$1"
}

# A dev release with the right shape whose program is a bash script.
fake_release() { # VERSION SCRIPT_BODY
    local version=$1 body=$2 app=ghost-cast-dev base=0.0.0-dev.1
    local work="$tmp/fake/$1" archive manifest size sum
    archive=$(archive_of "$version")
    manifest=$(manifest_of "$version")
    mkdir -p -- "$work" "$tmp/dist/$version"
    tar -x -z -f "$(archive_of "$base")" -C "$work"
    mv -- "$work/$app-$base" "$work/$app-$version"
    printf '#!/usr/bin/env bash\n%s\n' "$body" >"$work/$app-$version/$app"
    chmod 0755 "$work/$app-$version/$app"
    tar -t -z -f "$(archive_of "$base")" | sed "s|^$app-$base/|$app-$version/|" >"$work/members"
    tar -c -f - --format=gnu --no-recursion --owner=0 --group=0 --numeric-owner \
        -C "$work" -T "$work/members" | gzip -n >"$archive"
    size=$(stat -c %s -- "$archive")
    sum=$(sha256sum <"$archive")
    jq -n -c --arg version "$version" --arg artifact "${archive##*/}" \
        --argjson size "$size" --arg sha256 "${sum%% *}" \
        '{schema: 1, app: "ghost-cast-dev", channel: "dev", target: "linux-x86_64",
          version: $version, commit: "", artifact: $artifact, size: $size, sha256: $sha256}' \
        >"$manifest"
    sign_with "$manifest" dev
    publish_feed "$version"
}

# Change the manifest in the dev feed, then sign it again.
edit_manifest() { # JQ_FILTER [KEY_NAME]
    local manifest="$tmp/feed/dev/ghost-cast-dev-linux-x86_64.json"
    jq -c "$1" "$manifest" >"$manifest.new"
    mv -- "$manifest.new" "$manifest"
    sign_with "$manifest" "${2:-dev}"
}

declare -A public
for name in stable dev other; do
    minisign -G -W -f -p "$tmp/keys/$name.pub" -s "$tmp/keys/$name.key" >/dev/null
    public[$name]=$(sed -n 2p "$tmp/keys/$name.pub")
done
jq -n --arg stable_feed "file://$tmp/feed/stable" --arg stable_key "${public[stable]}" \
    --arg dev_feed "file://$tmp/feed/dev" --arg dev_key "${public[dev]}" \
    '{stable: {feed: $stable_feed, keys: [$stable_key]}, dev: {feed: $dev_feed, keys: [$dev_key]}}' \
    >"$channels"

v1=0.0.0-dev.1
package "$v1" "$tmp/dist/$v1"
package "$v1" "$tmp/again"
cmp -- "$(archive_of "$v1")" "$tmp/again/ghost-cast-dev-$v1-linux-x86_64.tar.gz" ||
    fail "two builds gave different archives"
cmp -- "$(manifest_of "$v1")" "$tmp/again/ghost-cast-dev-linux-x86_64.json" ||
    fail "two builds gave different manifests"
sign_release "$v1"
pass "packaging is reproducible"

name="ghost-cast-dev-$v1"
packaged_notice "$v1"
folders=$(tar -t -z -f "$(archive_of "$v1")" | sed -n '\|/$|p')
[[ -z $folders || $folders == "$name/" ]] || fail "unexpected folders in the archive: $folders"
mkdir -p -- "$tmp/unpacked"
tar -x -z -f "$(archive_of "$v1")" -C "$tmp/unpacked"
[[ -x $tmp/unpacked/$name/ghost-cast-dev && -x $tmp/unpacked/$name/launcher ]] ||
    fail "the program and launcher must be executable"
run grep -r -a -l -F /home/ "$tmp/unpacked"
exits 1 "files holding /home/"
pass "archive holds only the allowlist and no home paths"

nothing_installed() {
    [[ ! -e $dev && ! -e $dev_root/current ]] || fail "the refused install left files"
}
must_not "$install_sh" --package "$(archive_of "$v1")"
nothing_installed
must_not "$install_sh" --package "$(archive_of "$v1")" --manifest "$(manifest_of "$v1")"
nothing_installed
must_not "$install_sh" --package "$(archive_of "$v1")" --manifest "$(manifest_of "$v1")" \
    --key "${public[other]}"
nothing_installed
mkdir -p -- "$tmp/changed"
changed="$tmp/changed/ghost-cast-dev-$v1-linux-x86_64.tar.gz"
cp -- "$(archive_of "$v1")" "$changed"
printf 'x' >>"$changed"
must_not "$install_sh" --package "$changed" --manifest "$(manifest_of "$v1")" --key "${public[dev]}"
nothing_installed
pass "installer refuses unverified and changed packages"

repacked() { # MESSAGE: the changed copy of the v1 package is refused
    tar -c -z -f "$tmp/repacked.tar.gz" -C "$tmp/repack" "$name"
    must_not "$install_sh" --package "$tmp/repacked.tar.gz" --unsigned
    has "$1"
    nothing_installed
    rm -rf -- "$tmp/repack"
}
unpack_v1() {
    mkdir -p -- "$tmp/repack"
    tar -x -z -f "$(archive_of "$v1")" -C "$tmp/repack"
}
unpack_v1
rm -- "$tmp/repack/$name/LICENSE"
repacked "missing LICENSE"
unpack_v1
ln -sf -- icon.png "$tmp/repack/$name/LICENSE"
repacked "link or special file"
unpack_v1
cp -- "$repo/LICENSE" "$tmp/repack/$name/NOTICE"
repacked "unexpected file"
unpack_v1
rm -- "$tmp/repack/$name/LICENSE"
mkdir -- "$tmp/repack/$name/LICENSE"
repacked "unexpected file"
pass "installer needs LICENSE and still refuses other files"

release 0.1.0
packaged_notice 0.1.0
must "$install_sh" --package "$(archive_of 0.1.0)" --unsigned
must "$install_sh" --package "$(archive_of "$v1")" --manifest "$(manifest_of "$v1")" \
    --key "${public[dev]}"
version_is "$stable" ghost-cast 0.1.0
version_is "$dev" ghost-cast-dev "$v1"
must "$stable" update policy
has notify
must "$dev" update policy
has auto
for app in ghost-cast ghost-cast-dev; do
    policy "$bin/$app" off
    start "$bin/$app"
    exits 0 "first start of $app"
    [[ -x $bin/$app ]] || fail "no launcher for $app"
    [[ -f $HOME/.local/share/icons/hicolor/512x512/apps/$app.png ]] || fail "no icon for $app"
    desktop="$HOME/.local/share/applications/$app.desktop"
    grep -q -F -- "Exec=\"$bin/$app\"" "$desktop" || fail "bad Exec line in $desktop"
    [[ -d $lib/$app/versions ]] || fail "no program folder for $app"
    for folder in "$XDG_CONFIG_HOME/$app" "$XDG_DATA_HOME/$app" "$XDG_STATE_HOME/$app"; do
        [[ -d $folder ]] || fail "missing user folder: $folder"
    done
    [[ -f $XDG_STATE_HOME/$app/last-start ]] || fail "no last-start for $app"
    must "$bin/$app" paths
    has "config $XDG_CONFIG_HOME/$app"
    has "data $XDG_DATA_HOME/$app"
    has "state $XDG_STATE_HOME/$app"
done
expect "$stable_root" 0.1.0 "" ""
expect "$dev_root" "$v1" "" ""
installed_notice "$stable_root" 0.1.0
installed_notice "$dev_root" "$v1"
pass "stable and dev install side by side"

v2=0.0.0-dev.2
release "$v2"
stable_before=$(tree_sum "$stable_root")
must "$dev" update
expect "$dev_root" "$v1" "" "$v2"
version_is "$dev" ghost-cast-dev "$v1"
start "$dev"
exits 0 "start after update"
expect "$dev_root" "$v2" "$v1" ""
version_is "$dev" ghost-cast-dev "$v2"
[[ ! -e $dev_root/trial ]] || fail "a good start did not confirm the version"
installed_notice "$dev_root" "$v2"
same "stable program folder" "$stable_before" "$(tree_sum "$stable_root")"
pass "update is staged and used at the next start"

v3=0.0.0-dev.3
release "$v3"
must "$dev" update
expect "$dev_root" "$v2" "$v1" "$v3"
# Another process holds the lock the way a running app does.
bash -c 'exec 9>>"$1"; flock -s 9 && : >"$2" && exec sleep 300' _ \
    "$dev_root/run.lock" "$tmp/held" &
holder=$!
for ((try = 0; try < 200; try++)); do
    if [[ -e $tmp/held ]]; then break; fi
    sleep 0.05
done
[[ -e $tmp/held ]] || fail "could not hold run.lock"
start "$dev"
exits 0 "start while running"
has "$v2"
expect "$dev_root" "$v2" "$v1" "$v3"
kill "$holder"
wait "$holder" 2>/dev/null || true
holder=''
start "$dev"
exits 0 "start after the other one closed"
expect "$dev_root" "$v3" "$v2" ""
version_is "$dev" ghost-cast-dev "$v3"
same "kept versions" "$(printf '%s\n' "$v2" "$v3")" "$(versions "$dev_root")"
pass "a running app is never switched"

v4=0.0.0-dev.4
v5=0.0.0-dev.5
release "$v4"
policy "$dev" auto
start "$dev"
exits 0 "auto start"
has "$v3"
expect "$dev_root" "$v3" "$v2" "$v4"
start "$dev"
exits 0 "start after auto"
expect "$dev_root" "$v4" "$v3" ""
version_is "$dev" ghost-cast-dev "$v4"
policy "$dev" notify
release "$v5"
rm -f -- "$dev_state/last-update"
before=$(state "$dev_root")
start "$dev"
exits 0 "notify start"
same "state after notify" "$before" "$(state "$dev_root")"
grep -q -F -- "$v5" "$dev_state/last-update" || fail "notify did not report $v5"
policy "$dev" off
start "$dev"
exits 0 "off start"
same "state with updates off" "$before" "$(state "$dev_root")"
pass "auto stages, notify reports, off does nothing"

refused() { # WHAT
    local before
    before=$(state "$dev_root")
    run "$dev" update
    exits 1 "$1"
    same "state after: $1" "$before" "$(state "$dev_root")"
    publish_feed "$v5"
}
feed="$tmp/feed/dev"
manifest="$feed/ghost-cast-dev-linux-x86_64.json"
archive="$feed/ghost-cast-dev-$v5-linux-x86_64.tar.gz"
publish_feed "$v5"

printf ' ' >>"$manifest"
refused "changed manifest byte"
rm -- "$manifest.minisig"
refused "missing signature"
sign_with "$manifest" other
refused "signature by another key"
cp -- "$(manifest_of 0.1.0)" "$manifest"
cp -- "$(archive_of 0.1.0)" "$feed/"
sign_with "$manifest" dev
refused "stable manifest in the dev feed"
edit_manifest '.target = "linux-aarch64"'
refused "wrong target"
publish_feed "$v3"
refused "downgrade"
middle=$(($(stat -c %s -- "$archive") / 2))
byte=$(od -A n -t u1 -j "$middle" -N 1 "$archive")
# shellcheck disable=SC2059 # the format is the new byte, as an octal escape
printf "\\$(printf '%03o' $(((byte + 1) % 256)))" |
    dd of="$archive" bs=1 seek="$middle" conv=notrunc status=none
refused "changed archive of the same size"
truncate -s -10 "$archive"
refused "truncated archive"
other_name="ghost-cast-dev-$v5-linux-x86_64.tgz"
cp -- "$archive" "$feed/$other_name"
edit_manifest ".artifact = \"$other_name\""
refused "wrong artifact name"
fake_release 0.0.0-dev.6 'echo "ghost-cast-dev 0.0.0-dev.99 linux-x86_64"'
refused "program with another version"
must "$dev" update check
has "$v5"
pass "bad releases are refused and change nothing"

policy "$dev" auto
mv -- "$feed" "$feed.away"
before=$(state "$dev_root")
run "$dev" update
exits 1 "update offline"
same "state after offline update" "$before" "$(state "$dev_root")"
start "$dev"
exits 0 "start offline"
same "state after offline start" "$before" "$(state "$dev_root")"
mv -- "$feed.away" "$feed"
pass "offline keeps the app working"

# Every tool the launcher and program may call, except minisign.
tools="$tmp/no-minisign"
mkdir -p -- "$tools"
for tool in bash sh env flock setsid timeout readlink realpath dirname basename cat mv rm cp \
    mkdir rmdir ln chmod ls grep sed awk head tail tr cut wc sort find sleep stat touch date \
    uname mktemp true false curl tar gzip sha256sum sync; do
    if found=$(type -P "$tool"); then ln -s -- "$found" "$tools/$tool"; fi
done
[[ ! -e $tools/minisign ]] || fail "minisign is in the reduced PATH"
before=$(state "$dev_root")
run env PATH="$tools" "$dev" update
exits 1 "update without minisign"
has minisign
same "state after update without minisign" "$before" "$(state "$dev_root")"
run env PATH="$tools" "$dev"
settled
exits 0 "start without minisign"
same "state after start without minisign" "$before" "$(state "$dev_root")"
policy "$dev" off
pass "without minisign updates are refused and the app starts"

v7=0.0.0-dev.7
v8=0.0.0-dev.8
fake_release "$v7" "if [[ \${1-} == --version ]]; then
    echo 'ghost-cast-dev $v7 linux-x86_64'
    exit 0
fi
exit 1"
must "$dev" update
expect "$dev_root" "$v4" "$v3" "$v7"
for count in 1 2; do
    start "$dev"
    exits 1 "failing start $count"
    expect "$dev_root" "$v7" "$v4" ""
    same "trial" "$v7 $count" "$(read_file "$dev_root/trial")"
done
start "$dev"
exits 0 "third start"
has "$v4"
expect "$dev_root" "$v4" "" ""
rejected "$dev_root" "$v7"
[[ ! -e $dev_root/trial ]] || fail "trial is left after the rollback"
version_is "$dev" ghost-cast-dev "$v4"
must "$dev" update
expect "$dev_root" "$v4" "" ""
release "$v8"
must "$dev" update
expect "$dev_root" "$v4" "" "$v8"
start "$dev"
exits 0 "start of the newer version"
expect "$dev_root" "$v8" "$v4" ""
pass "a version that fails to start is rolled back"

v9=0.0.0-dev.9
fake_release "$v9" "echo 'ghost-cast-dev $v9 linux-x86_64'"
must "$dev" update
expect "$dev_root" "$v8" "$v4" "$v9"
printf '#!/usr/bin/env bash\necho "ghost-cast-dev 0.0.0-dev.99 linux-x86_64"\n' \
    >"$dev_root/versions/$v9/ghost-cast-dev"
start "$dev"
exits 0 "start with a bad pending version"
has "$v8"
expect "$dev_root" "$v8" "$v4" ""
rejected "$dev_root" "$v9"
pass "a pending version that reports another version is rejected"

must "$dev" rollback
same "current after rollback" "$v8" "$(read_file "$dev_root/current")"
same "pending after rollback" "$v4" "$(read_file "$dev_root/pending")"
rejected "$dev_root" "$v8"
version_is "$dev" ghost-cast-dev "$v8"
start "$dev"
exits 0 "start after rollback"
expect "$dev_root" "$v4" "$v8" ""
version_is "$dev" ghost-cast-dev "$v4"
publish_feed "$v8"
must "$dev" update
expect "$dev_root" "$v4" "$v8" ""
pass "rollback runs the previous version and skips the rejected one"

v10=0.0.0-dev.10
release "$v10"
junk() {
    mkdir -p -- "$dev_root/staging/left/over"
    printf 'half' >"$dev_root/staging/left/over/file"
    printf 'garbage' >"$dev_root/pending"
}
junk
start "$dev"
exits 0 "start with junk"
same "current after junk" "$v4" "$(read_file "$dev_root/current")"
junk
must "$dev" update
expect "$dev_root" "$v4" "$v8" "$v10"
start "$dev"
exits 0 "start after junk"
expect "$dev_root" "$v10" "$v4" ""
pass "leftover junk does not stop start or update"

# Once the repo has a real feed, use an empty one so nothing reaches the network.
unset_channels="$repo/release/channels.json"
unset_args=()
if ! jq -e '.dev.feed == "" and .dev.keys == []' "$unset_channels" >/dev/null; then
    unset_channels="$tmp/unset-channels.json"
    printf '{"stable":{"feed":"","keys":[]},"dev":{"feed":"","keys":[]}}\n' >"$unset_channels"
    unset_args=(--channels "$unset_channels")
fi
v11=0.0.0-dev.11
must "$repo/scripts/package.sh" --version "$v11" --out "$tmp/dist/$v11" "${unset_args[@]}"
must "$install_sh" --package "$(archive_of "$v11")" --unsigned --prefix "$tmp/unset"
unset_root="$tmp/unset/lib/ghost-cast-dev"
before=$(state "$unset_root")
run "$tmp/unset/bin/ghost-cast-dev" update
exits 1 "update in a build without a feed"
grep -q -i -E 'not set up|not configured|updates are off' "$out" ||
    fail "the refusal does not say updates are not set up"
same "state without a feed" "$before" "$(state "$unset_root")"
pass "a build without a feed refuses to update"

rm -- "$dev_root/versions/$v10/ghost-cast-dev"
start "$dev"
exits 0 "start with the program missing"
has "$v4"
pass "launcher falls back to the previous version"

stable_before=$(tree_sum "$stable_root")
must "$install_sh" --uninstall ghost-cast-dev
has "ghost-cast-dev"
grep -q -F -- "$XDG_DATA_HOME/ghost-cast-dev" "$out" || fail "uninstall does not say where data stays"
for path in "$dev" "$HOME/.local/share/applications/ghost-cast-dev.desktop" \
    "$HOME/.local/share/icons/hicolor/512x512/apps/ghost-cast-dev.png" \
    "$dev_root/versions" "$dev_root/current"; do
    [[ ! -e $path ]] || fail "uninstall left $path"
done
same "stable program folder" "$stable_before" "$(tree_sum "$stable_root")"
version_is "$stable" ghost-cast 0.1.0
[[ -f $HOME/.local/share/applications/ghost-cast.desktop ]] || fail "stable desktop file is gone"
[[ -f $XDG_CONFIG_HOME/ghost-cast-dev/updates ]] || fail "dev settings are gone"
for folder in "$XDG_CONFIG_HOME" "$XDG_DATA_HOME" "$XDG_STATE_HOME"; do
    [[ -d $folder/ghost-cast-dev && -d $folder/ghost-cast ]] || fail "user data is gone from $folder"
done
pass "uninstalling dev leaves stable and user data"

mkdir -p -- "$tmp/signing"
cp -- "$(manifest_of "$v10")" "$(manifest_of "$v10").minisig" "$tmp/signing/"
signing="$tmp/signing/ghost-cast-dev-linux-x86_64.json"
must_not "$repo/scripts/sign.sh" --manifest "$signing" --secret-key "$tmp/keys/other.key" \
    --channels "$channels"
[[ ! -e $signing.minisig ]] || fail "sign.sh left a signature"

# publish.sh always reads its own repo's channels, so run it from a copy.
copy="$tmp/repo"
mkdir -p -- "$copy/scripts" "$copy/release" "$tmp/fake-gh"
cp -- "$repo/scripts/publish.sh" "$repo/scripts/version.sh" "$copy/scripts/"
git init -q "$copy"
# A stand-in for gh, so nothing can be published.
cat >"$tmp/fake-gh/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>'$tmp/gh.log'
exit 1
EOF
chmod +x "$tmp/fake-gh/gh"
export PATH="$tmp/fake-gh:$PATH"
cd -- "$copy"
printf '{"stable":{"feed":"","keys":[]},"dev":{"feed":"","keys":[]}}\n' >release/channels.json
must_not "$copy/scripts/publish.sh" --dir "$tmp/dist/$v10" --dry-run
has "not set up"
jq -n --arg key "${public[dev]}" \
    '{stable: {feed: "", keys: []}, dev: {feed: "https://example.invalid/dev", keys: [$key]}}' \
    >release/channels.json
must_not "$copy/scripts/publish.sh" --dir "$tmp/dist/$v10"
has "GitHub Actions"
[[ ! -e $tmp/gh.log ]] || fail "publish.sh called gh: $(cat -- "$tmp/gh.log")"
cd -- "$tmp"
pass "signing and publishing refuse when they should"

# The dev install is gone, so the cases below start from a fresh one.
fresh_dev() { # VERSION
    must "$install_sh" --package "$(archive_of "$1")" --unsigned
    policy "$dev" off
}

broken_release() { # VERSION: it answers --version, then never starts
    fake_release "$1" "if [[ \${1-} == --version ]]; then
    echo 'ghost-cast-dev $1 linux-x86_64'
    exit 0
fi
exit 1"
}

appears() { # FILE: another process creates it
    local try
    for ((try = 0; try < 200; try++)); do
        if [[ -e $1 ]]; then return 0; fi
        sleep 0.05
    done
    fail "$1 did not appear"
}

stop_holder() {
    kill "$holder"
    wait "$holder" 2>/dev/null || true
    holder=''
}

lacks() { # TEXT: the last output does not hold it
    if grep -q -F -- "$1" "$out"; then fail "output holds: $1"; fi
}

v12=0.0.0-dev.12
v13=0.0.0-dev.13
fresh_dev "$v1"
broken_release "$v12"
must "$dev" update
start "$dev"
exits 1 "first start of $v12"
broken_release "$v13"
must "$dev_root/versions/$v1/ghost-cast-dev" update
expect "$dev_root" "$v12" "$v1" "$v13"
start "$dev"
exits 1 "second start of $v12"
expect "$dev_root" "$v12" "$v1" "$v13"
same "trial" "$v12 2" "$(read_file "$dev_root/trial")"
[[ -x $dev_root/versions/$v1/ghost-cast-dev ]] || fail "the good version was pruned"
start "$dev"
exits 1 "rollback, then first start of $v13"
expect "$dev_root" "$v13" "$v1" ""
rejected "$dev_root" "$v12"
start "$dev"
exits 1 "second start of $v13"
start "$dev"
exits 0 "start after both broken versions"
has "Ghost Cast Dev $v1"
expect "$dev_root" "$v1" "" ""
rejected "$dev_root" "$v12"
rejected "$dev_root" "$v13"
same "kept versions" "$v1" "$(versions "$dev_root")"
pass "two broken releases in a row end on the good version"

v14=0.0.0-dev.14
broken_release "$v14"
must "$dev" update
for count in 1 2; do
    start "$dev"
    exits 1 "failing start $count"
done
same "trial" "$v14 2" "$(read_file "$dev_root/trial")"
rm -f -- "$tmp/held"
bash -c 'exec 9>>"$1"; flock -x 9 && : >"$2" && exec sleep 300' _ \
    "$dev_root/update.lock" "$tmp/held" &
holder=$!
appears "$tmp/held"
# Not start: it waits for update.lock to be free.
run "$dev"
exits 0 "start while update.lock is held"
has "Ghost Cast Dev $v1"
expect "$dev_root" "$v1" "" ""
rejected "$dev_root" "$v14"
[[ ! -e $dev_root/trial ]] || fail "trial is left after the rollback"
stop_holder
settled
pass "a busy updater does not stop a rollback"

rm -f -- "$tmp/held"
bash -c 'exec 9>>"$1"; flock -x 9 && : >"$2" && sleep 7 && : >"$3"' _ \
    "$dev_root/run.lock" "$tmp/held" "$tmp/released" &
holder=$!
appears "$tmp/held"
run "$dev"
[[ -e $tmp/released ]] || fail "the start did not wait for run.lock"
exits 0 "start after waiting"
has "Ghost Cast Dev $v1"
wait "$holder"
holder=''
settled
v15=0.0.0-dev.15
fake_release "$v15" "case \${1-} in
    --version) echo 'ghost-cast-dev $v15 linux-x86_64' ;;
    '')
        : >'$tmp/running'
        exec sleep 300
        ;;
esac"
must "$dev" update
"$dev" >"$tmp/long-run" 2>&1 </dev/null &
holder=$!
appears "$tmp/running"
must_not flock -n -x "$dev_root/run.lock" true
stop_holder
must flock -n -x "$dev_root/run.lock" true
settled
pass "a start waits for run.lock and a running app keeps it"

fresh_dev "$v8"
fresh_dev "$v10"
expect "$dev_root" "$v10" "$v8" ""
rm -- "$dev_root/versions/$v10/ghost-cast-dev"
start "$dev"
exits 0 "start with the current program missing"
has "Ghost Cast Dev $v8"
publish_feed "$v10"
must "$dev" update
expect "$dev_root" "$v10" "$v8" "$v10"
[[ -x $dev_root/versions/$v10/ghost-cast-dev ]] || fail "update did not put the program back"
start "$dev"
exits 0 "start after the repair"
has "Ghost Cast Dev $v10"
expect "$dev_root" "$v10" "$v8" ""
pass "update puts a missing current program back"

odd="$tmp/odd 'one' \"two\" & back\\slash | end"
odd_dev="$odd/bin/ghost-cast-dev"
odd_root="$odd/lib/ghost-cast-dev"
mkdir -p -- "$odd" "$tmp/linked bin"
ln -s -- "$tmp/linked bin" "$odd/bin"
must "$install_sh" --package "$(archive_of "$v1")" --unsigned --prefix "$odd"
[[ -L $odd/bin ]] || fail "install replaced the bin link"
[[ -f "$tmp/linked bin/ghost-cast-dev" ]] || fail "no launcher behind the bin link"
start "$odd_dev"
exits 0 "start in an odd prefix"
has "Ghost Cast Dev $v1"
must "$odd_dev" paths
has "program $odd_root"
ln -s -- "$odd_dev" "$tmp/launcher link"
version_is "$tmp/launcher link" ghost-cast-dev "$v1"
publish_feed "$v2"
must "$odd_dev" update
expect "$odd_root" "$v1" "" "$v2"
start "$tmp/launcher link"
exits 0 "start through a link"
has "Ghost Cast Dev $v2"
expect "$odd_root" "$v2" "$v1" ""
if command -v desktop-file-validate >/dev/null; then
    must desktop-file-validate "$odd/share/applications/ghost-cast-dev.desktop"
fi
pass "a linked bin folder and an odd prefix work"

folder="$dev_root/versions/$v10"
inode=$(stat -c %i -- "$folder")
must "$install_sh" --package "$(archive_of "$v10")" --unsigned
same "folder after an identical reinstall" "$inode" "$(stat -c %i -- "$folder")"
expect "$dev_root" "$v10" "$v8" ""
start "$dev"
exits 0 "start after reinstall"
has "Ghost Cast Dev $v10"
name="ghost-cast-dev-$v10"
mkdir -p -- "$tmp/differs" "$tmp/fail-mv"
tar -x -z -f "$(archive_of "$v10")" -C "$tmp/differs"
printf '# changed\n' >>"$tmp/differs/$name/ghost-cast-dev.desktop"
tar -c -z -f "$tmp/differs.tar.gz" -C "$tmp/differs" "$name"
# Fails once, when the new folder is about to take the old one's place.
cat >"$tmp/fail-mv/mv" <<EOF
#!/usr/bin/env bash
if [[ \${!#} == '$folder' && ! -e '$tmp/mv-failed' ]]; then
    : >'$tmp/mv-failed'
    exit 1
fi
exec '$(type -P mv)' "\$@"
EOF
chmod +x "$tmp/fail-mv/mv"
folder_before=$(tree_sum "$folder")
before=$(state "$dev_root")
must_not env PATH="$tmp/fail-mv:$PATH" "$install_sh" --package "$tmp/differs.tar.gz" --unsigned
[[ -e $tmp/mv-failed ]] || fail "the reinstall failed before the folders were swapped"
same "program folder after a failed reinstall" "$folder_before" "$(tree_sum "$folder")"
same "state after a failed reinstall" "$before" "$(state "$dev_root")"
start "$dev"
exits 0 "start after a failed reinstall"
has "Ghost Cast Dev $v10"
must "$install_sh" --package "$tmp/differs.tar.gz" --unsigned
grep -q -x -F -- '# changed' "$folder/ghost-cast-dev.desktop" || fail "the new files are not in place"
version_is "$dev" ghost-cast-dev "$v10"
rm -- "$folder/LICENSE"
must "$install_sh" --package "$tmp/differs.tar.gz" --unsigned
installed_notice "$dev_root" "$v10"
pass "reinstalling is safe, also when it fails"

release 0.2.0
packaged_notice 0.2.0
policy "$stable" off
must "$stable" update
start "$stable"
exits 0 "stable start after update"
expect "$stable_root" 0.2.0 0.1.0 ""
version_is "$stable" ghost-cast 0.2.0
installed_notice "$stable_root" 0.2.0
pass "a stable update keeps LICENSE"

fresh_dev "$v8"
publish_feed "$v10"
must "$dev" update
must "$dev" status
has "is ready"
cp -- "$dev_state/last-update" "$tmp/old-result"
start "$dev"
exits 0 "first start after the switch"
has "Ghost Cast Dev $v10"
lacks "is ready"
# The background update may have replaced the result, so put the old one back.
cp -- "$tmp/old-result" "$dev_state/last-update"
run "$dev_root/versions/$v10/ghost-cast-dev"
exits 0 "start with the old result"
lacks "is ready"
must "$dev" status
lacks "is ready"
pass "a new version does not show the old result"

mkdir -p -- "$tmp/higher"
higher="$tmp/higher/ghost-cast-linux-x86_64.json"
cp -- "$(archive_of 0.1.0)" "$tmp/higher/ghost-cast-0.10.0-linux-x86_64.tar.gz"
jq -c '.version = "0.10.0" | .artifact = "ghost-cast-0.10.0-linux-x86_64.tar.gz"' \
    "$(manifest_of 0.1.0)" >"$higher"
sign_with "$higher" stable
# The latest release is whatever gh-latest says.
cat >"$tmp/fake-gh/gh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>'$tmp/gh.log'
case \$* in
    'release view --json tagName'*)
        latest=\$(cat '$tmp/gh-latest')
        case \$latest in
            none) echo 'release not found' >&2; exit 1 ;;
            broken) echo 'HTTP 502' >&2; exit 1 ;;
        esac
        printf '%s\n' "\$latest"
        ;;
    'release view '*) echo 'release not found' >&2; exit 1 ;;
    'api '* | 'release create '* | 'release edit '*) ;;
    *) exit 1 ;;
esac
EOF
jq -n --arg key "${public[stable]}" \
    '{stable: {feed: "https://example.invalid/stable", keys: [$key]}, dev: {feed: "", keys: []}}' \
    >"$copy/release/channels.json"

publish_after() { # LATEST_TAG: publish 0.10.0 the way the workflow does, with the stand-in gh
    printf '%s\n' "$1" >"$tmp/gh-latest"
    rm -f -- "$tmp/gh.log"
    [[ $(command -v gh) == "$tmp/fake-gh/gh" ]] || fail "gh is not the stand-in"
    run env GITHUB_ACTIONS=true DEFAULT_BRANCH=main GITHUB_REF=refs/heads/main \
        "$copy/scripts/publish.sh" --dir "$tmp/higher"
}

for latest in v0.10.0 v0.11.0 v1.0.0 broken; do
    publish_after "$latest"
    exits 1 "publish after $latest"
    if [[ $latest == broken ]]; then
        has "cannot read the latest release"
    else
        has "not higher"
    fi
    if grep -q -E '^release (create|edit|upload) ' "$tmp/gh.log"; then
        fail "publish.sh changed releases after $latest"
    fi
done
for latest in v0.9.0 none; do
    publish_after "$latest"
    exits 0 "publish after $latest"
    grep -q '^release create v0\.10\.0 ' "$tmp/gh.log" || fail "no release was created after $latest"
    grep -q -x -F -- 'release edit v0.10.0 --draft=false --latest' "$tmp/gh.log" ||
        fail "the release was not published after $latest"
done
pass "stable releases only go forward"

# The rest walks a first and a second dev release through the real scripts, the way
# the Dev build workflow runs them: a key with a password, then publish.sh.
# shellcheck disable=SC2016 # the dollar sign is part of the password
locked_password='throwaway $words "and" \ signs'
printf '%s\n%s\n' "$locked_password" "$locked_password" |
    minisign -G -p "$tmp/keys/locked.pub" -s "$tmp/keys/locked.key" >/dev/null 2>&1
locked=$(sed -n 2p "$tmp/keys/locked.pub")
live_feed="$tmp/feed/live"
live_channels="$tmp/live-channels.json"
jq -n --arg feed "file://$live_feed" --arg key "$locked" --arg spare "${public[other]}" \
    '{stable: {feed: "", keys: []}, dev: {feed: $feed, keys: [$key, $spare]}}' >"$live_channels"

v20=0.0.0-dev.20
v21=0.0.0-dev.21
sign_locked() { # VERSION PASSWORD
    run env MINISIGN_PASSWORD="$2" "$repo/scripts/sign.sh" --manifest "$(manifest_of "$1")" \
        --secret-key "$tmp/keys/locked.key" --channels "$live_channels"
}
for version in "$v20" "$v21"; do
    must "$repo/scripts/package.sh" --version "$version" --out "$tmp/dist/$version" \
        --channels "$live_channels" --commit 0123456789abcdef0123456789abcdef01234567
done
for wrong in '' wrong; do
    sign_locked "$v20" "$wrong"
    [[ $status != 0 ]] || fail "sign.sh accepted a wrong password"
    [[ ! -e $(manifest_of "$v20").minisig ]] || fail "sign.sh left a signature"
done
for version in "$v20" "$v21"; do
    sign_locked "$version" "$locked_password"
    exits 0 "signing with a password"
    lacks "$locked_password"
done
pass "a key with a password signs without a prompt"

# A stand-in for gh that keeps the dev release in the feed folder.
# An upload named in gh-broken fails after the old file is gone, as --clobber can.
cat >"$tmp/fake-gh/gh" <<EOF
#!/usr/bin/env bash
set -eu
printf '%s\n' "\$*" >>'$tmp/gh.log'
feed='$live_feed'
if [[ "\$1 \$2 \$3" == 'release create dev' ]]; then
    [[ ! -e \$feed ]]
    mkdir -p -- "\$feed"
    exit
fi
[[ "\$1 \$3" == 'release dev' ]]
if [[ ! -e \$feed ]]; then
    echo 'release not found' >&2
    exit 1
fi
case \$2 in
    view) ls -- "\$feed" ;;
    download)
        [[ \$4 == --pattern && \$6 == --dir ]]
        mkdir -p -- "\$7"
        cp -- "\$feed/\$5" "\$7/"
        ;;
    upload)
        [[ \$5 == --clobber ]]
        rm -f -- "\$feed/\${4##*/}"
        if [[ \${4##*/} == "\$(cat '$tmp/gh-broken')" ]]; then exit 1; fi
        cp -- "\$4" "\$feed/"
        ;;
    edit) ;;
    delete-asset) rm -- "\$feed/\$4" ;;
    *) exit 1 ;;
esac
EOF
: >"$tmp/gh-broken"
cp -- "$repo/scripts/install-dev.sh" "$copy/scripts/"
mkdir -p -- "$copy/packaging/linux"
cp -- "$install_sh" "$copy/packaging/linux/"

publish_dev() { # VERSION [REF]: the way the workflow does it, with the stand-in gh
    jq '.dev.feed = "https://example.invalid/dev"' "$live_channels" >"$copy/release/channels.json"
    rm -f -- "$tmp/gh.log"
    [[ $(command -v gh) == "$tmp/fake-gh/gh" ]] || fail "gh is not the stand-in"
    run env GITHUB_ACTIONS=true DEFAULT_BRANCH=master GITHUB_REF="${2:-refs/heads/master}" \
        "$copy/scripts/publish.sh" --dir "$tmp/dist/$1"
}
install_dev() { # PREFIX
    cp -- "$live_channels" "$copy/release/channels.json"
    run "$copy/scripts/install-dev.sh" --prefix "$1"
}
gh_changes() { # the changes publish.sh made, without folders or notes
    sed -n -E -e 's|^release (upload dev) .*/([^/ ]+) --clobber$|\1 \2|p' \
        -e 's/^release (create dev --prerelease --latest=false) .*/\1/p' \
        -e 's/^release (edit dev --draft=false --prerelease --latest=false) .*/\1/p' \
        -e 's/^release (delete-asset .*)/\1/p' "$tmp/gh.log"
}
uploads() { # VERSION: the order that never points at a missing file
    printf 'upload dev %s\n' "ghost-cast-dev-$1-linux-x86_64.tar.gz" \
        ghost-cast-dev-linux-x86_64.json.minisig ghost-cast-dev-linux-x86_64.json
    printf 'edit dev --draft=false --prerelease --latest=false\n'
}

publish_dev "$v20" refs/heads/topic
exits 1 "publish from another branch"
has "default branch"
[[ ! -e $tmp/gh.log ]] || fail "publish.sh called gh from another branch"
publish_dev "$v20"
exits 0 "first dev publish"
same "first publish" "create dev --prerelease --latest=false"$'\n'"$(uploads "$v20")" "$(gh_changes)"
grep -q -F -- "Rolling development build $v20 from 0123456789abcdef0123456789abcdef01234567." "$tmp/gh.log" ||
    fail "the release notes do not name the commit"
pass "the first dev build makes a pre-release"

live="$tmp/live"
live_dev="$live/bin/ghost-cast-dev"
live_root="$live/lib/ghost-cast-dev"
manifest="$live_feed/ghost-cast-dev-linux-x86_64.json"
archive="$live_feed/ghost-cast-dev-$v20-linux-x86_64.tar.gz"
install_refused() { # MESSAGE
    install_dev "$live"
    exits 1 "install of a bad dev build"
    has "$1"
    [[ ! -e $live ]] || fail "the refused install left files"
}
printf ' ' >>"$manifest"
install_refused "signature does not match"
cp -- "$(manifest_of "$v20")" "$manifest"
cp -- "$(archive_of "$v21")" "$archive"
install_refused "for another version"
cp -- "$(archive_of "$v20")" "$archive"
mv -- "$archive" "$archive.away"
install_refused "cannot download"
mv -- "$archive.away" "$archive"
install_dev "$live"
exits 0 "verified install of the first dev build"
lacks "without a signature"
version_is "$live_dev" ghost-cast-dev "$v20"
# After a rotation the feed can be signed by the second key in the checkout.
jq '.dev.keys |= reverse' "$live_channels" >"$copy/release/channels.json"
must "$copy/scripts/install-dev.sh" --prefix "$tmp/live-rotated"
version_is "$tmp/live-rotated/bin/ghost-cast-dev" ghost-cast-dev "$v20"
policy "$live_dev" auto
start "$live_dev"
exits 0 "first start of the published build"
expect "$live_root" "$v20" "" ""
pass "the published dev build installs only when verified"

printf 'ghost-cast-dev-linux-x86_64.json\n' >"$tmp/gh-broken"
publish_dev "$v21"
[[ $status != 0 ]] || fail "publish.sh hid a failed upload"
before=$(state "$live_root")
start "$live_dev"
exits 0 "start during a broken publish"
same "state during a broken publish" "$before" "$(state "$live_root")"
: >"$tmp/gh-broken"
for old in 8 9 10 11 12; do
    : >"$live_feed/ghost-cast-dev-0.0.0-dev.$old-linux-x86_64.tar.gz"
done
publish_dev "$v21"
exits 0 "second dev publish"
same "second publish" "$(
    uploads "$v21"
    printf 'delete-asset dev ghost-cast-dev-0.0.0-dev.%s-linux-x86_64.tar.gz --yes\n' 9 8)" "$(gh_changes)"
start "$live_dev"
exits 0 "start that finds the second build"
has "$v20"
expect "$live_root" "$v20" "" "$v21"
start "$live_dev"
exits 0 "start of the second build"
has "$v21"
expect "$live_root" "$v21" "$v20" ""
publish_dev "$v20"
exits 1 "publish of an older build"
has "older than the published $v21"
same "changes for an older build" "" "$(gh_changes)"
pass "the next dev build reaches that install, also after a failed publish"
printf 'all %s update tests passed\n' "$passed"