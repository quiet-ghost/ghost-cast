#!/usr/bin/env bash
# Installs, replaces or removes one channel of Ghost Cast under a prefix.
set -euo pipefail

TARGET='linux-x86_64'
NUMBER='(0|[1-9][0-9]{0,8})'
STABLE_RE="^$NUMBER\.$NUMBER\.$NUMBER$"
DEV_RE='^0\.0\.0-dev\.[1-9][0-9]{0,8}$'
KEY_RE='^RW[A-Za-z0-9+/]{54}$'
MAX_SIZE=1073741824

usage() {
  cat <<'TEXT'
Usage:
  install.sh --package TAR --manifest M --key PUBKEY [--signature S] [--prefix DIR]
  install.sh --package TAR --unsigned [--prefix DIR]
  install.sh --uninstall APP [--prefix DIR]

APP is ghost-cast or ghost-cast-dev. The signature defaults to M.minisig.
The prefix defaults to ~/.local.
TEXT
}

die() {
  printf 'install.sh: %s\n' "$1" >&2
  exit 1
}

bad_usage() {
  printf 'install.sh: %s\n' "$1" >&2
  usage >&2
  exit 2
}

need() {
  local tool
  for tool in "$@"; do
    command -v "$tool" >/dev/null || die "$tool is not installed."
  done
}

work=''
staging=''
displaced='' # the version folder whose old copy is parked in staging
cleanup() {
  if [[ -n $displaced && ! -e $displaced && ! -L $displaced && (-e $staging/old || -L $staging/old) ]]; then
    if ! mv -T -- "$staging/old" "$displaced"; then
      printf 'install.sh: the old files are left in %s\n' "$staging/old" >&2
      staging=''
    fi
  fi
  [[ -z $work ]] || rm -rf -- "$work"
  [[ -z $staging ]] || rm -rf -- "$staging"
}
trap cleanup EXIT

# Prints the channel a version belongs to; fails for anything that is not a release.
channel_of() {
  if [[ $1 =~ $DEV_RE ]]; then
    printf 'dev\n'
  elif [[ $1 =~ $STABLE_RE && $1 != 0.0.0 ]]; then
    printf 'stable\n'
  else
    return 1
  fi
}

app_of() {
  case $1 in
    dev) printf 'ghost-cast-dev\n' ;;
    stable) printf 'ghost-cast\n' ;;
  esac
}

read_state() {
  local version=''
  [[ -f $root/$1 ]] || return 0
  IFS= read -r -n 64 version <"$root/$1" || true
  if channel_of "$version" >/dev/null; then
    printf '%s\n' "$version"
  fi
}

write_state() {
  local name=$1 temp=$root/.$1.tmp.$$
  shift
  if (($#)); then
    printf '%s\n' "$@" >"$temp"
  else
    : >"$temp"
  fi
  sync -- "$temp"
  mv -fT -- "$temp" "$root/$name"
  sync -- "$root"
}

unreject() {
  local line=''
  local -a list=()
  [[ -f $root/rejected ]] || return 0
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line == "$1" ]] || list+=("$line")
  done <"$root/rejected"
  write_state rejected ${list[@]+"${list[@]}"}
}

# Both locks stay held until the script ends.
lock_root() {
  exec 9>>"$root/run.lock"
  flock -n -x 9 || die "$app is running. Close it and try again."
  exec 8>>"$root/update.lock"
  flock -n -x 8 || die "An update of $app is running. Try again when it is done."
}

place() {
  local mode=$1 source=$2 dest=$3
  mkdir -p -- "${dest%/*}"
  install -m "$mode" -- "$source" "$dest.tmp.$$"
  mv -fT -- "$dest.tmp.$$" "$dest"
}

# True when the folder already holds the files we are about to install.
same_files() {
  local file want have
  [[ -d $2 && ! -L $2 && -x $2/$app && -x $2/launcher ]] || return 1
  for file in "$app" launcher "$app.desktop" icon.png LICENSE; do
    [[ -f $2/$file && ! -L $2/$file ]] || return 1
    want=$(sha256sum <"$1/$file") || return 1
    have=$(sha256sum <"$2/$file") || return 1
    [[ $want == "$have" ]] || return 1
  done
}

