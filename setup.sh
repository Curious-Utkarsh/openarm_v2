#!/usr/bin/env bash
# setup.sh: install the OpenArm workspace on this PC, or diagnose it.
#
#   ./setup.sh               check every part and install or repair what is missing
#   ./setup.sh --check       diagnose only; change nothing (same as: openarm doctor)
#   ./setup.sh --skip=LIST   leave out steps, e.g. --skip=convert,groups
#   ./setup.sh --help
#
# Steps: system, apt, uv, repos, patches, venv, launcher, udev, groups,
# convert, hf, hardware. Steps that change the system (apt, udev, groups) use
# sudo. `convert` builds .venv-convert for converting and training, which
# downloads PyTorch (several GB); set LEROBOT_PYTHON=/path/to/python to reuse
# an existing Python that already has lerobot and torch instead.
#
# Everything is relative to this file, so the workspace can live anywhere.

set -uo pipefail

ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
DORA="$ROOT/dora-openarm-data-collection"
export PATH="$HOME/.local/bin:$PATH"

APT_PACKAGES=(git curl ca-certificates build-essential iproute2 can-utils
              v4l-utils usbutils libusb-1.0-0 ffmpeg)
GROUPS_NEEDED=(video plugdev dialout)

CHECK_ONLY=0
SKIP=","
for arg in "$@"; do
    case "$arg" in
        --check)   CHECK_ONLY=1 ;;
        --skip=*)  SKIP=",${arg#--skip=}," ;;
        -h|--help) sed -n '2,/^$/s/^# \{0,1\}//p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *)         echo "Unknown option: $arg (see --help)" >&2; exit 2 ;;
    esac
done

bold()  { printf '\033[1m%s\033[0m\n' "$*"; }

# Banner around every download, so it is clear what is being fetched, roughly
# how big it is and how long it took. The tools below show their own progress
# bars (git, apt, curl, uv) when they run in a terminal.
DL_START=0
download() {  # download "<what>" "<approximate size>"
    printf '\n  \033[1;35m⬇  Downloading %s\033[0m  \033[90m(%s)\033[0m\n' "$1" "$2"
    DL_START=$SECONDS
}
downloaded() {  # downloaded [folder whose size to show]
    local took=$((SECONDS - DL_START)) size=""
    [[ -n "${1:-}" && -e "$1" ]] && size=", $(du -sh "$1" 2>/dev/null | cut -f1) on disk"
    printf '  \033[1;32m✔  done in %dm%02ds%s\033[0m\n' $((took / 60)) $((took % 60)) "$size"
}
say()   { printf '        %s\n' "$*"; }
NAMES=() STATES=() NOTES=()
record() { NAMES+=("$1"); STATES+=("$2"); NOTES+=("$3"); }
HINT=""   # set by a check to say what is wrong

# Run sudo only when needed, and ask for the password once.
SUDO_READY=0
as_root() {
    if ((EUID == 0)); then "$@"; return; fi
    if ((SUDO_READY == 0)); then
        say "sudo is needed for: $*"
        sudo -v || return 1
        SUDO_READY=1
    fi
    sudo "$@"
}

# run_step <id> <title> <check function> [fix function]
run_step() {
    local id="$1" title="$2" check="$3" fix="${4:-}"
    printf '\n\033[1;36m[%s]\033[0m %s\n' "$id" "$title"
    if [[ "$SKIP" == *",$id,"* ]]; then
        say "skipped"; record "$id" skip "skipped on request"; return
    fi
    HINT=""
    if "$check"; then
        say "OK"; record "$id" ok "${HINT:-}"; return
    fi
    local problem="$HINT"
    say "problem: $problem"
    if ((CHECK_ONLY)) || [[ -z "$fix" ]]; then
        record "$id" fail "$problem"; return
    fi
    say "fixing…"
    if "$fix" && { HINT=""; "$check"; }; then
        say "fixed"; record "$id" fixed "$problem"
    else
        say "could not fix: ${HINT:-$problem}"; record "$id" fail "${HINT:-$problem}"
    fi
}

# ---------- system ----------
check_system() {
    [[ "$(uname -s)" == Linux ]] || { HINT="Linux is required"; return 1; }
    if ! command -v apt-get >/dev/null; then
        HINT="no apt-get: install the packages in APT_PACKAGES by hand"; return 1
    fi
    HINT="$(. /etc/os-release 2>/dev/null; echo "${PRETTY_NAME:-Linux}"), $(uname -m)"
}

