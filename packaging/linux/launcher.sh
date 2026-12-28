#!/usr/bin/env bash
# Starts the installed program. Versions are switched only while none is running.
# No set -e: whatever fails on the way, a usable version should still start.
set -u
set +o posix # a lock file that cannot be opened must not end the script

APP='@APP@'
VERSION_RE='^(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})(-dev\.[1-9][0-9]{0,8})?$'

# install.sh fills in the install folder, so links to the launcher don't matter.
ROOT=@ROOT@

note() {
  printf '%s: %s\n' "$APP" "$1" >&2
}

valid() {
  [[ $1 =~ $VERSION_RE ]]
}

# Prints the version in a state file, or nothing when it is absent or damaged.
read_state() {
  local version=''
  [[ -f $ROOT/$1 ]] || return 0
  IFS= read -r -n 64 version 2>/dev/null <"$ROOT/$1"
  valid "$version" && printf '%s\n' "$version"
}

usable() {
  [[ -n $1 && -f $ROOT/versions/$1/$APP && -x $ROOT/versions/$1/$APP ]]
}

# Syncing before and after the rename keeps the order of writes across a power cut.
write_state() {
  local target=$ROOT/$1 temp=$ROOT/.$1.tmp.$$
  shift
  if ! { printf '%s\n' "$@" >"$temp" && sync -- "$temp" && mv -fT -- "$temp" "$target"; } 2>/dev/null; then
    rm -f -- "$temp" 2>/dev/null
    return 1
  fi
  sync -- "$ROOT" 2>/dev/null
  return 0
}

remove_state() {
  rm -f -- "$ROOT/$1" 2>/dev/null
  sync -- "$ROOT" 2>/dev/null
}

reject() {
  local line=''
  local -a list=()
  if [[ -f $ROOT/rejected ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
      if valid "$line" && [[ $line != "$1" ]]; then
        list+=("$line")
      fi
    done 2>/dev/null <"$ROOT/rejected"
  fi
  list+=("$1")
  write_state rejected "${list[@]}"
}

# A new version gets two starts to confirm itself before we go back.
check_trial() {
  local current previous tried='' starts=''
  [[ -f $ROOT/trial ]] || return 0
  read -r -n 64 tried starts _ 2>/dev/null <"$ROOT/trial"
  current=$(read_state current)
  if [[ -z $current || $tried != "$current" ]]; then
    remove_state trial
    return 0
  fi
  [[ $starts =~ ^[0-9]{1,8}$ ]] || starts=1
  previous=$(read_state previous)
  if ((10#$starts >= 2)) && [[ $previous != "$current" ]] && usable "$previous"; then
    note "$current never finished starting. Going back to $previous."
    reject "$current"
    write_state current "$previous" || return 0
    remove_state previous
    remove_state trial
  else
    write_state trial "$current $((10#$starts + 1))"
  fi
}

# The locks are closed so nothing the probe leaves behind can hold them.
probe() {
  local output
  usable "$1" || return 1
  output=$(timeout -k 2 10 "$ROOT/versions/$1/$APP" --version </dev/null 2>/dev/null 8>&- 9>&- && printf x) || return 1
  [[ $output == "$APP $1 linux-x86_64"$'\n'x ]]
}

# True while the current version still has to prove itself and there is a way back.
on_trial() {
  local current previous tried=''
  [[ -f $ROOT/trial ]] || return 1
  read -r -n 64 tried _ 2>/dev/null <"$ROOT/trial"
  current=$(read_state current)
  previous=$(read_state previous)
  [[ -n $current && $tried == "$current" && $previous != "$current" ]] && usable "$previous"
}

apply_pending() {
  local current pending
  pending=$(read_state pending)
  [[ -n $pending ]] || return 0
  current=$(read_state current)
  if [[ $pending == "$current" ]]; then
    remove_state pending
    return 0
  fi
  # A newer version waits, so the known good one stays. A rollback to that one does not.
  if on_trial && [[ $pending != "$(read_state previous)" ]]; then
    return 0
  fi
  # Without a working timeout the new version cannot be judged, so keep it for later.
  timeout 10 true 2>/dev/null || return 0
  if ! probe "$pending"; then
    note "$pending does not run. Keeping the current version."
    reject "$pending"
    remove_state pending
    return 0
  fi
  # This order survives a power cut between any two steps.
  if usable "$current"; then
    write_state previous "$current" || return 0
  fi
  write_state trial "$pending 1" || return 0
  write_state current "$pending" || return 0
  remove_state pending
}

prune() {
  local current previous pending dir name
  current=$(read_state current)
  # A damaged current must not cost us the versions we could still run.
  usable "$current" || return 0
  previous=$(read_state previous)
  pending=$(read_state pending)
  for dir in "$ROOT"/versions/*; do
    name=${dir##*/}
    valid "$name" || continue
    [[ $name != "$current" && $name != "$previous" && $name != "$pending" ]] || continue
    rm -rf -- "$ROOT/versions/$name" 2>/dev/null
  done
}

# Sets PROGRAM to the version to run, or exits when there is none.
choose_program() {
  local current previous
  current=$(read_state current)
  if usable "$current"; then
    PROGRAM=$ROOT/versions/$current/$APP
    return
  fi
  previous=$(read_state previous)
  if usable "$previous"; then
    note "The current version is missing or damaged. Starting $previous."
    PROGRAM=$ROOT/versions/$previous/$APP
    return
  fi
  note "No usable version in $ROOT. Reinstall with install.sh and a release package."
  exit 1
}

# Commands never switch versions, count a trial or check for updates.
if (($#)); then
  choose_program
  exec "$PROGRAM" "$@"
fi

# fd 9 marks the app as running: exclusive while switching, then shared for its whole life.
if { exec 9>>"$ROOT/run.lock"; } 2>/dev/null; then
  if flock -n -x 9 2>/dev/null; then
    # A rollback must not wait for a slow download, so it does not need update.lock.
    check_trial
    if { exec 8>>"$ROOT/update.lock"; } 2>/dev/null; then
      if flock -w 1 -x 8 2>/dev/null; then
        apply_pending
        prune
      fi
      exec 8>&-
    fi
  fi
  flock -s -w 60 -E 75 9 2>/dev/null
  # 75 means the lock is still taken. Other failures must not keep the app from starting.
  if (($? == 75)); then
    note "Another start or install is still busy. Try again in a moment."
    exit 1
  fi
fi

choose_program
setsid -f "$PROGRAM" update --background </dev/null >/dev/null 2>&1 8>&- 9>&-
exec "$PROGRAM" 8>&-
