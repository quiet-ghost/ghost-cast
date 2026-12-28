#!/usr/bin/env bash
# Build one release archive and its unsigned manifest.
set -euo pipefail
unset CDPATH

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P)"
target=linux-x86_64

die() {
    printf 'package: %s\n' "$1" >&2
    exit 1
}

usage() {
    printf 'usage: package.sh --version V --out DIR [--channels FILE] [--commit SHA]\n' >&2
    exit 2
}

version=''
out=''
channels="$root/release/channels.json"
explicit_channels=0
commit=''
while [[ $# -gt 0 ]]; do
    [[ $# -ge 2 ]] || usage
    case "$1" in
        --version) version="$2" ;;
        --out) out="$2" ;;
        --channels)
            channels="$2"
            explicit_channels=1
            ;;
        --commit) commit="$2" ;;
        *) usage ;;
    esac
    shift 2
done
[[ -n $version && -n $out ]] || usage

channel="$("$root/scripts/version.sh" channel "$version")"
case "$channel" in
    stable)
        app=ghost-cast
        title='Ghost Cast'
        ;;
    dev)
        app=ghost-cast-dev
        title='Ghost Cast Dev'
        ;;
    *) die "unknown channel: $channel" ;;
esac

[[ -z $commit || $commit =~ ^[0-9a-f]{40}$ ]] || die "--commit must be 40 lower-case hex digits"
epoch="${SOURCE_DATE_EPOCH:-0}"
[[ $epoch =~ ^[0-9]+$ ]] || die "SOURCE_DATE_EPOCH must be a number"

[[ -f $channels ]] || die "channels file not found: $channels"
jq -e --arg c "$channel" '
    .[$c]
    | (.feed | type == "string")
    and (.keys | type == "array" and length <= 2
        and all(type == "string" and test("\\ARW[A-Za-z0-9+/]{54}\\z")))
' "$channels" >/dev/null || die "bad $channel entry in $channels (need a feed and at most 2 minisign public keys)"
feed="$(jq -r --arg c "$channel" '.[$c].feed' "$channels")"
keys="$(jq -r --arg c "$channel" '.[$c].keys | join(" ")' "$channels")"

# The feed goes into a source string, so only plain URL characters pass.
if [[ -n $feed ]]; then
    [[ $feed =~ ^(https|file)://[A-Za-z0-9._~:/%+-]+$ && $feed != */ ]] ||
        die "feed must be a plain https:// URL without a trailing slash"
    [[ $feed == https://* || $explicit_channels == 1 ]] ||
        die "a file:// feed needs an explicit --channels"
fi
if [[ -n $feed && -z $keys ]] || [[ -z $feed && -n $keys ]]; then
    die "set both the feed and the keys for $channel, or neither"
fi

launcher="$root/packaging/linux/launcher.sh"
desktop="$root/packaging/linux/app.desktop"
icon="$root/assets/icon.png"
license="$root/LICENSE"
for file in "$root/package.blood" "$launcher" "$desktop" "$icon" "$license"; do
    [[ -f $file ]] || die "missing file: $file"
done

tmp_made="$(mktemp -d)"
trap 'rm -rf -- "$tmp_made"' EXIT
tmp="$(cd -- "$tmp_made" >/dev/null && pwd -P)"

src="$tmp/source"
mkdir -p -- "$src/src"
cp -- "$root/package.blood" "$src/package.blood"
for file in "$root"/src/*.blood; do
    [[ $file == *_tests.blood ]] && continue
    cp -- "$file" "$src/src/"
done
cat >"$src/src/build.blood" <<EOF
namespace ghost_cast

pub const BUILD_VERSION: str = "$version"
pub const BUILD_FEED: str = "$feed"
pub const BUILD_KEYS: str = "$keys"
EOF

program="$tmp/$app"
printf 'package: building %s %s\n' "$app" "$version" >&2
(cd -- "$src" && blood build --release -o "$program") >&2
[[ -f $program ]] || die "the build made no program"

status=0
grep -q -a -F -e /home/ -e "$root" -e "$tmp" -e "$tmp_made" -- "$program" || status=$?
[[ $status == 1 ]] || die "the program contains a local path; not packaging it"

name="$app-$version"
tree="$tmp/tree/$name"
mkdir -p -- "$tree"
chmod 0755 "$tree"
install -m 0755 -- "$program" "$tree/$app"
sed "s/@APP@/$app/g" "$launcher" >"$tree/launcher"
sed -e "s/@APP@/$app/g" -e "s/@NAME@/$title/g" "$desktop" >"$tree/$app.desktop"
install -m 0644 -- "$icon" "$tree/icon.png"
install -m 0644 -- "$license" "$tree/LICENSE"
chmod 0755 "$tree/launcher"
chmod 0644 "$tree/$app.desktop"

artifact="$name-$target.tar.gz"
tar --create --format=gnu --sort=name --owner=0 --group=0 --numeric-owner \
    --mtime="@$epoch" --directory="$tmp/tree" -- "$name" |
    gzip -n >"$tmp/$artifact"

expected="$(printf '%s\n' "$name/" "$name/$app" "$name/$app.desktop" "$name/LICENSE" "$name/icon.png" "$name/launcher" | LC_ALL=C sort)"
members="$(tar --list --gzip --file "$tmp/$artifact" | LC_ALL=C sort)"
[[ $members == "$expected" ]] || die "the archive holds unexpected files"

size="$(stat -c %s -- "$tmp/$artifact")"
sum="$(sha256sum <"$tmp/$artifact")"
sum="${sum%% *}"
manifest_name="$app-$target.json"
jq -n -c \
    --arg app "$app" --arg channel "$channel" --arg target "$target" \
    --arg version "$version" --arg commit "$commit" --arg artifact "$artifact" \
    --argjson size "$size" --arg sha256 "$sum" \
    '{schema: 1, app: $app, channel: $channel, target: $target, version: $version,
      commit: $commit, artifact: $artifact, size: $size, sha256: $sha256}' \
    >"$tmp/$manifest_name"

mkdir -p -- "$out"
out="$(cd -- "$out" >/dev/null && pwd -P)"
# A signature left by an earlier run would not match the new manifest.
rm -f -- "$out/$manifest_name.minisig"
cp -- "$tmp/$artifact" "$out/$artifact"
cp -- "$tmp/$manifest_name" "$out/$manifest_name"
printf '%s\n' "$out/$artifact" "$out/$manifest_name"