# ---------- apt packages ----------
missing_packages() {
    local package
    for package in "${APT_PACKAGES[@]}"; do
        dpkg-query -W -f='${Status}' "$package" 2>/dev/null | grep -q "install ok installed" \
            || printf '%s ' "$package"
    done
}
check_apt() {
    local missing; missing="$(missing_packages)"
    [[ -z "$missing" ]] || { HINT="missing packages: $missing"; return 1; }
}
fix_apt() {
    # shellcheck disable=SC2046
    local missing; missing="$(missing_packages)"
    download "system packages: $missing" "about 100–300 MB"
    as_root apt-get update || return 1
    # shellcheck disable=SC2086
    as_root apt-get install -y -o Dpkg::Progress-Fancy=1 $missing || return 1
    downloaded
}

# ---------- uv ----------
check_uv() {
    command -v uv >/dev/null || { HINT="uv (Python package manager) is not installed"; return 1; }
    HINT="$(uv --version)"
}
fix_uv() {
    download "uv" "about 20 MB"
    curl -LSf --progress-bar https://astral.sh/uv/install.sh | sh || return 1
    downloaded
}

# ---------- upstream repositories ----------
lock_entries() { grep -vE '^\s*(#|$)' "$ROOT/upstream.lock"; }
repo_size() {
    case "$1" in
        lerobot) echo "about 300 MB" ;;
        openarm_dataset) echo "about 90 MB" ;;
        *) echo "about 60 MB" ;;
    esac
}
wanted_repo() {  # lerobot is only needed for converting and training
    [[ "$1" != lerobot || "$SKIP" != *",convert,"* ]]
}
check_repos() {
    local name url commit problems=""
    while read -r name url commit; do
        wanted_repo "$name" || continue
        local dir="$ROOT/$name"
        if [[ ! -d "$dir/.git" ]]; then problems+="$name missing; "; continue; fi
        if ! git -C "$dir" merge-base --is-ancestor "$commit" HEAD 2>/dev/null; then
            problems+="$name is not at the pinned commit ${commit:0:9}; "; continue
        fi
        if git -C "$dir" submodule status --recursive 2>/dev/null | grep -q '^-'; then
            problems+="$name has submodules that are not downloaded; "
        fi
    done < <(lock_entries)
    [[ -z "$problems" ]] || { HINT="$problems"; return 1; }
}
fix_repos() {
    local name url commit
    while read -r name url commit; do
        wanted_repo "$name" || continue
        local dir="$ROOT/$name"
        if [[ ! -d "$dir/.git" ]]; then
            download "$name (git repository)" "$(repo_size "$name")"
            git clone --progress "$url" "$dir" || return 1
            git -C "$dir" -c advice.detachedHead=false checkout --quiet "$commit" || return 1
        elif ! git -C "$dir" merge-base --is-ancestor "$commit" HEAD 2>/dev/null; then
            if [[ -n "$(git -C "$dir" status --porcelain --ignore-submodules=all)" ]]; then
                HINT="$name has uncommitted changes and another commit; sort it out by hand"
                return 1
            fi
            download "updates for $name" "usually small"
            git -C "$dir" fetch --progress origin || return 1
            git -C "$dir" -c advice.detachedHead=false checkout --quiet "$commit" || return 1
        fi
        if git -C "$dir" submodule status --recursive | grep -q '^-'; then
            local count; count="$(git -C "$dir" submodule status --recursive | grep -c '^-')"
            download "$count submodules of $name" "about 100 MB"
            git -C "$dir" submodule update --init --recursive --progress || return 1
        fi
        downloaded "$dir"
    done < <(lock_entries)
}

