#!/usr/bin/env bash
# openarm-launcher: one command to calibrate, teleoperate and record OpenArm v2.
#
#   ./setup.sh                 first time on a PC: installs everything
#   bash openarm.sh install    adds the command (setup.sh does this for you)
#
#   openarm                    checks -> CAN up -> calibrate both arms -> web UI
#   openarm --no-cal           same, without calibration
#   openarm calibrate          CAN up and calibrate only
#   openarm check              look for cameras, KER and CAN; nothing moves
#   openarm pedal              test the foot pedal; nothing moves
#   openarm test               run the web UI with simulated arms and cameras
#   openarm view               browse recordings in the dashboard; nothing moves
#   openarm upload --repo-id USER/NAME   upload new sessions to Hugging Face
#   openarm hf-login           log in to Hugging Face once (stores a token)
#   openarm doctor             diagnose the installation; changes nothing
#   openarm setup              diagnose and repair the installation
#
# Optional settings (environment variables):
#   OPENARM_DIR   path of dora-openarm-data-collection (default: next to this script)
#   PORT          web UI port (default 8000)
#   SESSION       dataset name (default session_<date>_<time>)
#   MONITOR_PORT  dashboard port (default 8001)
#   NO_BROWSER=1  don't open the browser

set -euo pipefail

RIGHT_CAN=can0
LEFT_CAN=can1
BITRATE=1000000
DBITRATE=5000000
CAMERAS=(/dev/camera_wrist_right /dev/camera_wrist_left /dev/camera_head_stereo)
KER_USB_VENDOR=303a
export PORT="${PORT:-8000}"
export MONITOR_PORT="${MONITOR_PORT:-8001}"
export PATH="$HOME/.local/bin:$PATH"
# The workspace is wherever this script really lives (the command is a link).
ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"

step() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
ok()   { printf '  \033[32mOK\033[0m    %s\n' "$*"; }
warn() { printf '  \033[33mWARN\033[0m  %s\n' "$*"; }
die()  { printf '\n\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
usage() { sed -n '2,/^$/s/^# \{0,1\}//p' "$ROOT/openarm.sh"; }

confirm() {  # default answer is No
    local answer=""
    read -r -p "  $1 [y/N]: " answer || true
    [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# ---------- install ----------

install_launcher() {
    local bin="$HOME/.local/bin"
    mkdir -p "$bin"
    if [[ -e "$bin/openarm" ]] && ! grep -q '^# openarm-launcher:' "$bin/openarm"; then
        die "$bin/openarm already exists and is a different program."
    fi
    # A link, not a copy: the command always runs this workspace's script.
    chmod +x "$ROOT/openarm.sh" "$ROOT/setup.sh" 2>/dev/null || true
    ln -sfn "$ROOT/openarm.sh" "$bin/openarm"
    ln -sfn openarm "$bin/OpenARM"
    ln -sfn openarm "$bin/OpenArm"
    # shellcheck disable=SC2016
    if ! grep -qsF '.local/bin' "$HOME/.bashrc"; then
        printf '\nexport PATH="$HOME/.local/bin:$PATH"\n' >> "$HOME/.bashrc"
    fi
    echo "Installed. Open a new terminal and type: OpenARM"
}

# ---------- environment ----------

enter_project() {
    step "Environment"
    OPENARM_DIR="${OPENARM_DIR:-$ROOT/dora-openarm-data-collection}"
    [[ -f "$OPENARM_DIR/dataflow.yaml" ]] \
        || die "No dataflow.yaml in $OPENARM_DIR. Run: $ROOT/setup.sh"
    cd "$OPENARM_DIR"

    # Keep an active Conda environment from leaking into uv's .venv.
    unset CONDA_PREFIX CONDA_DEFAULT_ENV PYTHONHOME
    command -v uv >/dev/null || die "uv is not installed. Run: $ROOT/setup.sh"
    [[ -f .venv/bin/activate ]] || uv sync --locked
    # shellcheck disable=SC1091
    source .venv/bin/activate
    command -v dora >/dev/null || die "dora is missing. Run 'uv sync --locked' in $PWD"
    ok "$PWD"
}

only_one_instance() {
    exec 9>"/tmp/openarm-launcher-$UID.lock"
    flock -n 9 || die "OpenArm is already running in another terminal."
    if (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; then
        die "Port $PORT is in use. Quit the other session, or set PORT=8002."
    fi
}

# ---------- foot pedal ----------

test_pedal() {
    step "Foot pedal"
    echo "  The pedal works as a keyboard, so keep this terminal focused."
    [[ -t 0 ]] || die "Run this in a terminal."
    local entry name want key next count bad=0
    for entry in left:a middle:b right:c; do
        name="${entry%:*}" want="${entry#*:}" count=1
        printf '  Hold the %s pedal for 2 seconds, then release... ' "$name"
        IFS= read -rsn1 key
        # A held key repeats, so more characters follow until it is released.
        while IFS= read -rsn1 -t 1 next; do
            [[ "$next" == "$key" ]] && count=$((count + 1))
        done
        echo
        if [[ "${key,,}" != "$want" ]]; then
            warn "$name pedal sent $(printf '%q' "$key"), expected $want. Reprogram it."
            bad=1
        elif ((count < 5)); then
            warn "$name pedal sends $want, but holding it does not work"
            bad=1
        else
            ok "$name pedal sends $want, short press and hold"
        fi
    done
    return "$bad"
}

# ---------- hardware ----------

# Say why a /dev/camera_* name is missing: rules not installed, camera not on
# USB, camera on USB without a video device, or rule not applied.
usb_model() {  # sysfs USB device -> "vendor:product name"
    printf '%s:%s %s' "$(cat "$1/idVendor")" "$(cat "$1/idProduct")" \
        "$(cat "$1/product" 2>/dev/null || echo '?')"
}
zed_model() {
    case "$1" in
        f582) echo "ZED" ;; f682) echo "ZED Mini" ;; f780) echo "ZED 2" ;;
        f880) echo "ZED 2i" ;; *) echo "ZED (product $1)" ;;
    esac
}
explain_missing_camera() {
    local name="$1" vendor pattern device found=0
    case "$name" in
        camera_head_stereo) vendor=2b03; pattern="" ;;
        camera_wrist_right) vendor=04b4; pattern="Arducam B0495" ;;
        camera_wrist_left)  vendor=04b4; pattern="Arducam B0496" ;;
        *) return ;;
    esac
    if ! cmp -s "$ROOT/udev/99-openarm-cameras.rules" /etc/udev/rules.d/99-openarm-cameras.rules; then
        echo "        cause: the camera name rules are not installed (or outdated) on this PC."
        echo "        fix:   $ROOT/setup.sh   (step udev, needs sudo), then replug the camera"
        return
    fi
    for device in /sys/bus/usb/devices/*; do
        [[ -f "$device/idVendor" && "$(cat "$device/idVendor")" == "$vendor" ]] || continue
        [[ -z "$pattern" ]] || grep -qs "^$pattern" "$device/product" || continue
        found=1
        local speed nodes="" video
        speed="$(cat "$device/speed" 2>/dev/null)"
        for video in "$device"/*/video4linux/video*; do
            [[ -e "$video" ]] && nodes+="$(basename "$video") "
        done
        local what; what="$(usb_model "$device")"
        [[ "$vendor" == 2b03 ]] && what="$(zed_model "$(cat "$device/idProduct")"), $what"
        if [[ -z "$nodes" ]]; then
            echo "        cause: on USB ($what, port $(basename "$device"), ${speed} Mb/s)"
            echo "               but it has no video device."
            echo "        fix:   plug it straight into a USB 3 port (no hub); flip the USB-C plug"
            echo "               at the camera end (ZED cables reach USB 3 one way round only);"
            echo "               try another USB 3 cable. Then check: openarm check"
        else
            echo "        cause: seen as $nodes($what) but the name was not created."
            echo "        fix:   sudo udevadm control --reload-rules && sudo udevadm trigger"
        fi
    done
    if ((!found)); then
        if [[ "$vendor" == 2b03 ]]; then
            echo "        cause: no Stereolabs ZED on USB at all (lsusb shows no 2b03 device)."
        else
            echo "        cause: no $pattern on USB at all."
        fi
        echo "        fix:   check the cable and port; replug; try another USB 3 port."
    fi
}
list_video_devices() {
    local video
    echo "  Video devices on this PC:"
    for video in /sys/class/video4linux/video*; do
        [[ -e "$video" ]] || { echo "        none"; return; }
        local usb; usb="$(readlink -f "$video/device/..")"
        printf '        %-8s index %s  %s  %s Mb/s\n' "$(basename "$video")" \
            "$(cat "$video/index" 2>/dev/null)" "$(usb_model "$usb" 2>/dev/null)" \
            "$(cat "$usb/speed" 2>/dev/null || echo '?')"
    done
}

