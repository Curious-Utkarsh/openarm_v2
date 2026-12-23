# Setup

## 1. Software: `setup.sh`

On a new PC (Ubuntu 22.04 or 24.04, x86_64), clone the repository anywhere
and run:

```bash
git clone https://github.com/Curious-Utkarsh/openarm_v2.git
cd openarm_v2
./setup.sh
```

It checks each part below, installs or repairs whatever is missing, and ends
with a summary table. Run it again any time something breaks;
`./setup.sh --check` (or `openarm doctor`) only diagnoses and changes nothing.

| Step | Checks | Repairs with |
|---|---|---|
| `system` | Linux with apt | (reports only) |
| `apt` | git, curl, build-essential, iproute2, can-utils, v4l-utils, usbutils, libusb, ffmpeg | `sudo apt-get install` |
| `uv` | the uv Python manager | the official installer, into `~/.local/bin` |
| `repos` | upstream code at the commits in `upstream.lock`, submodules downloaded | `git clone` + `checkout` |
| `patches` | our changes in `patches/` applied | `git apply` (stops if local edits conflict) |
| `venv` | `dora-openarm-data-collection/.venv` with dora and the patched nodes | `uv sync --locked` |
| `launcher` | `~/.local/bin/openarm` links to this folder's `openarm.sh`, PATH set | `openarm.sh install` |
| `udev` | camera-name and KER rules in `/etc/udev/rules.d` | `sudo install` + reload |
| `groups` | user in `video`, `plugdev`, `dialout` | `sudo usermod -aG` (log out and in after) |
| `convert` | `.venv-convert` with lerobot, torch, openarm_dataset, mcap | `uv venv` + `uv pip install` (several GB) |
| `hf` | Hugging Face login, for uploads | (reports only: `openarm hf-login`) |
| `hardware` | can0/can1, three cameras on USB 3, KER, idle CPU | (reports only) |

Options: `--skip=convert` leaves out the large training environment (also
skips downloading LeRobot); `--skip=apt,udev,groups` avoids sudo.
`LEROBOT_PYTHON=/path/to/python ./setup.sh` builds `.venv-convert` on top of
an existing Python that already has LeRobot and PyTorch, such as a Conda env.

Nothing depends on the folder name, the user name or where it is cloned: the
`openarm` command is a link back to the clone. If you move the folder, run
`./setup.sh` again to relink it.

A Conda environment that is active when you run `openarm` is ignored; the
dataflow always uses its own `.venv`.

## 2. CAN bus

`openarm` does this for you. By hand:

```bash
for can in can0 can1; do
  sudo ip link set $can down
  sudo ip link set $can type can bitrate 1000000 dbitrate 5000000 fd on
  sudo ip link set $can up
done
ip -details link show can0    # expect "state ERROR-ACTIVE"
```

`can0` is the right arm, `can1` the left arm.

## 3. Cameras (fixed device names)

The rules in [`udev/99-openarm-cameras.rules`](../udev/99-openarm-cameras.rules)
name the cameras by model, so any USB port works: the Arducam **B0495** is
`camera_wrist_right`, the **B0496** is `camera_wrist_left`, and any
Stereolabs ZED (ZED, ZED Mini, ZED 2, ZED 2i) is `camera_head_stereo`.

If a name is missing, `openarm check` says why: rules not installed (run
`./setup.sh`), camera not on USB at all, or on USB without a video device. A
ZED in the last state usually needs a direct USB 3 port, or its USB-C plug
flipped at the camera end.

```bash
./setup.sh           # installs the rules (step udev)
ls -l /dev/camera_*
openarm check        # also shows each camera's USB speed
```

**USB speed decides the frame rate.** The Arducams are USB 3 cameras. Over
USB 2 (480 Mb/s) they offer only 960×600 at 10 fps. Faster modes need
5000 Mb/s, which takes a USB 3 port **and** a USB 3 cable, with no USB 2 hub
in between. Check the speed with `openarm check` or `lsusb -t` (the number at
the end of each line), then list the modes with
`v4l2-ctl -d /dev/camera_wrist_right --list-formats-ext`.

## 4. Calibration

`openarm calibrate` (or the first step of `openarm`). By hand:

```bash
openarm-can-zero-position-calibration --canport can0 --arm-side right_arm
openarm-can-zero-position-calibration --canport can1 --arm-side left_arm
```

Each joint moves against its mechanical stop. Start from the normal
calibration pose with the workspace clear.

## 5. Foot pedal

The pedal is a USB keyboard: left = `a`, middle = `b`, right = `c`.
`openarm pedal` tests it.

## 6. Run a session by hand

```bash
cd dora-openarm-data-collection && source .venv/bin/activate
LEADER=ker ROBOT=pedestal NAME=session_test scripts/dora-envsubst run dataflow.yaml --uv
```

Use `LEADER=dummy ROBOT=dummy` to test without any hardware.

## 7. KER permission

The KER is read as a raw USB device (vendor `303a`, product `4002`).
[`udev/99-openarm-ker.rules`](../udev/99-openarm-ker.rules) lets the
logged-in user and the `plugdev` group open it; `setup.sh` installs it. If
`openarm` says it cannot claim the device, unplug and replug the KER after
installing the rule.
