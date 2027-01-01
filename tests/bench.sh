#!/usr/bin/env bash
# End-to-end test of the ghost-bench program with synthetic input only: spawned
# shell processes, a fake nvidia-smi and generated clips. Writes only inside one temp folder.
# shellcheck disable=SC2016 # $names in single quotes belong to jq and child shells
set -euo pipefail
set -E
unset CDPATH

root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." >/dev/null && pwd -P)
export LC_ALL=C

for tool in blood jq setsid timeout getconf awk sha256sum; do
    if ! command -v "$tool" >/dev/null; then
        printf 'bench test: %s is not installed\n' "$tool" >&2
        exit 1
    fi
done

tmp=$(mktemp -d)
tmp=$(cd -- "$tmp" >/dev/null && pwd -P)
declare -A live=()
stop() { # PID: kills the whole group it leads
    kill -KILL -- "-$1" 2>/dev/null || kill -KILL "$1" 2>/dev/null || true
    wait "$1" 2>/dev/null || true
    unset "live[$1]"
}
cleanup() {
    trap - ERR
    local pid
    for pid in "${!live[@]}"; do stop "$pid"; done
    rm -rf -- "$tmp"
}
trap cleanup EXIT

bench="$tmp/ghost-bench"
out="$tmp/out"
err="$tmp/err"
status=0
passed=0

fail() {
    trap - ERR
    printf 'FAIL bench case %s: %s\n' "$((passed + 1))" "$1" >&2
    local file
    for file in "$out" "$err"; do
        if [[ -s $file ]]; then
            printf -- '--- last %s ---\n' "${file##*/}" >&2
            cat -- "$file" >&2
        fi
    done
    exit 1
}
trap 'fail "line $LINENO: $BASH_COMMAND"' ERR

pass() {
    passed=$((passed + 1))
    printf 'ok %s %s\n' "$passed" "$1"
}

run() {
    status=0
    timeout 60 "$@" >"$out" 2>"$err" </dev/null || status=$?
}

exits() { # CODE WHAT
    [[ $status == "$1" ]] || fail "$2: expected exit $1, got $status"
}

explains() { # the last error is in the tool's form
    grep -q '^ghost-bench: ' "$err" || fail "no 'ghost-bench: <why>' on stderr"
}

has() { # TEXT: the last output holds it
    grep -q -F -- "$1" "$out" || fail "output lacks: $1"
}

json() { # FILE FILTER: the filter is true
    jq -e "$2" "$1" >/dev/null || fail "${1#"$tmp"/} does not satisfy $2: $(cat -- "$1")"
}

spawn() { # COMMAND...: starts it in its own group and sets $target
    setsid "$@" >/dev/null 2>&1 </dev/null &
    target=$!
    live[$target]=1
}

rows() { # RUN
    awk 'NR > 1' "$1/samples.csv" | wc -l
}

mean_cpu() { # RUN
    awk -F, 'NR > 1 { s += $3; n++ } END { printf "%d", n ? s / n : -1 }' "$1/samples.csv"
}

snapshot() { # DIR
    find "$1" -type f -exec sha256sum {} + | sort
}

(cd "$root/benchmarks" && blood build --dev -o "$bench") >&2

workload="$tmp/workload.json"
cat >"$workload" <<'JSON'
{
  "id": "tiny",
  "width": 320,
  "height": 180,
  "fps": 30,
  "source": "marker clip",
  "crop": "none",
  "overlay": "one image",
  "audio": "one stereo track",
  "video_encoder": "x264",
  "audio_encoder": "aac",
  "container": "mp4"
}
JSON

# A fake nvidia-smi with one GPU. pmon reports whichever pid is in the file beside it.
stubs="$tmp/stubs"
broken="$tmp/broken"
bare="$tmp/bare"
mkdir -p -- "$stubs" "$broken" "$bare"
cat >"$stubs/nvidia-smi" <<'SH'
#!/bin/sh
case "$*" in
    *"-i "[1-9]*)
        echo 'No devices were found'
        exit 6
        ;;
    *--query-gpu=index,name,driver_version,memory.total*) echo '0, Bench GPU, 1.2.3, 8192' ;;
    *--query-gpu=utilization.gpu,utilization.encoder,memory.used*) echo '37, 12, 900' ;;
    "pmon -i 0 -s um -c 1")
        read -r pid <"${0%/*}/pid" || pid=1
        echo '# gpu         pid   type     sm    mem    enc    dec    jpg    ofa     fb   ccpm    command'
        echo '# Idx           #    C/G      %      %      %      %      %      %     MB     MB    name'
        echo "    0    $pid     G     21      4      9      -      -      -    256      0    bench"
        ;;
    *) exit 2 ;;