check_devices() {
    step "Cameras and KER leader"
    local missing=0 camera
    for camera in "${CAMERAS[@]}"; do
        if [[ -e "$camera" ]]; then
            local node speed
            node="$(basename "$(readlink -f "$camera")")"
            speed="$(cat "/sys/class/video4linux/$node/device/../speed" 2>/dev/null || echo "?")"
            if [[ "$speed" =~ ^[0-9]+$ ]] && ((speed < 5000)); then
                warn "$camera -> $node on USB 2 (${speed} Mb/s): only 10 fps. Use a USB 3 port and cable."
            else
                ok "$camera -> $node, ${speed} Mb/s"
            fi
        else
            warn "$camera not found"
            explain_missing_camera "$(basename "$camera")"
            missing=1
        fi
    done
    ((missing)) && list_video_devices
    if grep -qsix "$KER_USB_VENDOR" /sys/bus/usb/devices/*/idVendor; then
        ok "KER leader on USB"
    else
        warn "KER leader not found on USB"
        missing=1
    fi
    return "$missing"
}

can_exists() {
    ip link show "$1" >/dev/null 2>&1 \
        || die "$1 not found. Check that the CAN adapter is plugged in."
}

can_is_ready() {
    [[ "$(ip -details link show "$1")" == *"state ERROR-ACTIVE"* ]]
}

bring_up_can() {
    step "CAN interfaces (sudo may ask for your password)"
    local can
    can_exists "$RIGHT_CAN"
    can_exists "$LEFT_CAN"
    for can in "$RIGHT_CAN" "$LEFT_CAN"; do
        sudo ip link set "$can" down
        sudo ip link set "$can" type can bitrate "$BITRATE" dbitrate "$DBITRATE" fd on
        sudo ip link set "$can" up
        sleep 0.2
        can_is_ready "$can" || die "$can is not healthy. See: ip -details link show $can"
        ok "$can up, CAN FD"
    done
}

# ---------- calibration ----------

calibrate_arm() {  # <can> <right_arm|left_arm>
    local can="$1" side="$2" answer log
    step "Calibrate ${side/_/ } ($can)"
    echo "  The arm will MOVE and push each joint against its mechanical stop."
    echo "  Before continuing: arm power on, arm in its normal calibration start"
    echo "  pose, workspace clear, E-stop in reach."
    echo "  Ctrl+C aborts and cuts motor torque, so the arm can drop."
    while true; do
        answer=""
        read -r -p "  Enter = calibrate, s = skip this arm, q = quit: " answer || answer=q
        case "$answer" in
            s|S) warn "${side/_/ } skipped, keeping its stored zero"; return ;;
            q|Q) echo "  Stopped."; exit 0 ;;
            "")  ;;
            *)   continue ;;
        esac
        # The tool exits with 0 even when aborted, so success is read from its
        # output. tee -i lets it print and disable the motors after Ctrl+C.
        log="$(mktemp)"
        trap ':' INT
        PYTHONUNBUFFERED=1 openarm-can-zero-position-calibration \
            --canport "$can" --arm-side "$side" 2>&1 | tee -i "$log" || true
        trap - INT
        if grep -q 'wrote zero position to arm' "$log"; then
            rm -f "$log"
            ok "${side/_/ } calibrated"
            return
        fi
        rm -f "$log"
        warn "${side/_/ } was NOT calibrated. Return it to the start pose before retrying."
    done
}

calibrate_both() {
    command -v openarm-can-zero-position-calibration >/dev/null \
        || die "openarm-can-zero-position-calibration is not installed."
    calibrate_arm "$RIGHT_CAN" right_arm
    calibrate_arm "$LEFT_CAN" left_arm
}

# ---------- teleoperation and recording ----------

open_browser_when_ready() {
    local url="http://localhost:$PORT" i
    for ((i = 0; i < 240; i++)); do
        if (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; then
            printf '\n\033[1;32m  Control UI: %s\n  Dashboard:  http://localhost:%s\033[0m\n\n' \
                "$url" "$MONITOR_PORT"
            if [[ -z "${NO_BROWSER:-}" && -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]]; then
                xdg-open "http://localhost:$MONITOR_PORT" >/dev/null 2>&1 || true
                xdg-open "$url" >/dev/null 2>&1 || true
            fi
            return
        fi
        sleep 0.5
    done
}

run_ui() {  # <leader> <robot>
    export LEADER="$1" ROBOT="$2"
    # The UI numbers episodes from 0 on every launch and the recorder refuses to
    # overwrite an episode, so every launch needs its own dataset name.
    export NAME="${SESSION:-session_$(date +%Y%m%d_%H%M%S)}"
    local dataset="data/$LEADER-$ROBOT/$NAME" status=0 opener good bad
    [[ ! -e "$dataset" ]] || die "$dataset already exists. Choose another SESSION name."

    step "Teleoperation and recording"
    cat <<EOF
  Keys or foot pedal (left=a, middle=b, right=c). Click on the page first:
    b           start the arms, press again to pause them (elbows folded)
    c           start recording, press again to save as Success
    a           once: skip the task (while recording: save as Fail)
                twice: save, send the arms slowly home (straight), quit
  Finish with a double press of a, or Quit in the page. Ctrl+C is the fallback.
EOF
    open_browser_when_ready 9>&- &
    opener=$!
    trap ':' INT  # dora handles Ctrl+C and stops the arms; then we summarise
    scripts/dora-envsubst run dataflow.yaml --uv 9>&- || status=$?
    trap - INT
    kill "$opener" 2>/dev/null || true

    step "Session finished"
    if [[ -d "$dataset/episodes" && -f "$dataset/metadata.yaml" ]]; then
        good=$(grep -c 'success: true' "$dataset/metadata.yaml" || true)
        bad=$(grep -c 'success: false' "$dataset/metadata.yaml" || true)
        echo "  Success: $good   Fail: $bad"
        echo "  Dataset: $PWD/$dataset"
    else
        echo "  No episodes were recorded."
    fi
    if ((status != 0)); then
        warn "dora exited with code $status. Scroll up for the first ERROR line."
    fi
    return "$status"
}

# ---------- Hugging Face ----------

# Python with openarm_dataset and huggingface_hub: the converter environment
# if it is installed, otherwise a cached throwaway environment made by uv.
run_tools_python() {
    unset CONDA_PREFIX CONDA_DEFAULT_ENV PYTHONHOME VIRTUAL_ENV
    if "$ROOT/.venv-convert/bin/python" -c "import openarm_dataset, huggingface_hub" 2>/dev/null; then
        "$ROOT/.venv-convert/bin/python" "$@"
    else
        [[ -d "$ROOT/openarm_dataset" ]] || die "openarm_dataset is missing. Run: $ROOT/setup.sh"
        uv run --quiet --no-project --python 3.12 --with-editable "$ROOT/openarm_dataset" \
            --with huggingface_hub python "$@"
    fi
}

# ---------- main ----------

main() {
    local mode=full calibrate=1
    case "${1:-}" in
        "")               ;;
        --no-cal)         calibrate=0 ;;
        calibrate|check|pedal|test|view) mode="$1" ;;
        install)          install_launcher; return ;;
        doctor)           exec "$ROOT/setup.sh" --check ;;
        upload)           shift; run_tools_python "$ROOT/tools/upload_sessions.py" "$@"; return ;;
        hf-login)         run_tools_python -c "from huggingface_hub import login; login()"; return ;;
        setup)            shift; exec "$ROOT/setup.sh" "$@" ;;
        -h|--help|help)   usage; return ;;
        *)                usage; die "Unknown option: $1" ;;
    esac

    if [[ "$mode" == check ]]; then
        local problems=0 can
        enter_project
        check_devices || problems=1
        step "CAN interfaces"
        for can in "$RIGHT_CAN" "$LEFT_CAN"; do
            if ip link show "$can" >/dev/null 2>&1; then ok "$can present"
            else warn "$can not found"; problems=1; fi
        done
        return "$problems"
    fi

    if [[ "$mode" == pedal ]]; then
        test_pedal
        return
    fi

    if [[ "$mode" == view ]]; then
        enter_project
        python "$ROOT/monitor/monitor.py" --offline
        return
    fi

    only_one_instance
    enter_project

    if [[ "$mode" == test ]]; then
        run_ui dummy dummy
        return
    fi

    if [[ "$mode" == full ]] && ! check_devices; then
        confirm "Something is missing. Continue anyway?" || exit 1
    fi
    bring_up_can
    if ((calibrate)); then calibrate_both; fi
    if [[ "$mode" == calibrate ]]; then return; fi

    step "Ready to power the arms"
    echo "  The arms are powered as soon as the UI starts. Closing a KER gripper"
    echo "  makes that arm move to match the leader, so hold KER near the arms' pose."
    confirm "Workspace clear and E-stop in reach. Start?" || exit 0
    run_ui ker pedestal
}

main "$@"