# Quotes a path for an Exec key: first as an argument, then as a desktop entry string.
exec_quote() {
  local text=$1 slash=\\
  text=${text//"$slash"/"$slash$slash$slash$slash"}
  text=${text//'"'/"$slash$slash\""}
  text=${text//'`'/"$slash$slash\`"}
  text=${text//'$'/"$slash$slash\$"}
  text=${text//'%'/'%%'}
  printf '"%s"\n' "$text"
}

# Checks the signature first, then holds the archive to what the manifest says.
verify_release() {
  local fields m_app m_channel m_target m_version m_artifact m_size m_sha size sha

  need minisign jq
  cp -- "$manifest" "$work/manifest.json"
  cp -- "$signature" "$work/manifest.minisig"
  minisign -V -q -H -P "$key" -m "$work/manifest.json" -x "$work/manifest.minisig" >/dev/null ||
    die "The manifest signature does not match the key."

  fields=$(jq -rs '
    if length == 1 and (.[0] | type) == "object" then .[0] else error("not one object") end
    | if .schema == 1
        and ([.app, .channel, .target, .version, .artifact, .sha256] | all(type == "string"))
        and (.size | type) == "number"
      then [.app, .channel, .target, .version, .artifact, .size, .sha256] | @tsv
      else error("wrong fields")
      end
  ' "$work/manifest.json") || die "The manifest is not valid."
  IFS=$'\t' read -r m_app m_channel m_target m_version m_artifact m_size m_sha <<<"$fields"

  [[ $m_app == "$app" && $m_channel == "$channel" ]] || die "The manifest is for another app or channel."
  [[ $m_target == "$TARGET" ]] || die "The manifest is for another platform."
  [[ $m_version == "$version" ]] || die "The manifest is for another version."
  [[ $m_artifact == "$app-$version-$TARGET.tar.gz" && ${package##*/} == "$m_artifact" ]] ||
    die "The package file name does not match the manifest."
  if [[ ! $m_size =~ ^[1-9][0-9]{0,9}$ ]] || ((m_size > MAX_SIZE)); then
    die "The manifest size is not valid."
  fi
  size=$(stat -c %s -- "$work/package.tar.gz")
  [[ $size == "$m_size" ]] || die "The package size does not match the manifest."
  [[ $m_sha =~ ^[0-9a-f]{64}$ ]] || die "The manifest checksum is not valid."
  sha=$(sha256sum <"$work/package.tar.gz")
  [[ ${sha%% *} == "$m_sha" ]] || die "The package checksum does not match the manifest."
}

# Sets app, version and channel from the archive; refuses any member outside the allowlist.
read_members() {
  local top name line file
  local -a names=()
  local -A seen=()

  LC_ALL=C tar --list --gzip --force-local --file "$work/package.tar.gz" >"$work/names" ||
    die "The package cannot be read."
  LC_ALL=C tar --list --verbose --gzip --force-local --file "$work/package.tar.gz" >"$work/types" ||
    die "The package cannot be read."
  while IFS= read -r line; do
    [[ $line == [-d]* ]] || die "The package holds a link or special file."
  done <"$work/types"

  mapfile -t names <"$work/names"
  ((${#names[@]})) || die "The package is empty."
  top=${names[0]%%/*}
  [[ $top =~ ^(ghost-cast|ghost-cast-dev)-([0-9][0-9a-z.-]*)$ ]] || die "This is not a Ghost Cast package."
  app=${BASH_REMATCH[1]}
  version=${BASH_REMATCH[2]}
  channel=$(channel_of "$version") || die "The package version is not valid."
  [[ $app == "$(app_of "$channel")" ]] || die "The package name and version disagree."

  for name in "${names[@]}"; do
    case $name in
      "$top/" | "$top/$app" | "$top/launcher" | "$top/$app.desktop" | "$top/icon.png" | "$top/LICENSE") ;;
      *) die "The package holds an unexpected file." ;;
    esac
    [[ -z ${seen["$name"]:-} ]] || die "The package holds a file twice."
    seen["$name"]=1
  done
  for file in "$app" launcher "$app.desktop" icon.png LICENSE; do
    [[ -n ${seen["$top/$file"]:-} ]] || die "The package is missing $file."
  done
}

install_package() {
  local new dest output file old line quoted

  need tar flock timeout sha256sum
  [[ -f $package ]] || die "Package not found: $package"
  work=$(mktemp -d)
  # Work on a private copy, so what is checked is what gets unpacked.
  cp -- "$package" "$work/package.tar.gz"
  read_members
  if ((!unsigned)); then
    verify_release
  fi

  root=$prefix/lib/$app
  mkdir -p -- "$root"
  chmod 0700 -- "$root"
  lock_root

  rm -rf -- "$root/staging"
  staging=$root/staging
  new=$staging/new
  mkdir -p -- "$new" "$root/versions"
  tar --extract --gzip --force-local --file "$work/package.tar.gz" --directory "$new" \
    --strip-components=1 --no-same-owner --no-same-permissions
  for file in "$app" launcher "$app.desktop" icon.png LICENSE; do
    [[ -f $new/$file && ! -L $new/$file ]] || die "The package is missing $file."
  done
  chmod 0755 -- "$new" "$new/$app" "$new/launcher"
  chmod 0644 -- "$new/$app.desktop" "$new/icon.png" "$new/LICENSE"

  output=$(timeout -k 2 10 "$new/$app" --version </dev/null 8>&- 9>&- && printf x) ||
    die "The program does not run on this machine."
  [[ $output == "$app $version $TARGET"$'\n'x ]] || die "The program reports another identity."
  sync -- "$new/$app" "$new/launcher" "$new/$app.desktop" "$new/icon.png" "$new/LICENSE" "$new"

  dest=$root/versions/$version
  if ! same_files "$new" "$dest"; then
    if [[ -e $dest || -L $dest ]]; then
      displaced=$dest
      mv -T -- "$dest" "$staging/old"
    fi
    mv -T -- "$new" "$dest"
    displaced=''
  fi
  sync -- "$root/versions"

  old=$(read_state current)
  if [[ -n $old && $old != "$version" && -x $root/versions/$old/$app ]]; then
    write_state previous "$old"
  fi
  # Cleared before the switch, so a staged version can never replace this one.
  rm -f -- "$root/trial" "$root/pending"
  sync -- "$root"
  unreject "$version"
  write_state current "$version"

  quoted=$(exec_quote "$prefix/bin/$app")
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line//@EXEC@/"$quoted"}
    printf '%s\n' "$line"
  done <"$dest/$app.desktop" >"$work/$app.desktop"

  # A whole line is rewritten, so no character in the path is special.
  printf -v quoted '%q' "$root"
  while IFS= read -r line || [[ -n $line ]]; do
    [[ $line != 'ROOT=@ROOT@' ]] || line=ROOT=$quoted
    printf '%s\n' "$line"
  done <"$dest/launcher" >"$work/launcher"

  place 0755 "$work/launcher" "$prefix/bin/$app"
  place 0644 "$dest/icon.png" "$prefix/share/icons/hicolor/512x512/apps/$app.png"
  place 0644 "$work/$app.desktop" "$prefix/share/applications/$app.desktop"

  if ((unsigned)); then
    printf 'install.sh: installed without a signature check.\n' >&2
  fi
  printf 'Installed %s %s. Start it with %s\n' "$app" "$version" "$prefix/bin/$app"
}

# A relative XDG value is ignored.
user_dir() {
  local value=${!1:-}
  if [[ $value != /* ]]; then
    value=${HOME:-\~}/$2
  fi
  printf '%s/%s\n' "${value%/}" "$app"
}

uninstall_app() {
  root=$prefix/lib/$app
  if [[ -d $root ]]; then
    need flock
    lock_root
  fi
  rm -f -- "$prefix/bin/$app" \
    "$prefix/share/applications/$app.desktop" \
    "$prefix/share/icons/hicolor/512x512/apps/$app.png"
  if [[ -d $root ]]; then
    rm -rf -- "$root/versions" "$root/staging"
    rm -f -- "$root/current" "$root/previous" "$root/pending" "$root/trial" "$root/rejected" \
      "$root/run.lock" "$root/update.lock" "$root"/.*.tmp.*
    rmdir -- "$root" 2>/dev/null || printf 'Left %s: it holds other files.\n' "$root"
  fi
  printf 'Removed %s. Your settings and data stay in:\n' "$app"
  printf '  %s\n' "$(user_dir XDG_CONFIG_HOME .config)" \
    "$(user_dir XDG_DATA_HOME .local/share)" \
    "$(user_dir XDG_STATE_HOME .local/state)"
}

package=''
manifest=''
key=''
signature=''
prefix=''
uninstall=''
unsigned=0

while (($#)); do
  case $1 in
    --package | --manifest | --key | --signature | --prefix | --uninstall)
      [[ -n ${2:-} ]] || bad_usage "$1 needs a value."
      case $1 in
        --package) package=$2 ;;
        --manifest) manifest=$2 ;;
        --key) key=$2 ;;
        --signature) signature=$2 ;;
        --prefix) prefix=$2 ;;
        --uninstall) uninstall=$2 ;;
      esac
      shift 2
      ;;
    --unsigned)
      unsigned=1
      shift
      ;;
    --help | -h)
      usage
      exit 0
      ;;
    *) bad_usage "Unknown argument: $1" ;;
  esac
done

if [[ -z $prefix ]]; then
  [[ ${HOME:-} == /* ]] || die "HOME is not set. Pass --prefix."
  prefix=$HOME/.local
fi
[[ $prefix != *[[:cntrl:]]* ]] || die "The prefix holds control characters."
prefix=$(realpath -m -s -- "$prefix")
prefix=${prefix%/}

if [[ -n $uninstall ]]; then
  if [[ -n $package$manifest$key$signature ]] || ((unsigned)); then
    bad_usage "--uninstall takes only --prefix."
  fi
  [[ $uninstall == ghost-cast || $uninstall == ghost-cast-dev ]] ||
    bad_usage "APP must be ghost-cast or ghost-cast-dev."
  app=$uninstall
  uninstall_app
  exit 0
fi

[[ -n $package ]] || bad_usage "--package is required."
if ((unsigned)); then
  [[ -z $manifest$key$signature ]] || bad_usage "--unsigned cannot be used with a manifest, key or signature."
else
  [[ -n $manifest && -n $key ]] || bad_usage "Pass --manifest and --key, or --unsigned."
  [[ $key =~ $KEY_RE ]] || die "The key is not a minisign public key."
  signature=${signature:-$manifest.minisig}
fi
install_package
