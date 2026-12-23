# OpenArm workspace

Record bimanual robot demonstrations on an OpenArm v2 pedestal, check them, and
turn them into training data.

```
 KER leader (USB)  ──joint targets 250 Hz──►  OpenArm follower arms (CAN)
        │                                         │  joint state 250 Hz
        │                     cameras 30 / 10 fps │
        ▼                                         ▼
 ┌─────────────── dora dataflow ────────────────────────────────┐
 │  ui (control, :8000)   recorder → data/   monitor (view, :8001) │
 └──────────────────────────────┬───────────────────────────────┘
                                ▼
        openarm_dataset: validate → repair → merge → convert
                                ▼
                 lerobot: train a policy and run it
```

## Quick start

On a new PC (Ubuntu 22.04 or 24.04), clone anywhere and run the setup script.
It installs and checks everything; run it again whenever something breaks.

```bash
git clone https://github.com/Curious-Utkarsh/openarm_v2.git
cd openarm_v2
./setup.sh                  # installs everything; asks for sudo once
openarm doctor              # later: diagnose only, changes nothing
```

Then:

```bash
openarm check               # cameras, KER and CAN present? nothing moves
openarm test                # whole pipeline with simulated arms and cameras
openarm                     # CAN up -> calibrate -> record on the real arms
openarm --no-cal            # same, keeping the stored calibration
openarm view                # browse recordings without starting the robot
openarm upload              # upload new recordings to Hugging Face
```

| Page | URL | What it is for |
|---|---|---|
| Control UI | http://localhost:8000 | Start the arms, start and save episodes, quit |
| Dashboard | http://localhost:8001 | Step-by-step recording checklist, live cameras, joint plots, every logged stream with rate and timestamps; replay of recordings |
| Checklist window | http://localhost:8001/?view=guide | The checklist alone, large (also the **Checklist window ↗** button) |

Both open by themselves when a session starts. They listen only on this
computer. To watch from another machine, start the session with
`MONITOR_HOST=0.0.0.0` and open `http://<this-pc>:8001`.

What `setup.sh` does, and the rest of the setup (CAN, calibration, foot
pedal), is in [docs/SETUP.md](docs/SETUP.md).

## Folders

| Folder | Kind | What it is |
|---|---|---|
| `setup.sh` | ours | Installs and diagnoses the whole workspace |
| `openarm.sh` | ours | One-command launcher: checks, CAN, calibration, session, upload |
| `monitor/` | ours | The dashboard (`monitor.py` + `dashboard.html`) |
| `tools/` | ours | MCAP converter, Hugging Face uploader |
| `udev/` | ours | Camera names and KER permission rules |
| `upstream.lock`, `patches/` | ours | Which upstream commits to use, and our changes to them |
| `docs/` | ours | Setup guide |
| `dora-openarm-data-collection/` | upstream + patches | The dora dataflow that teleoperates and records |
| `openarm_dataset/` | upstream | Validate, repair, merge, convert recordings |
| `lerobot/` | upstream | Training framework (Hugging Face LeRobot) |

The three upstream folders are not in this repository: `setup.sh` downloads
them at the commits in `upstream.lock` and applies `patches/`. Recordings are
not in git either; they go to Hugging Face (see below).

## The robot setup

| Term | Meaning |
|---|---|
| **OpenArm** | Open-source 7-DoF humanoid arm from Enactic. We have v2, used as a pair (left + right). Each arm is 7 joints (J1–J7) plus a gripper, so every arm vector has **8 numbers**. |
| **Follower** | The real OpenArm arms that move. Driven by `dora-openarm` through `openarm_driver`. |
| **Leader** | Whatever the operator moves to produce the targets for the followers. |
| **KER** | *Kinematic Equivalent Replica*: a small passive copy of both arms with encoders, connected over USB (vendor `303a`). You move it by hand and the followers copy its joint angles at 250 Hz. Closing a KER gripper is what makes that follower "align" and start following. Other leaders exist (`vr`, `webxr`, `dummy`). |
| **Pedestal** | The robot configuration we use: both arms mounted on a fixed stand, two wrist cameras and a stereo head camera. No lifter, no ceiling camera. Its driver config is `openarm_pedestal` (joint limits, speed limits, gains). |
| **Cell** | The other configuration: arms on a lifting column (lifter, CAN `can2`), plus a ceiling camera. Not used here. |
| **CAN / CAN FD** | The motor bus. `can0` = right arm, `can1` = left arm, 1 Mbit/s arbitration, 5 Mbit/s data. It is down after every reboot; `openarm` brings it up. |
| **Calibration** | Pushes every joint against its mechanical stop to find zero, then stores it in the motors. Needed after re-assembly or if positions look wrong. |
| **Cameras** | `wrist_right`, `wrist_left` (960×600) and `head_left` / `head_right` (one 2560×720 stereo frame split in two). Fixed device names via udev: `/dev/camera_*`. |
| **dora** | The dataflow framework (dora-rs). `dataflow.yaml` wires nodes together; each node is a small program. `LEADER` and `ROBOT` pick the modules. |
| **Episode** | One demonstration, from Start to Success / Fail. A **session** is one launch of `openarm`, saved in its own folder. |
| **Action / observation** | Action = what the leader commanded (target joint positions). Observation = what the follower measured (position, velocity, torque). A policy learns observation → action. |