esac
SH
printf '#!/bin/sh\necho "driver not loaded" >&2\nexit 9\n' >"$broken/nvidia-smi"
chmod 0755 "$stubs/nvidia-smi" "$broken/nvidia-smi"
ln -s -- "$(command -v getconf)" "$bare/getconf"
export PATH="$stubs:$PATH"

sample() { # PID RUN OPTIONS...
    local pid=$1 dir=$2
    shift 2
    printf '%s\n' "$pid" >"$stubs/pid"
    run "$bench" sample --pid "$pid" --app bench-app --app-version 1.0 --phase recording \
        --workload "$workload" --out "$dir" --settle 0 "$@"
}

busy_run="$tmp/run-busy"
idle_run="$tmp/run-idle"
spawn bash -c 'while :; do :; done' bench-secret-command
busy=$target
sample "$busy" "$busy_run" --seconds 3 --interval-ms 500
exits 0 "sampling a busy loop"
stop "$busy"
spawn sleep 60
sample "$target" "$idle_run" --seconds 2 --interval-ms 500
exits 0 "sampling a sleep"
stop "$target"
json "$busy_run/run.json" '.ended == "complete" and .phase == "recording" and .app == "bench-app"'
json "$busy_run/run.json" '.workload.id == "tiny" and .gpu.index == 0 and .gpu.name == "Bench GPU"'
skipped=$(jq .skipped_samples "$busy_run/run.json")
count=$(rows "$busy_run")
((count >= 4 && count + skipped == 6)) || fail "3 s at 500 ms gave $count rows and $skipped skipped"
gpu_cells=$(awk -F, 'NR > 1' "$busy_run/samples.csv" | cut -d, -f6-11 | sort -u)
[[ $gpu_cells == '37.0,12.0,900.0,21.0,9.0,256.0' ]] || fail "GPU cells: $gpu_cells"
busy_cpu=$(mean_cpu "$busy_run")
idle_cpu=$(mean_cpu "$idle_run")
((busy_cpu > 40 && idle_cpu >= 0 && idle_cpu < 10)) || fail "cpu_pct busy $busy_cpu, idle $idle_cpu"
pass "samples a process: rows, CPU and GPU cells"

spawn bash -c 'bash -c "while :; do :; done" & wait'
child_run="$tmp/run-child"
sample "$target" "$child_run" --seconds 2 --interval-ms 500
exits 0 "sampling a shell with a busy child"
stop "$target"
child_cpu=$(mean_cpu "$child_run")
((child_cpu > 40)) || fail "the child's CPU was not counted: $child_cpu"
awk -F, 'NR > 1 && $2 < 2 { bad = 1 } END { exit bad }' "$child_run/samples.csv" ||
    fail "the child was not counted as a process"
pass "counts the CPU of the target's children"

spawn sleep 60
for kind in missing failing; do
    dir="$tmp/run-$kind"
    case $kind in
        missing) path=$bare ;;
        failing) path="$broken:$PATH" ;;
    esac
    run env PATH="$path" "$bench" sample --pid "$target" --app bench-app --app-version 1.0 \
        --phase idle --workload "$workload" --out "$dir" --settle 0 --seconds 1 --interval-ms 500
    exits 0 "sampling with a $kind nvidia-smi"
    (($(rows "$dir") >= 1)) || fail "no rows with a $kind nvidia-smi"
    gpu_cells=$(awk -F, 'NR > 1' "$dir/samples.csv" | cut -d, -f6-11 | sort -u)
    [[ $gpu_cells == ',,,,,' ]] || fail "GPU cells with a $kind nvidia-smi: $gpu_cells"
    json "$dir/run.json" '.gpu == null and (.missing | length) > 0'
    run "$bench" report "$dir"
    exits 0 "report with a $kind nvidia-smi"
    has 'not measured'
