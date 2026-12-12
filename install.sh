#!/usr/bin/env bash
set -Eeuo pipefail

BASE_URL='https://raw.githubusercontent.com/Arigummy-Inc/Basic-Tools/main'
TOOLS_DIR="$HOME/Tools"
SCRIPTS=(stm-looder.sh rpi-tool.sh orange-tool.sh)

if (( EUID == 0 )); then
    echo 'Run as a regular user; sudo is used only for system setup.' >&2
    exit 1
fi
command -v apt-get >/dev/null || { echo 'Ubuntu/Debian required.' >&2; exit 1; }
command -v sudo >/dev/null || { echo 'sudo required.' >&2; exit 1; }
case "$(uname -m)" in
    x86_64) arch=x86_64 ;;
    aarch64|arm64) arch=aarch64 ;;
    *) echo 'Only x86_64 and ARM64 are supported.' >&2; exit 1 ;;
esac

sudo apt-get update
sudo apt-get install -y bash curl ca-certificates coreutils util-linux mount fdisk \
    e2fsprogs dosfstools gdisk parted pv f3 udev grep sed gawk findutils \
    diffutils passwd libc-bin tar xz-utils libusb-1.0-0 libudev1

# Verify commands, including tools in /usr/sbin.
sudo bash -c '
    set -e
    for cmd in lsblk findmnt blockdev readlink numfmt awk sed sort stat du \
        sha256sum dd sfdisk losetup udevadm blkid e2fsck resize2fs dumpe2fs \
        e2image fsck.fat truncate getent cut tee od cmp mktemp sgdisk \
        partprobe f3probe pv mount umount; do
        command -v "$cmd" >/dev/null || { echo "Missing command: $cmd" >&2; exit 1; }
    done
'

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
fetch() { curl --proto '=https' --tlsv1.2 -fsSL --retry 3 "$1" -o "$2"; }
for script in "${SCRIPTS[@]}"; do
    fetch "$BASE_URL/$script" "$work/$script"
    bash -n "$work/$script"
done

mkdir -p "$work/probe"
asset="probe-rs-tools-${arch}-unknown-linux-gnu.tar.xz"
fetch "https://github.com/probe-rs/probe-rs/releases/latest/download/$asset" "$work/$asset"
fetch "https://github.com/probe-rs/probe-rs/releases/latest/download/$asset.sha256" "$work/$asset.sha256"
(cd "$work" && sha256sum -c "$asset.sha256")
tar -xJf "$work/$asset" -C "$work/probe"
probe=$(find "$work/probe" -type f -name probe-rs -print -quit)
[[ -n "$probe" ]] || { echo 'probe-rs missing in release archive.' >&2; exit 1; }
chmod u+x "$probe"
"$probe" --version
fetch 'https://probe.rs/files/69-probe-rs.rules' "$work/69-probe-rs.rules"
[[ -s "$work/69-probe-rs.rules" ]]

sudo groupadd --system -f plugdev
sudo usermod -aG plugdev "$(id -un)"
sudo install -m 0644 "$work/69-probe-rs.rules" /etc/udev/rules.d/69-probe-rs.rules
sudo udevadm control --reload-rules
sudo udevadm trigger --subsystem-match=usb
sudo udevadm trigger --subsystem-match=hidraw

# Keep executable tools separate from user-provided firmware and disk images.
mkdir -p "$TOOLS_DIR/Bin" "$TOOLS_DIR/Firmware"
install -m 0755 "$probe" "$TOOLS_DIR/Bin/probe-rs"
for script in "${SCRIPTS[@]}"; do
    install -m 0755 "$work/$script" "$TOOLS_DIR/$script"
done
printf 'Installed in %s. Log out and back in to apply group membership.
' "$TOOLS_DIR"