# ---------- our changes to the upstream code ----------
patch_target() {  # patches/nodes__X.patch -> dora/nodes/X
    local base; base="$(basename "$1" .patch)"
    case "$base" in
        dora-openarm-data-collection) echo "$DORA" ;;
        nodes__*) echo "$DORA/nodes/${base#nodes__}" ;;
        *) echo "$ROOT/$base" ;;
    esac
}
check_patches() {
    local patch problems=""
    for patch in "$ROOT"/patches/*.patch; do
        local target; target="$(patch_target "$patch")"
        [[ -d "$target" ]] || { problems+="$(basename "$patch"): $target missing; "; continue; }
        git -C "$target" apply --reverse --check "$patch" 2>/dev/null \
            || problems+="$(basename "$patch") not applied; "
    done
    [[ -z "$problems" ]] || { HINT="$problems"; return 1; }
}
fix_patches() {
    local patch
    for patch in "$ROOT"/patches/*.patch; do
        local target; target="$(patch_target "$patch")"
        git -C "$target" apply --reverse --check "$patch" 2>/dev/null && continue
        if ! git -C "$target" apply --check "$patch" 2>/dev/null; then
            HINT="$(basename "$patch") conflicts with local edits in $target"
            return 1
        fi
        say "applying $(basename "$patch")"
        git -C "$target" apply "$patch" || return 1
    done
}

# ---------- Python environment for the robot ----------
check_venv() {
    [[ -x "$DORA/.venv/bin/dora" ]] || { HINT="the dataflow environment (.venv) is not installed"; return 1; }
    "$DORA/.venv/bin/python" - <<'PY' 2>/dev/null || { HINT="the dataflow environment is incomplete"; return 1; }
import dora, dora_openarm, dora_openarm_data_collection_ui, openarm_driver, fastapi, uvicorn, cv2
import dora_openarm.main as m
assert hasattr(m, "Driver"), "patched dora-openarm is not installed"
PY
    HINT="$("$DORA/.venv/bin/dora" --version 2>/dev/null)"
}
fix_venv() {
    download "Python 3.12, dora and the robot nodes" "about 400 MB, about 1 GB installed"
    (cd "$DORA" && env -u CONDA_PREFIX -u VIRTUAL_ENV uv sync --locked) || return 1
    downloaded "$DORA/.venv"
}

# ---------- the `openarm` command ----------
check_launcher() {
    local link="$HOME/.local/bin/openarm"
    [[ "$(readlink -f "$link" 2>/dev/null)" == "$ROOT/openarm.sh" ]] \
        || { HINT="the openarm command is missing or points elsewhere"; return 1; }
    grep -qsF '.local/bin' "$HOME/.bashrc" "$HOME/.profile" \
        || { HINT="~/.local/bin is not on PATH in ~/.bashrc"; return 1; }
}
fix_launcher() { bash "$ROOT/openarm.sh" install; }

# ---------- device permissions ----------
check_udev() {
    local rule problems=""
    for rule in "$ROOT"/udev/*.rules; do
        cmp -s "$rule" "/etc/udev/rules.d/$(basename "$rule")" \
            || problems+="$(basename "$rule") not installed or outdated; "
    done
    [[ -z "$problems" ]] || { HINT="$problems"; return 1; }
}
fix_udev() {
    local rule
    for rule in "$ROOT"/udev/*.rules; do
        as_root install -m 644 "$rule" "/etc/udev/rules.d/$(basename "$rule")" || return 1
    done
    as_root udevadm control --reload-rules && as_root udevadm trigger
    sleep 1
}

check_groups() {
    local group missing=""
    for group in "${GROUPS_NEEDED[@]}"; do
        id -nG "$USER" | tr ' ' '\n' | grep -qx "$group" || missing+="$group "
    done
    [[ -z "$missing" ]] || { HINT="$USER is not in group(s): $missing"; return 1; }
    if ! id -nG | tr ' ' '\n' | grep -qx video; then
        HINT="added to the groups; log out and in again for it to take effect"
    fi
}
fix_groups() {
    local group
    for group in "${GROUPS_NEEDED[@]}"; do
        getent group "$group" >/dev/null || as_root groupadd "$group"
        as_root usermod -aG "$group" "$USER" || return 1
    done
}

# ---------- converting and training ----------
check_convert() {
    local python="$ROOT/.venv-convert/bin/python"
    [[ -x "$python" ]] || { HINT="the converter environment (.venv-convert) is missing"; return 1; }
    "$python" -c "import openarm_dataset, lerobot, mcap, torch" 2>/dev/null \
        || { HINT="the converter environment is incomplete"; return 1; }
    HINT="$("$python" -c "import lerobot, torch; print(f'lerobot {lerobot.__version__}, torch {torch.__version__}, CUDA {torch.cuda.is_available()}')" 2>/dev/null)"
}
fix_convert() {
    local env="$ROOT/.venv-convert"
    rm -rf "$env"
    if [[ -n "${LEROBOT_PYTHON:-}" ]]; then
        say "reusing lerobot and torch from $LEROBOT_PYTHON"
        download "openarm_dataset and mcap" "about 50 MB"
        uv venv --python "$LEROBOT_PYTHON" --system-site-packages "$env" || return 1
        VIRTUAL_ENV="$env" uv pip install -e "$ROOT/openarm_dataset" mcap || return 1
        downloaded "$env"
    else
        download "LeRobot, PyTorch with CUDA, openarm_dataset" "about 3–5 GB; takes a while"
        uv venv --python 3.12 "$env" || return 1
        VIRTUAL_ENV="$env" uv pip install -e "$ROOT/lerobot" -e "$ROOT/openarm_dataset" mcap || return 1
        downloaded "$env"
    fi
}

# ---------- hardware (report only) ----------
check_hardware() {
    local notes="" camera can
    for can in can0 can1; do
        ip link show "$can" >/dev/null 2>&1 || notes+="$can missing (CAN adapter unplugged?); "
    done
    for camera in /dev/camera_wrist_right /dev/camera_wrist_left /dev/camera_head_stereo; do
        if [[ ! -e "$camera" ]]; then notes+="$(basename "$camera") missing (openarm check says why); "; continue; fi
        local node speed
        node="$(basename "$(readlink -f "$camera")")"
        speed="$(cat "/sys/class/video4linux/$node/device/../speed" 2>/dev/null || echo 0)"
        ((speed >= 5000)) || notes+="$(basename "$camera") on USB 2 (10 fps); "
    done
    grep -qsix 303a /sys/bus/usb/devices/*/idVendor || notes+="KER not plugged in; "
    local load cores
    read -r load _ < /proc/loadavg; cores="$(nproc)"
    awk -v l="$load" -v c="$cores" 'BEGIN { exit !(l > c / 2) }' \
        && notes+="CPU busy (load $load on $cores threads); "
    [[ -z "$notes" ]] || { HINT="$notes"; return 1; }
    HINT="CAN, 3 cameras on USB 3, KER, CPU idle"
}