done
pass "without a working nvidia-smi the GPU is not measured"

sample "$target" "$tmp/run-no-gpu" --seconds 1 --interval-ms 500 --gpu 3
exits 1 "a GPU that doesn't exist"
explains
[[ ! -e $tmp/run-no-gpu/run.json && ! -e $tmp/run-no-gpu/samples.csv ]] || fail "a refused GPU left a run"
stop "$target"
pass "refuses a GPU that doesn't exist"

spawn sleep 60
dead=$target
stop "$dead"
sample "$dead" "$tmp/run-dead" --seconds 1 --interval-ms 500
exits 1 "a pid that doesn't exist"
explains
[[ ! -e $tmp/run-dead/run.json ]] || fail "a missing process left run.json"
pass "refuses a process that doesn't exist"

spawn sleep 1.5
sample "$target" "$tmp/run-gone" --seconds 10 --interval-ms 250
exits 3 "a target that exits mid-run"
stop "$target"
(($(rows "$tmp/run-gone") >= 1)) || fail "the rows were not kept"
json "$tmp/run-gone/run.json" '.ended == "target exited"'
pass "keeps the rows when the target exits early"

cut_run="$tmp/run-cut"
spawn sleep 60
sleeper=$target
printf '%s\n' "$sleeper" >"$stubs/pid"
spawn "$bench" sample --pid "$sleeper" --app bench-app --app-version 1.0 --phase recording \
    --workload "$workload" --out "$cut_run" --settle 0 --seconds 30 --interval-ms 250
sampler=$target
for _ in {1..200}; do
    if [[ -f $cut_run/samples.csv ]] && (($(rows "$cut_run") >= 2)); then break; fi
    sleep 0.05
done
stop "$sampler"
stop "$sleeper"
(($(rows "$cut_run") >= 2)) || fail "no rows were on disk when the tool was killed"
json "$cut_run/run.json" '.ended == "unfinished"'
run "$bench" report "$cut_run"
exits 0 "report of an interrupted run"
has 'unfinished'
pass "an interrupted run keeps its rows and is flagged"

before=$(snapshot "$busy_run")
spawn sleep 60
sample "$target" "$busy_run" --seconds 1 --interval-ms 500
exits 1 "an existing run folder"
explains
stop "$target"
[[ $(snapshot "$busy_run") == "$before" ]] || fail "a refusal changed the run folder"
pass "refuses an existing run folder and leaves it alone"

usage() { # ARGUMENTS...
    run "$bench" "$@"
    exits 2 "usage: $*"
    explains
}
rest=(--app bench-app --app-version 1.0 --workload "$workload" --out "$tmp/run-usage")
usage
usage sample --pid 1 --phase idle "${rest[@]}" --bogus 1
usage sample --phase idle "${rest[@]}" --pid
usage sample --pid 1 --phase busy "${rest[@]}"
usage sample --pid twelve --phase idle "${rest[@]}"
[[ ! -e $tmp/run-usage ]] || fail "a usage error made a run folder"
pass "usage errors exit 2"

fresh() { # NAME: a copy of the complete run, in $dir
    dir="$tmp/$1"
    cp -R -- "$busy_run" "$dir"
}

fresh frames
run "$bench" frames "$dir" --source 'typed by hand' --rendered 900 --render-late 3
exits 0 "frames"
json "$dir/frames.json" '.source == "typed by hand" and .rendered == 900 and .render_late == 3'
json "$dir/frames.json" 'has("encoded") and .encoded == null and has("encode_missed") and .encode_missed == null'
fresh frames-over
run "$bench" frames "$dir" --source 'typed by hand' --rendered 10 --render-late 11
[[ $status == [12] ]] || fail "more late frames than rendered: exit $status"
explains
[[ ! -e $dir/frames.json ]] || fail "refused counts were written"
run "$bench" frames "$dir" --source 'typed by hand'
[[ $status == [12] ]] || fail "no counts: exit $status"
explains
[[ ! -e $dir/frames.json ]] || fail "empty counts were written"
pass "frames writes only what was given and refuses bad counts"

fresh manual
run "$bench" sync "$dir" --start-ms -5 --end-ms 12.5
exits 0 "manual sync"
json "$dir/sync.json" '.method == "manual" and .start_ms == -5 and .end_ms == 12.5 and .drift_ms == 17.5'
pass "manual sync records the drift"

