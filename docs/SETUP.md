# Setup

Everything here was done once on this computer. Repeat it on a new machine.

## 1. Software

```bash
# uv (Python package manager used by the dataflow)
curl -LsSf https://astral.sh/uv/install.sh | sh
source $HOME/.local/bin/env
sudo apt install -y build-essential v4l-utils

# This workspace with its upstream repositories
git clone --recurse-submodules <this-repo> ~/openarm
cd ~/openarm/dora-openarm-data-collection
conda deactivate 2>/dev/null   # a Conda env would clash with uv's .venv
uv sync --locked               # Python 3.12, dora 1.0.1, all nodes

cd ~/openarm && bash openarm.sh install
```

LeRobot (training) lives in the Conda env `lerobot`:
`conda activate lerobot`, then work in `~/openarm/lerobot`.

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
`camera_wrist_right`, the **B0496** is `camera_wrist_left`, and the ZED-M
stereo camera is `camera_head_stereo`.

```bash
sudo cp ~/openarm/udev/99-openarm-cameras.rules /etc/udev/rules.d/
sudo udevadm control --reload-rules && sudo udevadm trigger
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
cd ~/openarm/dora-openarm-data-collection && source .venv/bin/activate
LEADER=ker ROBOT=pedestal NAME=session_test scripts/dora-envsubst run dataflow.yaml --uv
```

Use `LEADER=dummy ROBOT=dummy` to test without any hardware.
