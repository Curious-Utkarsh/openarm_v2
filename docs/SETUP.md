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

Find the cameras and their USB ports:

```bash
v4l2-ctl --list-devices
lsusb -t
udevadm info -a -n /dev/video4 | grep -E "KERNELS|idVendor|idProduct|serial|index"
```

The port is the part after `usb-0000:00:14.0-`; for example `5.2` becomes
`KERNELS=="3-5.2"`, where `3` is the USB bus number.

```bash
sudo tee /etc/udev/rules.d/99-openarm-cameras.rules <<'EOF'
SUBSYSTEM=="video4linux", ATTR{index}=="0", KERNELS=="3-5.2", SYMLINK+="camera_wrist_right"
SUBSYSTEM=="video4linux", ATTR{index}=="0", KERNELS=="3-5.3", SYMLINK+="camera_wrist_left"
SUBSYSTEM=="video4linux", ATTR{index}=="0", ATTRS{idVendor}=="2b03", ATTRS{idProduct}=="f682", SYMLINK+="camera_head_stereo"
EOF
sudo udevadm control --reload-rules && sudo udevadm trigger
ls -l /dev/camera_*
```

The two wrist Arducams are told apart by USB port, so plug them back into the
same ports. The head camera is a ZED-style stereo camera (vendor `2b03`).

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