host=$(uname -n)
private=("$tmp" bench-secret-command 'while :')
if [[ ${HOME-} == /?* ]]; then private+=("$HOME"); fi
if [[ $host != localhost && ${#host} -ge 3 ]]; then private+=("$host"); fi
for text in "${private[@]}"; do
    if grep -q -F -- "$text" "$busy_run/run.json" "$busy_run/samples.csv"; then
        fail "the run folder holds private text"
    fi
done
json "$busy_run/run.json" '[.. | objects | keys[]] | all(. != "pid")'
pass "the run folder holds no home path, host name, pid or command"

if command -v ffmpeg >/dev/null && command -v ffprobe >/dev/null; then
    clip="$tmp/clip"
    run "$bench" prepare "$clip" --workload "$workload" --seconds 120
    exits 0 "prepare"
    alpha=$(ffmpeg -v error -i "$clip/overlay.png" -vf format=rgba,crop=1:1:160:90 \
        -frames:v 1 -f rawvideo -pix_fmt rgba - | od -An -tu1 | awk '{ print $4 }')
    [[ $alpha == 0 ]] || fail "the overlay's centre alpha is '$alpha'"
    length=$(ffprobe -v error -show_entries format=duration -of csv=p=0 "$clip/markers.mkv")
    awk -v s="$length" 'BEGIN { exit !(s > 119 && s < 121) }' || fail "markers.mkv lasts $length s"
    pass "prepare makes a see-through overlay and a 120 s marker clip"

    record() { # OUTPUT AUDIO_FILTER
        ffmpeg -v error -y -i "$clip/markers.mkv" -c:v libx264 -preset ultrafast -pix_fmt yuv420p \
            -af "$2" -c:a aac "$1"
    }
    record "$tmp/straight.mp4" anull
    # Playing 48000 Hz sound at 47960 Hz makes it late by t * (48000/47960 - 1),
    # about 100 ms after 120 s. Between two windows that is their distance times that.
    record "$tmp/slow.mp4" aresample=48000,asetrate=47960,aresample=48000
    record "$tmp/silent.mp4" volume=0
    late='((.end.at_s - .start.at_s) * (48000 / 47960 - 1) * 1000) as $want
        | $want > 50 and ((.drift_ms - $want) | fabs) <= 35'

    fresh straight
    run "$bench" sync "$dir" --recording "$tmp/straight.mp4"
    exits 0 "sync of an unchanged recording"
    json "$dir/sync.json" '.method == "markers" and (.drift_ms | fabs) <= 20'
    json "$dir/sync.json" '(.start_ms | fabs) <= 40 and (.end_ms | fabs) <= 40'
    pass "sync of an unchanged recording is near zero"

    fresh slow
    run "$bench" sync "$dir" --recording "$tmp/slow.mp4"
    exits 0 "sync of a drifting recording"
    json "$dir/sync.json" "$late"
    pass "sync finds sound that falls behind"

    fresh silent
    run "$bench" sync "$dir" --recording "$tmp/silent.mp4"
    exits 1 "sync of a silent recording"
    explains
    grep -q -i marker "$err" || fail "the message does not mention markers"
    [[ ! -e $dir/sync.json ]] || fail "a failed sync wrote sync.json"
    pass "sync of a silent recording fails and writes nothing"

    fresh short-window
    run "$bench" sync "$dir" --recording "$tmp/slow.mp4" --window 20
    exits 0 "sync with a 20 s window"
    json "$dir/sync.json" "$late"
    drift=$(jq -r '.drift_ms | fabs' "$dir/sync.json" | awk '{ printf "%.1f", $1 }')
    run "$bench" report "$dir"
    exits 0 "report of a synced run"
    has "$drift"
    pass "report shows the drift"
elif [[ ${CI-} == true ]]; then
    fail "ffmpeg or ffprobe is missing"
else
    printf 'skipped: ffmpeg or ffprobe is not installed, so no prepare or recording sync tests\n'
fi

run "$bench" report "$busy_run" "$idle_run" "$child_run"
exits 0 "report over several runs"
has 'Runs'
has 'Groups'
has 'Check'
pass "report over several runs has its sections"

printf 'all %s bench tests passed\n' "$passed"