# ---------- Hugging Face (report only) ----------
check_hf() {
    if [[ -n "${HF_TOKEN:-}" || -s "${HF_HOME:-$HOME/.cache/huggingface}/token" ]]; then
        HINT="logged in (token stored); upload with: openarm upload --repo-id USER/NAME"
        return 0
    fi
    HINT="not logged in; needed only for uploading. Run: openarm hf-login"
    return 1
}

# ---------- run ----------
bold "OpenArm workspace: $ROOT"
((CHECK_ONLY)) && bold "Diagnosis only: nothing will be changed."

run_step system   "Operating system"                      check_system
run_step apt      "System packages"                       check_apt      fix_apt
run_step uv       "uv"                                    check_uv       fix_uv
run_step repos    "Upstream code at the pinned versions"  check_repos    fix_repos
run_step patches  "Our changes to the upstream code"      check_patches  fix_patches
run_step venv     "Robot software (dora, nodes, driver)"  check_venv     fix_venv
run_step launcher "The openarm command"                   check_launcher fix_launcher
run_step udev     "Camera names and KER permission"       check_udev     fix_udev
run_step groups   "User groups for cameras and USB"       check_groups   fix_groups
run_step convert  "Converter and training environment"    check_convert  fix_convert
run_step hf       "Hugging Face login (report only)"      check_hf
run_step hardware "Robot hardware (report only)"          check_hardware

echo
bold "Summary"
failed=0
for i in "${!NAMES[@]}"; do
    case "${STATES[$i]}" in
        ok)    color=32; label="OK   " ;;
        fixed) color=32; label="FIXED" ;;
        skip)  color=90; label="SKIP " ;;
        *)     color=31; label="FAIL "
               [[ "${NAMES[$i]}" == hardware || "${NAMES[$i]}" == hf ]] \
                   && { color=33; label="CHECK"; } || failed=1 ;;
    esac
    printf '  \033[%sm%s\033[0m  %-9s %s\n' "$color" "$label" "${NAMES[$i]}" "${NOTES[$i]}"
done
echo
if ((failed)); then
    if ((CHECK_ONLY)); then echo "Run ./setup.sh (or: openarm setup) to fix the failures."
    else echo "Some steps failed; see the messages above."; fi
    exit 1
fi
echo "Ready. Test without hardware: openarm test   Record: openarm"
[[ " ${STATES[*]} " == *" fixed "* ]] && echo "Open a new terminal first so PATH and group changes apply."
exit 0