### Home pose and stopping

| Key | Arms |
|---|---|
| `b` (pause) | The original stop: elbows folded at 90° over 2 s, then motors off. Press `b` again to start. |
| `a` twice (save and quit) | Slowly to **home, both arms straight** (every joint at its calibrated zero) over 6 s, then motors off. |
| Quit button / end of session | Same as pause, if the arms are still running. |

Straight down is where gravity leaves an unpowered arm, so nothing drops
after a double `a`. The move is a straight line in joint space from wherever
the arm is, so lift the gripper clear of the table and the other arm first.
The home pose and speed are `--home-position` and `--home-duration` of the
arm nodes in `dora-openarm-data-collection/modules/robot-pedestal.yaml`.

### Arm status

`stopped` → (Start arms) → `started` → (close the KER gripper and the arm
slowly moves to match the leader) → `aligned`, from then on it follows the
leader directly. The control UI and the dashboard both show it.

## Data format

Recordings are in **OpenArm dataset format v0.4.0**: plain folders of
Parquet tables, JPEG files and one YAML file. They are not MCAP, and not
LeRobot. LeRobot format is made later by `openarm-dataset-convert`.

**Recording is asynchronous.** Every stream is saved at its own rate with its
own timestamps: arm action and observation at ~250 Hz, the head camera at
30 fps, wrist cameras at 10 fps. Nothing is resampled or dropped to match
another stream. Synchronizing happens afterwards: `Dataset.sample(hz=…)` and
`openarm-dataset-convert --fps …` lay a fixed clock over the common time span
and take, for every stream, the first sample at or after each tick (after
low-pass smoothing of the arm streams). The LeRobot output is synchronous:
one row per frame, all cameras and joints on the same tick.

Each session folder:

```
dora-openarm-data-collection/data/ker-pedestal/session_20261222_120029/
  metadata.yaml                     operator, location, tasks, equipment,
                                    frequencies, episodes [id, success, task_index]
  episodes/0/
    action/arms/left/state.parquet  timestamp, qpos[8]          (leader target)
    action/arms/right/state.parquet
    obs/arms/left/state.parquet     timestamp, qpos[8], qvel[8], qtorque[8]
    obs/arms/right/state.parquet
    cameras/head_left/<unix-ns>.jpeg   one JPEG per frame, file name = timestamp
    cameras/head_right/…  cameras/wrist_left/…  cameras/wrist_right/…
```

- Parquet columns are lists of float32, one list per sample. Units: rad, rad/s, Nm.
- Timestamps are Unix time in nanoseconds. Arm observations use the moment
  the state was read from the motors, not the time the message arrived.
- Motor temperatures, motor status and CAN error counters are **not saved**;
  they are only visible live in the dashboard and the control UI.
- Tasks come from `dora-openarm-data-collection/metadata_pedestal.yaml`. Edit
  `location`, `operator` and `tasks` there before recording real data.

Read it in Python:

```python
import openarm_dataset
ds = openarm_dataset.Dataset("dora-openarm-data-collection/data/ker-pedestal/session_…")
obs = ds.load_obs(0)            # dict of pandas DataFrames indexed by timestamp
samples = ds.sample(hz=30, episode=ds.meta.episodes[0])
```

## From recordings to training

Recordings stay in OpenArm format. From there you can make whichever format you need:

| Output | Command | Timing |
|---|---|---|
| Synchronized samples in Python | `ds.sample(hz=30, episode=ds.meta.episodes[0])` | Fixed clock (sync) |
| **LeRobot v3.0** (training) | `openarm-dataset-convert <in> <out> --format lerobot_v3.0 --fps 30` | Fixed clock (sync), MP4 videos |
| LeRobot v2.1 / GR00T | `--format lerobot_v2.1` / `--format gr00t` | Fixed clock (sync) |
| **MCAP** (Foxglove viewing) | `tools/openarm_to_mcap.py <in> <out-dir>` | Original timestamps (async), one file per episode |

The converters run in `.venv-convert`, which `setup.sh` creates with
LeRobot, PyTorch, `openarm_dataset` and `mcap`. To reuse a Python that already
has LeRobot and PyTorch (for example a Conda env) instead of downloading them
again: `LEROBOT_PYTHON=/path/to/env/bin/python ./setup.sh`.

Typical flow, from the workspace folder:

```bash
C=.venv-convert/bin
DATA=dora-openarm-data-collection/data/ker-pedestal
$C/openarm-dataset-merge $DATA/session_* -o datasets/merged      # one dataset
$C/openarm-dataset-validate datasets/merged                      # marks bad episodes
$C/openarm-dataset-convert datasets/merged datasets/lerobot \
    --format lerobot_v3.0 --fps 30 --valid-only --success-only
$C/python tools/openarm_to_mcap.py datasets/merged datasets/mcap  # optional
```

