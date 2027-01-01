#!/usr/bin/env bash
# Publish a signed package to GitHub Releases. Run by the workflows.
set -euo pipefail
unset CDPATH

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P)"
channels="$root/release/channels.json"
target=linux-x86_64
keep=5

die() {
    printf 'publish: %s\n' "$1" >&2
    exit 1
}

usage() {
    printf 'usage: publish.sh --dir DIR [--dry-run]\n' >&2
    exit 2
}

dir=''
dry_run=0
while [[ $# -gt 0 ]]; do
    case "$1" in
        --dir)
            [[ $# -ge 2 ]] || usage
            dir="$2"
            shift 2
            ;;
        --dry-run)
            dry_run=1
            shift
            ;;
        *) usage ;;
    esac
done
[[ -n $dir ]] || usage
[[ -d $dir ]] || die "no such folder: $dir"
dir="$(cd -- "$dir" >/dev/null && pwd -P)"

found=()
for name in ghost-cast ghost-cast-dev; do
    [[ -f $dir/$name-$target.json ]] && found+=("$name")
done
[[ ${#found[@]} == 1 ]] || die "the folder must hold exactly one manifest"
app="${found[0]}"
channel=stable
[[ $app == ghost-cast-dev ]] && channel=dev
manifest="$dir/$app-$target.json"
signature="$manifest.minisig"
[[ -f $signature ]] || die "the manifest is not signed"

jq -e --arg c "$channel" '
    .[$c]
    | (.feed | type == "string" and test("\\Ahttps://[A-Za-z0-9._~:/%+-]+\\z"))
    and (.keys | type == "array" and length >= 1 and length <= 2
        and all(type == "string" and test("\\ARW[A-Za-z0-9+/]{54}\\z")))
' "$channels" >/dev/null || die "the $channel channel is not set up in release/channels.json"
keys="$(jq -r --arg c "$channel" '.[$c].keys[]' "$channels")"

verified=0
while IFS= read -r key; do
    if minisign -V -q -H -P "$key" -m "$manifest" -x "$signature" >/dev/null 2>&1; then
        verified=1
        break
    fi
done <<<"$keys"
[[ $verified == 1 ]] || die "the signature does not match any $channel public key"

jq -e --arg app "$app" --arg channel "$channel" --arg target "$target" '
    .schema == 1 and .app == $app and .channel == $channel and .target == $target
    and (.version | type == "string")
    and (.commit | type == "string" and test("\\A([0-9a-f]{40})?\\z"))
' "$manifest" >/dev/null || die "the manifest does not describe a $channel build"
version="$(jq -r '.version' "$manifest")"
[[ $("$root/scripts/version.sh" channel "$version") == "$channel" ]] ||
    die "version $version does not belong to $channel"

artifact="$app-$version-$target.tar.gz"
archive="$dir/$artifact"
[[ -f $archive ]] || die "archive not found: $artifact"
size="$(stat -c %s -- "$archive")"
sum="$(sha256sum <"$archive")"
sum="${sum%% *}"
jq -e --arg artifact "$artifact" --argjson size "$size" --arg sha256 "$sum" \
    '.artifact == $artifact and .size == $size and .sha256 == $sha256' \
    "$manifest" >/dev/null || die "the archive does not match the manifest"

if [[ $dry_run == 0 ]]; then
    [[ ${GITHUB_ACTIONS-} == true ]] || die "publishing only runs in GitHub Actions (try --dry-run)"
    [[ -n ${DEFAULT_BRANCH-} && ${GITHUB_REF-} == "refs/heads/$DEFAULT_BRANCH" ]] ||
        die "publishing only runs on the default branch"
fi

commit="$(jq -r '.commit' "$manifest")"
commit="${commit:-${GITHUB_SHA-}}"
at=()
[[ -n $commit ]] && at=(--target "$commit")

# gh picks the repository from the current folder.
cd -- "$root"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp"' EXIT

run() {
    if [[ $dry_run == 1 ]]; then
        printf '%q ' "$@"
        printf '\n'
    else
        "$@" >&2
    fi
}

# Sets `assets`. Returns 1 only when the release is missing; other errors stop.
assets=''
release_assets() {
    if assets="$(gh release view "$1" --json assets --jq '.assets[].name' 2>"$tmp/error")"; then
        return 0
    fi
    if grep -q -i 'release not found' "$tmp/error"; then
        return 1
    fi
    cat -- "$tmp/error" >&2
    die "cannot read release $1"
}

publish_dev() {
    local number="${version##*.}" published old name
    local create=(gh release create dev --prerelease --latest=false "${at[@]}"
        --title 'Ghost Cast Dev' --notes 'Rolling development build.')

    if [[ $dry_run == 1 ]]; then
        printf '# only when the dev release is missing\n'
        run "${create[@]}"
    elif release_assets dev; then
        if grep -q -x -F -- "$app-$target.json" <<<"$assets"; then
            gh release download dev --pattern "$app-$target.json" --dir "$tmp/published" >&2
            published="$(jq -r '.version' "$tmp/published/$app-$target.json")"
            [[ $published =~ ^0\.0\.0-dev\.[1-9][0-9]{0,8}$ ]] ||
                die "cannot read the published dev version"
            ((number >= ${published##*.})) ||
                die "$version is older than the published $published"
        fi
    else
        run "${create[@]}"
    fi

    # The manifest goes last, so it never points at a missing file.
    run gh release upload dev "$archive" --clobber
    run gh release upload dev "$signature" --clobber
    run gh release upload dev "$manifest" --clobber
    run gh release edit dev --draft=false --prerelease --latest=false \
        --notes "Rolling development build $version${commit:+ from $commit}."

    if [[ $dry_run == 1 ]]; then
        printf '# then delete all but the %s newest archives\n' "$keep"
        return 0
    fi
    release_assets dev || die "the dev release disappeared"
    old="$(sed -n -E "s/^$app-0\\.0\\.0-dev\\.([1-9][0-9]*)-$target\\.tar\\.gz\$/\\1/p" <<<"$assets" |
        sort -r -n | tail -n "+$((keep + 1))")"
    for name in $old; do
        [[ $name == "$number" ]] && continue
        run gh release delete-asset dev "$app-0.0.0-dev.$name-$target.tar.gz" --yes
    done
}

# The new release becomes latest, so it must not be lower than the one it replaces.
require_above_latest() {
    local latest i
    local -a old new
    if ! latest="$(gh release view --json tagName --jq '.tagName' 2>"$tmp/error")"; then
        grep -q -i 'release not found' "$tmp/error" && return 0
        cat -- "$tmp/error" >&2
        die "cannot read the latest release"
    fi
    [[ $latest =~ ^v(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})$ ]] ||
        die "cannot read the version of the latest release: $latest"
    old=("${BASH_REMATCH[@]:1}")
    IFS=. read -r -a new <<<"$version"
    for i in 0 1 2; do
        ((new[i] > old[i])) && return 0
        ((new[i] < old[i])) && break
    done
    die "$version is not higher than the latest release $latest"
}

publish_stable() {
    local tag="v$version" refs
    if [[ $dry_run == 0 ]]; then
        require_above_latest
        refs="$(gh api "repos/{owner}/{repo}/git/matching-refs/tags/$tag" --jq '.[].ref')"
        if grep -q -x -F -- "refs/tags/$tag" <<<"$refs"; then
            die "tag $tag already exists"
        fi
        if release_assets "$tag"; then
            die "release $tag already exists (delete it first if it is a failed draft)"
        fi
    fi
    run gh release create "$tag" "$archive" "$signature" "$manifest" \
        --draft "${at[@]}" --title "Ghost Cast $version" --notes "Ghost Cast $version."
    run gh release edit "$tag" --draft=false --latest
}

"publish_$channel"
