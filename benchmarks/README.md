# Benchmarks

`ghost-bench` measures a running recorder on Linux, so OBS and Ghost Cast can be compared on the same machine with the same work. It's a developer tool in its own Blood package and never ships with the app.

It only watches. You set up and control the recorder yourself. No results are published here yet.

## What it measures

| Number | Where it comes from | Limits |
| --- | --- | --- |
| CPU and memory of the program | `/proc`, for the process and its children | CPU: 100 is one full core. Memory counts shared pages once per process |
| CPU of the whole machine | `/proc/stat` | Includes the desktop, the player and this tool |
| GPU, encoder and video memory, whole GPU | `nvidia-smi` | Every program on the GPU. Compare recording with idle |
| The same for the program alone | `nvidia-smi pmon` | The driver often gives no value while a program is idle, so the report says how many samples had one |
| Late frames and missed encodes | Typed in from the program's own counters | Nothing outside the program can see these |
| Audio/video sync | The marker clip in the finished recording | The picture side is only exact to one frame |

Anything without a value is `not measured`, never 0. Only NVIDIA GPUs are supported so far. On others the rest still works.

Late frames are repeated in the file, so a recording with the right length and frame count doesn't prove that none were late.

## Build

You need the Blood version pinned in [`package.blood`](../package.blood), and `ffmpeg` for the clip and sync. From the repository root:

```sh
mkdir -p build
(cd benchmarks && BLOOD_TOOLCHAIN="$(../scripts/toolchain.sh version)" blood build --dev -o ../build/ghost-bench)
build/ghost-bench --help
```

To try it on something harmless:

```sh
sleep 60 &
build/ghost-bench sample --pid $! --app sleep --app-version 1 --phase idle \
    --workload benchmarks/workload.json --out benchmarks/results/try --seconds 10 --settle 0
build/ghost-bench report benchmarks/results/try
```

`benchmarks/results/` is ignored by Git. Keep runs, clips and recordings there.

## Set up the test

[`workload.json`](workload.json) is the test every run must share. It's a chosen profile, not anyone's measured settings. If you need other values, copy it, edit the copy and use that copy for every run. The report warns when runs differ.

1. Make the overlay and the 35-minute marker clip, about 1.2 GB:

   ```sh
   build/ghost-bench prepare benchmarks/results/clip --workload benchmarks/workload.json
   ```

   The clip is a moving test pattern with a black box in the middle. Every 4 seconds the box flashes white and a beep sounds at the same moment.

2. In the recorder, make one scene with one capture source, the crop, `overlay.png` and one audio input. Match the resolution, frame rate and encoder settings in the workload. Turn off streaming, the replay buffer, filters and everything else.
   - **Capture card:** play the clip on the other computer, full screen at the workload's size and rate, and capture its sound too.
   - **Screen capture:** play it on the same computer. The player then adds to the whole-machine and whole-GPU numbers, in idle runs as well.
3. Keep the middle of the picture uncovered and the beeps clearly audible.
4. Make a one-minute test recording, play it back, and check the picture, crop, overlay and sound.

Close other programs, keep the power profile fixed, and change nothing between runs.

## Measure OBS

Do three rounds, each one idle run and one recording. Plan about two and a half hours.

**Idle.** OBS open with the same scene and preview, the clip playing, nothing recording:

```sh
build/ghost-bench sample --pid "$(pgrep -x obs)" --app obs --app-version 32.1 --phase idle \
    --workload benchmarks/workload.json --out benchmarks/results/obs-idle-1 --seconds 600
```

**Recording.**

1. Start the clip from the beginning.
2. Open **View → Stats** in OBS, and leave it open in idle runs too. Press **Reset**, then start recording.
3. Right away, run:

   ```sh
   build/ghost-bench sample --pid "$(pgrep -x obs)" --app obs --app-version 32.1 --phase recording \
       --workload benchmarks/workload.json --out benchmarks/results/obs-rec-1
   ```

   It waits 15 seconds, then samples for 30 minutes.
4. When it finishes, write down both lines from Stats, then stop recording while the clip is still playing.
5. Add the frame counts. OBS shows them as `missed / total`:

   ```sh
   # Frames missed due to rendering lag: LATE / RENDERED
   # Skipped frames due to encoding lag: MISSED / ENCODED
   build/ghost-bench frames benchmarks/results/obs-rec-1 --source "OBS Stats window" \
       --rendered RENDERED --render-late LATE --encoded ENCODED --encode-missed MISSED
   ```

6. Measure sync in the recording:

   ```sh
   build/ghost-bench sync benchmarks/results/obs-rec-1 --recording FILE
   ```

   It compares flashes with beeps in the first and last 40 seconds. Positive means the sound is late. The offset includes delays in the player and the capture path. **Drift**, the end minus the start, doesn't include any that stay constant, so it's the number to compare.

   If you measured sync another way, use `--start-ms X --end-ms Y` instead.

Repeat with `-2` and `-3`.

## Compare

```sh
build/ghost-bench report benchmarks/results/obs-* >benchmarks/results/obs.md
```

The report shows every run, the median and range of each group, and a list of things to check, such as a short run or missing numbers.

Ghost Cast can't record yet. Once it can and counts its own late frames and missed encodes, run the same steps with `--app ghost-cast` and pass both sets of folders to `report`.

Each run folder is plain data to keep or move:

| File | Holds |
| --- | --- |
| `run.json` | The program's name and version, the workload, timing, CPU count, GPU model and driver, and why anything is missing |
| `samples.csv` | One row per sample. An empty cell means not measured |
| `frames.json`, `sync.json` | The evidence you added |

They hold no host name, user name, process ID, command line or log. The notes and names you type are kept as typed, so read a report before sharing it.