`openarm-dataset-validate` writes a `valid` flag into `metadata.yaml`; add
`--no-update-metadata` to only report. `datasets/` is kept out of git.

Load the LeRobot output with
`LeRobotDataset("local/openarm", root="datasets/lerobot")` and train with
`.venv-convert/bin/lerobot-train`. Merging needs the same dataset
version, equipment and frequencies in every session; tasks are combined by
prompt.

MCAP files hold the raw recording: `/arms/<side>/obs` (position, velocity,
effort), `/arms/<side>/action` (position), and `/cameras/<name>` as
`foxglove.CompressedImage`, each at its recorded rate. The file is about 1.7×
the size of the JPEGs (images are base64 text inside JSON messages).

## Uploading recordings to Hugging Face

Recordings are never committed to git. They go to a Hugging Face **dataset
repository**, one folder per session, in OpenArm format (so they can be
downloaded and converted to LeRobot or MCAP anywhere).

```bash
openarm hf-login                                  # once per PC: paste a write token
openarm upload --repo-id USER/openarm-handover --private   # first time
openarm upload                                    # later: uploads only new sessions
openarm upload --delete-local                     # ...and frees the disk afterwards
openarm upload --dry-run                          # show what would be uploaded
```

- Make the token at https://huggingface.co/settings/tokens with **write**
  access. It is stored in `~/.cache/huggingface/token`, never in this repo.
- The repository id is remembered in `.openarm-upload` (kept out of git), or
  set `HF_DATASET_REPO=USER/NAME`. `--private` only matters when the
  repository is created.
- Each session lands in `sessions/<leader>-<robot>/<session>/`. Before
  upload, each camera's JPEGs are packed into one `.tar` (lossless,
  `openarm_dataset` reads both layouts).
- After upload, file sizes on the Hub are compared with the local files. Only
  then is the session marked uploaded (`.uploaded.json` inside it) and, with
  `--delete-local`, removed from this PC. Sessions that fail stay on disk.

Download on another PC:

```bash
.venv-convert/bin/hf download USER/openarm-handover --repo-type dataset \
    --include "sessions/ker-pedestal/*" --local-dir datasets/hub
```

## Things to know

- **Wrist cameras run at 10 fps.** At 960×600 the Arducams offer only 10 fps on
  their current USB link; the head camera runs at 30 fps. Either convert with
  `--fps 10`, or check `v4l2-ctl -d /dev/camera_wrist_right --list-formats-ext`
  for a mode that gives 30 fps (e.g. MJPG or a lower resolution) and set it in
  `modules/robot-pedestal.yaml`.
- **Every launch is a new session folder.** Episode numbers restart at 0, so
  merge sessions before converting.
- **Very short episodes** (under 2 s) are flagged by the validator. The keys and
  pedal ignore a save within 1 s of starting, but the buttons on the page do not.
- **Safety.** Arms power up when you press Start arms. Keep the KER near the
  arms' pose before closing its grippers. Ctrl+C during calibration cuts torque
  and the arm can drop. Keep the E-stop in reach.
- **Do not run two sessions at once**; `openarm` refuses to.
- **Camera device names** come from the camera model (`udev/99-openarm-cameras.rules`),
  so any USB port works. Use USB 3 ports and cables for the wrist cameras:
  `openarm check` warns when a camera is on USB 2.

## Local changes to upstream code

| Repository | Change |
|---|---|
| `dora-openarm-data-collection` | `dataflow.yaml`: adds the read-only `monitor` node. `modules/robot-dummy.yaml`: dummy arms receive start/pause. |
| `…/nodes/dora-openarm-data-collection-ui` | New keys (`c` start/save, `b` arms, `a` fail/skip, double `a` save+quit); ignores repeated presses that crashed the recorder; `/save-quit`. |
| `…/nodes/dora-openarm` | `home` arm command: slowly to a straight pose, then motors off. |
| `…/nodes/dora-openarm-dummy` | Reports `aligned` / `stopped` like a real arm. |

They are kept as patch files in `patches/` and applied by `setup.sh`. To
change upstream code: edit it in the downloaded folder, then regenerate the
patch, for example
`git -C dora-openarm-data-collection/nodes/dora-openarm diff > patches/nodes__dora-openarm.patch`
(the parent repository's patch must leave out submodules:
`git -C dora-openarm-data-collection diff --ignore-submodules=all`).
To move to newer upstream code, change the commits in `upstream.lock`, run
`./setup.sh`, and fix any patch it reports as conflicting.

### Dashboard internals

`monitor/monitor.py` is a dora node with inputs only, so it cannot affect the
robot or the recording. It subscribes to the same streams as the recorder plus
arm status and UI commands. Arm streams are thinned to 25 samples/s for
plotting; rates and counts use every message. `openarm view` runs it without
dora (`--offline`), reading `dora-openarm-data-collection/data/`.
