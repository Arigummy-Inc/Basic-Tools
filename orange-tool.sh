#!/usr/bin/env bash
# orange-tool.sh - safe Orange Pi SD-card backup/shrink/flash utility.
#
# How Orange Pi images differ from Raspberry Pi ones, and what this tool does about it:
#   * Partition table is GPT (Rockchip: OPi 5 / 5 Plus / 3B ...) or MBR (Allwinner:
#     Zero / PC / 3 ...). Both are supported; partition GUIDs, names and attributes
#     and the MBR disk identifier are preserved, so UUID=/PARTUUID= boot configs keep working.
#   * The bootloader lives in raw sectors in front of the first partition (Rockchip
#     idbloader at sector 64 and u-boot at 16384, Allwinner SPL at 8 KiB). That area is
#     always copied byte-for-byte and checked to be unchanged after every partition
#     table rewrite.
#   * A separate boot partition may be FAT, ext4 or absent; small raw loader
#     partitions without a filesystem are allowed. The ext2/3/4 rootfs must be last.
#   * An image taken with plain dd and then cut with truncate loses the backup GPT
#     (the "GPT PMBR size mismatch" problem). --kal rebuilds the table correctly.

set -Eeuo pipefail
shopt -s inherit_errexit 2>/dev/null || true
export LC_ALL=C   # tool output (dumpe2fs, sgdisk, e2fsck) is parsed in English

readonly PROGRAM=${0##*/}
readonly DEFAULT_FREE_BYTES=$((1024 * 1024 * 1024))
readonly ALIGNMENT_SECTORS=2048
readonly GPT_TAIL_SECTORS=2048    # room for the backup GPT at the end of a compact image
readonly ORIGINAL_ARGS=("$@")

MODE=
DEVICE=
DEVICE_GIVEN=0
IMAGE=
IMAGE_GIVEN=0
OUTPUT=
OUTPUT_GIVEN=0
IMAGE_BYTES=
IMAGE_BYTES_GIVEN=0
FREE_BYTES=${DEFAULT_FREE_BYTES}
FREE_BYTES_GIVEN=0
ASSUME_YES=0
FORCE=0
FULL_VERIFY=0
KAL=0
CHECK_MEMORY=0
TEMP_DIR=
LOOPS=()
ATTACHED=

# Partition layout of the last inspected source (see read_layout).
L_LABEL=
L_SECTOR=512
L_TOTAL=0
L_DAMAGED=0
L_HEADER=()
L_NUM=()
L_START=()
L_SIZE=()
L_SPEC=()
ROOT_IDX=
ROOT_FS_BYTES=0
ROOT_BLOCK_SIZE=0
ROOT_TOTAL_BLOCKS=0
ROOT_FREE_BLOCKS=0
ISSUES=()
REPAIR_NEEDED=0

# "Oranges and leaves": same layout as the Raspberry Pi tool, with orange in
# place of raspberry and leaf greens kept for timestamps, INFO and step text.
if [[ -t 2 && -z "${NO_COLOR:-}" ]]; then
    C_ERR=$'\033[38;5;196m'        # red, as in the Pi tool: errors only
    C_ORANGE=$'\033[38;5;208m'     # ripe orange: arrows, WARN, prompts
    C_GREEN=$'\033[38;5;82m'       # young leaf: INFO, OK, step text
    C_DARK_GREEN=$'\033[38;5;28m'  # dark leaf: timestamps
    C_BOLD=$'\033[1m'
    C_RESET=$'\033[0m'
else
    C_ERR='' C_ORANGE='' C_GREEN='' C_DARK_GREEN='' C_BOLD='' C_RESET=''
fi

log()  { printf '%s[%(%H:%M:%S)T]%s %s\n' "${C_DARK_GREEN}" -1 "${C_RESET}" "$*" >&2; }
info() { log "${C_GREEN}${C_BOLD}INFO:${C_RESET} $*"; }
step() { log "${C_ORANGE}${C_BOLD}==>${C_RESET} ${C_GREEN}$*${C_RESET}"; }
ok()   { log "${C_GREEN}${C_BOLD}OK:${C_RESET} $*"; }
warn() { log "${C_ORANGE}${C_BOLD}WARN:${C_RESET} $*"; }
die()  { log "${C_ERR}${C_BOLD}ERROR:${C_RESET} $*"; exit 1; }

usage() {
    local h='' a='' g='' b='' r=''
    if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
        h=$'\033[38;5;208m'
        a=$'\033[38;5;82m'
        g=$'\033[38;5;28m'
        b=$'\033[1m'
        r=$'\033[0m'
    fi
    cat <<EOF
${h}${b}Orange Pi SD Tool${r}

${g}${b}Usage:${r}
  ${a}${PROGRAM}${r} ${h}--backup${r} [OPTIONS]
  ${a}${PROGRAM}${r} ${h}--flash${r}  [OPTIONS]
  ${a}${PROGRAM}${r} ${h}--shrink${r} [OPTIONS]
  ${a}${PROGRAM}${r} ${h}--list${r}
  ${a}${PROGRAM}${r} ${h}--check-memory${r} [-d DEVICE]

${g}${b}Modes:${r}
  ${h}--backup${r}               Copy an Orange Pi SD card and shrink the image safely.
  ${h}--flash${r}                Write an image, fix the partition table for the card
                         and expand rootfs to fill it.
  ${h}--shrink${r}               Create a compact, clean copy of an existing image.
  ${h}--list${r}                 Show candidate removable disks and exit.

${g}${b}Options:${r}
  ${a}-d, --device DEVICE${r}    Source/target whole disk, for example /dev/sdb.
                         If omitted, the only safe removable disk is selected.
                         With --flash, an explicit device does not need re-entry.
  ${a}-i, --image FILE${r}       Backup output or flash/shrink input. Backup default:
                         ./orange-pi-compact-YYYY-MM-DD.img
  ${a}-o, --output FILE${r}      Shrink output. Default: INPUT.compact.img.
  ${a}--size-bytes N${r}         Force an exact backup/shrink size instead of automatic sizing.
  ${a}--free-bytes N${r}         Free ext4 space retained in an automatically sized image
                         (default: ${DEFAULT_FREE_BYTES}, i.e. 1 GiB).
  ${a}--full-verify${r}          After flashing, compare all written bytes using SHA-256.
  ${a}--check-memory${r}         Probe the card with f3probe for fake capacity and dead
                         memory. Alone: non-destructive check of the card.
                         With --flash: destructive probe right before writing.
  ${a}-k, --kal${r}              Repair the usual damage of an image taken with plain dd:
                           - backup GPT missing / "PMBR size mismatch" after truncate
                           - rootfs partition entry longer than the (shrunk) image
                           - FAT dirty bit and boot sector / backup mismatch
                           - ext4 journal not replayed, orphan inodes, wrong counters
                           - image slightly bigger than the card (unused tail)
                         Repairs go to the card (--flash) or the new image
                         (--shrink/--backup); the source image is never modified.
                         Data truncated inside a filesystem is never "fixed".
  ${a}-y, --yes${r}              Do not ask for interactive confirmation.
  ${a}-f, --force${r}            Permit overwriting an existing backup/shrink output.
  ${a}-h, --help${r}             Show this help.

${g}${b}Examples:${r}
  ${a}sudo ./${PROGRAM}${r} ${h}--backup${r} --device /dev/sdb --image ./orange.img
  ${a}sudo ./${PROGRAM}${r} ${h}--flash${r}  --device /dev/sdb --image ./orange.img
  ${a}sudo ./${PROGRAM}${r} ${h}--flash${r}  --device /dev/sdb --image ./dd-copy.img --kal
  ${a}sudo ./${PROGRAM}${r} ${h}--shrink${r} --image ./full.img --output ./compact.img --kal
EOF
}

detach_loop() {
    local loop=$1 i
    losetup -d "${loop}" 2>/dev/null || true
    for i in "${!LOOPS[@]}"; do
        [[ "${LOOPS[i]}" == "${loop}" ]] && unset 'LOOPS[i]'
    done
    LOOPS=("${LOOPS[@]}")
}

cleanup() {
    local rc=$? loop
    for loop in "${LOOPS[@]}"; do
        losetup -d "${loop}" 2>/dev/null || true
    done
    LOOPS=()
    if [[ -n "${TEMP_DIR}" && -d "${TEMP_DIR}" ]]; then
        rm -rf -- "${TEMP_DIR}"
    fi
    if (( rc != 0 )); then
        log "${C_ERR}${C_BOLD}Stopped with status ${rc}.${C_RESET} See the error above."
    fi
    exit "${rc}"
}

on_signal() {
    warn "Interrupted by user."
    exit 130
}

on_error() {
    local rc=$1 line=$2 command=$3
    log "${C_ERR}${C_BOLD}Command failed${C_RESET} at line ${line} (status ${rc}): ${command}"
}

require_commands() {
    local command
    for command in "$@"; do
        command -v "${command}" >/dev/null 2>&1 || die "Required command is missing: ${command}"
    done
}

human_bytes() {
    numfmt --to=iec-i --suffix=B "$1"
}

ensure_temp_dir() {
    [[ -n "${TEMP_DIR}" && -d "${TEMP_DIR}" ]] || TEMP_DIR=$(mktemp -d)
}

parse_args() {
    while (($#)); do
        case "$1" in
            --backup|--flash|--shrink|--list)
                [[ -z "${MODE}" ]] || die "Choose exactly one mode."
                MODE=${1#--}
                ;;
            -d|--device)
                (( ! DEVICE_GIVEN )) || die "--device may only be specified once."
                shift
                (($#)) || die "--device requires a value."
                DEVICE=$1
                [[ -n "${DEVICE}" ]] || die "--device requires a non-empty value."
                DEVICE_GIVEN=1
                ;;
            --device=*)
                (( ! DEVICE_GIVEN )) || die "--device may only be specified once."
                DEVICE=${1#*=}
                [[ -n "${DEVICE}" ]] || die "--device requires a non-empty value."
                DEVICE_GIVEN=1
                ;;
            -i|--image)
                (( ! IMAGE_GIVEN )) || die "--image may only be specified once."
                shift
                (($#)) || die "--image requires a value."
                IMAGE=$1
                [[ -n "${IMAGE}" ]] || die "--image requires a non-empty value."
                IMAGE_GIVEN=1
                ;;
            --image=*)
                (( ! IMAGE_GIVEN )) || die "--image may only be specified once."
                IMAGE=${1#*=}
                [[ -n "${IMAGE}" ]] || die "--image requires a non-empty value."
                IMAGE_GIVEN=1
                ;;
            -o|--output)
                (( ! OUTPUT_GIVEN )) || die "--output may only be specified once."
                shift
                (($#)) || die "--output requires a value."
                OUTPUT=$1
                [[ -n "${OUTPUT}" ]] || die "--output requires a non-empty value."
                OUTPUT_GIVEN=1
                ;;
            --output=*)
                (( ! OUTPUT_GIVEN )) || die "--output may only be specified once."
                OUTPUT=${1#*=}
                [[ -n "${OUTPUT}" ]] || die "--output requires a non-empty value."
                OUTPUT_GIVEN=1
                ;;
            --size-bytes)
                (( ! IMAGE_BYTES_GIVEN )) || die "--size-bytes may only be specified once."
                shift
                (($#)) || die "--size-bytes requires a value."
                IMAGE_BYTES=$1
                IMAGE_BYTES_GIVEN=1
                ;;
            --size-bytes=*)
                (( ! IMAGE_BYTES_GIVEN )) || die "--size-bytes may only be specified once."
                IMAGE_BYTES=${1#*=}
                IMAGE_BYTES_GIVEN=1
                ;;
            --free-bytes)
                (( ! FREE_BYTES_GIVEN )) || die "--free-bytes may only be specified once."
                shift
                (($#)) || die "--free-bytes requires a value."
                FREE_BYTES=$1
                FREE_BYTES_GIVEN=1
                ;;
            --free-bytes=*)
                (( ! FREE_BYTES_GIVEN )) || die "--free-bytes may only be specified once."
                FREE_BYTES=${1#*=}
                FREE_BYTES_GIVEN=1
                ;;
            --full-verify) FULL_VERIFY=1 ;;
            --check-memory) CHECK_MEMORY=1 ;;
            -k|--kal) KAL=1 ;;
            -y|--yes) ASSUME_YES=1 ;;
            -f|--force) FORCE=1 ;;
            -h|--help)
                usage
                exit 0
                ;;
            --) shift; break ;;
            *) die "Unknown argument: $1 (use --help)" ;;
        esac
        shift
    done
    (($# == 0)) || die "Unexpected positional arguments: $*"
    if [[ -z "${MODE}" ]] && (( CHECK_MEMORY )); then
        MODE=check
    fi
    [[ -n "${MODE}" ]] || die "Select --backup, --flash, --shrink, --list, or --check-memory."
    if (( IMAGE_BYTES_GIVEN )); then
        [[ "${IMAGE_BYTES}" =~ ^[0-9]+$ ]] || die "--size-bytes must be a positive integer."
        IMAGE_BYTES=$((10#${IMAGE_BYTES}))
        (( IMAGE_BYTES > 0 )) || die "--size-bytes must be greater than zero."
    fi
    [[ "${FREE_BYTES}" =~ ^[0-9]+$ ]] || die "--free-bytes must be a non-negative integer."
    FREE_BYTES=$((10#${FREE_BYTES}))
    (( FREE_BYTES >= 0 )) || die "--free-bytes is too large."

    case "${MODE}" in
        backup|shrink|list)
            (( ! CHECK_MEMORY )) || die "--check-memory works alone or together with --flash."
            ;;
        check)
            (( ! IMAGE_GIVEN && ! OUTPUT_GIVEN && ! IMAGE_BYTES_GIVEN && ! FREE_BYTES_GIVEN )) || \
                die "--check-memory alone accepts only --device and --yes."
            (( ! FULL_VERIFY && ! FORCE && ! KAL )) || \
                die "--check-memory alone accepts only --device and --yes."
            ;;
    esac

    case "${MODE}" in
        backup)
            (( ! OUTPUT_GIVEN )) || die "--output is only valid with --shrink."
            (( ! FULL_VERIFY )) || die "--full-verify is only valid with --flash."
            (( ! IMAGE_BYTES_GIVEN || ! FREE_BYTES_GIVEN )) || \
                die "--size-bytes and --free-bytes cannot be used together."
            ;;
        flash)
            (( ! OUTPUT_GIVEN )) || die "--output is only valid with --shrink."
            (( ! IMAGE_BYTES_GIVEN )) || die "--size-bytes is only valid with --backup or --shrink."
            (( ! FREE_BYTES_GIVEN )) || die "--free-bytes is only valid with --backup or --shrink."
            (( ! FORCE )) || die "--force is only valid with --backup or --shrink."
            ;;
        shrink)
            (( ! DEVICE_GIVEN )) || die "--device cannot be used with --shrink."
            (( IMAGE_GIVEN )) || die "--shrink requires --image FILE."
            (( ! FULL_VERIFY )) || die "--full-verify is only valid with --flash."
            (( ! ASSUME_YES )) || die "--yes cannot be used with --shrink."
            (( ! IMAGE_BYTES_GIVEN || ! FREE_BYTES_GIVEN )) || \
                die "--size-bytes and --free-bytes cannot be used together."
            ;;
        list)
            (( ! DEVICE_GIVEN )) || die "--device cannot be used with --list."
            (( ! IMAGE_GIVEN )) || die "--image cannot be used with --list."
            (( ! OUTPUT_GIVEN )) || die "--output cannot be used with --list."
            (( ! IMAGE_BYTES_GIVEN )) || die "--size-bytes cannot be used with --list."
            (( ! FREE_BYTES_GIVEN )) || die "--free-bytes cannot be used with --list."
            (( ! FULL_VERIFY )) || die "--full-verify cannot be used with --list."
            (( ! ASSUME_YES )) || die "--yes cannot be used with --list."
            (( ! FORCE )) || die "--force cannot be used with --list."
            (( ! KAL )) || die "--kal cannot be used with --list."
            ;;
    esac
}

# ---------------------------------------------------------------- disks

list_disks() {
    local disk header_color='' header_reset=''
    if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
        header_color=$'\033[38;5;208m\033[1m'
        header_reset=$'\033[0m'
    fi
    printf '%s%-14s %-12s %-4s %-7s %-20s %s%s\n' \
        "${header_color}" DEVICE SIZE RM TRAN MODEL MOUNTS "${header_reset}"
    while read -r disk; do
        lsblk -dnpo NAME,SIZE,RM,TRAN,MODEL,MOUNTPOINTS "${disk}" | sed 's/[[:space:]]*$//'
    done < <(lsblk -dnrpo NAME,TYPE | awk '$2 == "disk" {print $1}')
}

become_root() {
    (( EUID == 0 )) && return
    command -v sudo >/dev/null 2>&1 || die "Run this operation as root. sudo is not installed."
    info "Administrator privileges are required; invoking sudo."
    exec sudo -- "$0" "${ORIGINAL_ARGS[@]}"
}

disk_has_system_mount() {
    local disk=$1 child mountpoint
    while read -r child; do
        while read -r mountpoint; do
            case "${mountpoint}" in
                /|/boot|/boot/efi|/home|/usr|/var) return 0 ;;
            esac
        done < <(findmnt -rn -S "${child}" -o TARGET 2>/dev/null || true)
    done < <(lsblk -nrpo NAME "${disk}")
    return 1
}

candidate_disks() {
    local name type removable read_only
    while read -r name type removable read_only; do
        [[ "${type}" == disk && "${removable}" == 1 && "${read_only}" == 0 ]] || continue
        disk_has_system_mount "${name}" && continue
        printf '%s\n' "${name}"
    done < <(lsblk -dnrpo NAME,TYPE,RM,RO)
}

select_device() {
    local resolved type removable read_only
    local -a candidates=()

    if [[ -z "${DEVICE}" ]]; then
        mapfile -t candidates < <(candidate_disks)
        if ((${#candidates[@]} == 0)); then
            list_disks >&2
            die "No safe removable disk found. Connect a card or use --device."
        elif ((${#candidates[@]} > 1)); then
            list_disks >&2
            die "More than one removable disk found. Select one with --device."
        fi
        DEVICE=${candidates[0]}
        info "Automatically selected the only removable disk: ${DEVICE}"
    fi

    resolved=$(readlink -f -- "${DEVICE}") || die "Cannot resolve device: ${DEVICE}"
    [[ -b "${resolved}" ]] || die "Not a block device: ${resolved}"
    type=$(lsblk -dnro TYPE "${resolved}")
    removable=$(lsblk -dnro RM "${resolved}" | tr -d ' ')
    read_only=$(lsblk -dnro RO "${resolved}" | tr -d ' ')
    [[ "${type}" == disk ]] || die "Use the whole disk, not a partition: ${resolved}"
    [[ "${removable}" == 1 ]] || die "Safety check: ${resolved} is not marked removable."
    [[ "${read_only}" == 0 ]] || die "Device is read-only: ${resolved}"
    disk_has_system_mount "${resolved}" && die "Safety check: ${resolved} contains a system mount."
    DEVICE=${resolved}
}

describe_device() {
    local bytes model serial transport
    bytes=$(blockdev --getsize64 "${DEVICE}")
    model=$(lsblk -dnro MODEL "${DEVICE}" | sed 's/[[:space:]]*$//')
    serial=$(lsblk -dnro SERIAL "${DEVICE}" | sed 's/[[:space:]]*$//')
    transport=$(lsblk -dnro TRAN "${DEVICE}" | tr -d ' ')
    info "Device: ${DEVICE}"
    info "Size:   $(human_bytes "${bytes}") (${bytes} bytes)"
    info "Model:  ${model:-unknown}; transport=${transport:-unknown}; serial=${serial:-unknown}"
}

mounted_children() {
    local child
    while read -r child; do
        findmnt -rn -S "${child}" -o TARGET 2>/dev/null || true
    done < <(lsblk -nrpo NAME "${DEVICE}")
}

unmount_device() {
    local -a mounts=()
    local mountpoint reply
    mapfile -t mounts < <(mounted_children | awk 'NF' | sort -r)
    ((${#mounts[@]})) || return 0

    warn "Mounted filesystems must be unmounted: ${mounts[*]}"
    if (( ! ASSUME_YES )); then
        printf '%sUnmount them and continue?%s [y/N] ' "${C_ORANGE}${C_BOLD}" "${C_RESET}" >&2
        read -r reply
        [[ "${reply}" =~ ^[Yy]$ ]] || die "Cancelled by user."
    fi
    for mountpoint in "${mounts[@]}"; do
        step "Unmounting ${mountpoint}"
        umount -- "${mountpoint}" || die "Cannot unmount ${mountpoint}. Close programs using it."
    done
    ok "All card filesystems are unmounted."
}

# Desktop automounters (udisks/GVfs) like to mount freshly written partitions.
# Called after every write to the card, before touching its filesystems.
release_automounts() {
    local -a mounts=()
    local mountpoint
    udevadm settle 2>/dev/null || true
    mapfile -t mounts < <(mounted_children | awk 'NF' | sort -r)
    for mountpoint in "${mounts[@]}"; do
        warn "Automounter mounted ${mountpoint}; unmounting it."
        umount -- "${mountpoint}" || die "Cannot unmount ${mountpoint}. Close programs using it."
    done
}

reread_partitions() {
    local target=$1
    blockdev --rereadpt "${target}" 2>/dev/null || {
        command -v partprobe >/dev/null 2>&1 && partprobe "${target}" 2>/dev/null
    } || warn "Kernel did not re-read the partition table of ${target} (harmless; replug the card)."
    udevadm settle 2>/dev/null || true
}

confirm_destructive_flash() {
    local reply
    (( ASSUME_YES )) && {
        warn "--yes supplied: destructive confirmation skipped for ${DEVICE}."
        return
    }
    (( DEVICE_GIVEN )) && {
        info "Destination explicitly selected with --device: ${DEVICE}"
        return
    }
    printf '\n%sALL DATA ON %s WILL BE DESTROYED.%s\n' "${C_ERR}${C_BOLD}" "${DEVICE}" "${C_RESET}" >&2
    printf '%sType the exact device name%s (%s) to continue: ' \
        "${C_ORANGE}${C_BOLD}" "${C_RESET}" "${DEVICE}" >&2
    read -r reply
    [[ "${reply}" == "${DEVICE}" ]] || die "Device name did not match; cancelled."
}

# ---------------------------------------------------------------- layout

source_bytes() {
    if [[ -b "$1" ]]; then blockdev --getsize64 "$1"; else stat -c %s "$1"; fi
}

# GPT attribute bitmask (hex, as printed by sgdisk -i) -> sfdisk attrs string.
gpt_attrs_to_sfdisk() {
    local value=$((16#$1)) bit
    local -a out=() guid_bits=()
    (( value & 1 )) && out+=(RequiredPartition)
    (( value & 2 )) && out+=(NoBlockIOProtocol)
    (( value & 4 )) && out+=(LegacyBIOSBootable)
    for bit in {48..63}; do
        (( (value >> bit) & 1 )) && guid_bits+=("${bit}")
    done
    ((${#guid_bits[@]})) && out+=("GUID:$(IFS=,; printf '%s' "${guid_bits[*]}")")
    for bit in {3..47}; do
        (( (value >> bit) & 1 )) && warn "GPT attribute bit ${bit} cannot be preserved; dropping it."
    done
    printf '%s' "${out[*]}"
}

layout_reset() {
    L_LABEL='' L_DAMAGED=0 L_HEADER=() L_NUM=() L_START=() L_SIZE=() L_SPEC=() ROOT_IDX=''
}

# Reads a GPT that libfdisk refuses (e.g. truncated image with last-usable-LBA
# beyond the end of the file). gdisk tolerates it as long as the primary is valid.
read_layout_sgdisk() {
    local src=$1 out details number start end type uuid attrs name spec guid first
    require_commands sgdisk
    out=$(sgdisk -p "${src}" 2>&1 </dev/null) || true
    guid=$(sed -n 's/^Disk identifier (GUID): *\([0-9A-Fa-f-]*\).*/\1/p' <<< "${out}")
    [[ -n "${guid}" ]] || return 1
    first=$(sed -n 's/.*[Ff]irst usable sector is \([0-9]*\),.*/\1/p' <<< "${out}")
    L_LABEL=gpt
    L_HEADER=("label: gpt" "label-id: ${guid}")
    [[ -n "${first}" ]] && L_HEADER+=("first-lba: ${first}")
    while read -r number start end; do
        details=$(sgdisk -i "${number}" "${src}" 2>/dev/null </dev/null) || true
        type=$(sed -n 's/^Partition GUID code: *\([0-9A-Fa-f-]*\).*/\1/p' <<< "${details}")
        uuid=$(sed -n 's/^Partition unique GUID: *\([0-9A-Fa-f-]*\).*/\1/p' <<< "${details}")
        attrs=$(sed -n 's/^Attribute flags: *\([0-9A-Fa-f]*\).*/\1/p' <<< "${details}")
        name=$(sed -n "s/^Partition name: '\\(.*\\)'\$/\\1/p" <<< "${details}")
        [[ -n "${type}" && -n "${uuid}" ]] || die "Cannot read GPT entry ${number} of ${src}."
        spec="type=${type}, uuid=${uuid}"
        [[ -n "${name}" ]] && spec+=", name=\"${name//\"/}\""
        if [[ -n "${attrs}" ]]; then
            attrs=$(gpt_attrs_to_sfdisk "${attrs}")
            [[ -n "${attrs}" ]] && spec+=", attrs=\"${attrs}\""
        fi
        L_NUM+=("${number}")
        L_START+=("${start}")
        L_SIZE+=($((end - start + 1)))
        L_SPEC+=("${spec}")
    done < <(awk '/^Number/ {table = 1; next} table && $1 ~ /^[0-9]+$/ {print $1, $2, $3}' <<< "${out}")
    return 0
}

# Fills L_* for an image file or a block device.
read_layout() {
    local src=$1 dump label line node rest start size number spec verify i
    layout_reset
    if [[ -b "${src}" ]]; then L_SECTOR=$(blockdev --getss "${src}"); else L_SECTOR=512; fi
    L_TOTAL=$(( $(source_bytes "${src}") / L_SECTOR ))

    dump=$(sfdisk --dump "${src}" 2>/dev/null) || dump=''
    label=$(awk -F': *' '$1 == "label" {print $2; exit}' <<< "${dump}")
    # A GPT that libfdisk cannot validate shows up as MBR with one protective 0xEE entry.
    if [[ "${label}" == dos ]] && grep -Eq 'type= *ee([,[:space:]]|$)' <<< "${dump}"; then
        label=''
    fi

    if [[ "${label}" == dos || "${label}" == gpt ]]; then
        L_LABEL=${label}
        while IFS= read -r line; do
            case "${line}" in
                *' : '*start=*)
                    node=${line%% : *}
                    rest=${line#* : }
                    start=$(sed -n 's/.*start= *\([0-9]*\).*/\1/p' <<< "${rest}")
                    size=$(sed -n 's/.*size= *\([0-9]*\).*/\1/p' <<< "${rest}")
                    spec=$(sed -E 's/(^|, *)start= *[0-9]+//; s/(^|, *)size= *[0-9]+//; s/^, *//' <<< "${rest}")
                    number=${node#"${src}"}
                    number=${number#p}
                    [[ "${number}" =~ ^[0-9]+$ ]] || number=$((${#L_NUM[@]} + 1))
                    L_NUM+=("${number}")
                    L_START+=("${start}")
                    L_SIZE+=("${size}")
                    L_SPEC+=("${spec}")
                    ;;
                label:*|label-id:*|first-lba:*|sector-size:*|table-length:*)
                    L_HEADER+=("${line}")
                    ;;
            esac
        done <<< "${dump}"
        if [[ "${L_LABEL}" == gpt ]]; then
            require_commands sgdisk
            verify=$(sgdisk -v "${src}" 2>&1 </dev/null) || true
            grep -q 'No problems found' <<< "${verify}" || L_DAMAGED=1
        fi
    elif command -v sgdisk >/dev/null 2>&1 && read_layout_sgdisk "${src}"; then
        L_DAMAGED=1
    else
        die "No readable MBR or GPT partition table on ${src}."
    fi

    ((${#L_NUM[@]})) || die "No partitions found on ${src}."
    ROOT_IDX=0
    for i in "${!L_START[@]}"; do
        (( L_START[i] > L_START[ROOT_IDX] )) && ROOT_IDX=${i}
    done
    return 0
}

# First sector after the partition table structures at the start of the disk.
table_end_sector() {
    if [[ "${L_LABEL}" == gpt ]]; then
        printf '%s\n' $((2 + (128 * 128 + L_SECTOR - 1) / L_SECTOR))
    else
        printf '1\n'
    fi
}

first_partition_start() {
    local i first=${L_START[0]}
    for i in "${!L_START[@]}"; do
        (( L_START[i] < first )) && first=${L_START[i]}
    done
    printf '%s\n' "${first}"
}

boot_area_hash() {
    local target=$1 from to
    from=$(table_end_sector)
    to=$(first_partition_start)
    (( to > from )) || { printf 'empty\n'; return; }
    dd if="${target}" bs="${L_SECTOR}" skip="${from}" count=$((to - from)) status=none |
        sha256sum | awk '{print $1}'
}

read_magic() {
    dd if="$1" bs=1 skip="$2" count="$3" status=none 2>/dev/null | tr -d '\0'
}

describe_boot_area() {
    local src=$1 from to bytes
    from=$(table_end_sector)
    to=$(first_partition_start)
    if (( to <= from )); then
        warn "No room for a raw bootloader before the first partition."
        return
    fi
    bytes=$(( (to - from) * L_SECTOR ))
    if cmp -s -n "${bytes}" /dev/zero <(dd if="${src}" bs="${L_SECTOR}" skip="${from}" \
            count=$((to - from)) status=none 2>/dev/null); then
        warn "The area before the first partition is empty: no SD bootloader in this image."
        warn "The board will only start if its SPI flash/eMMC provides a bootloader."
        return
    fi
    if [[ "$(read_magic "${src}" $((64 * 512)) 4)" == RKNS ]]; then
        info "Bootloader: Rockchip idbloader found at sector 64."
    elif [[ "$(read_magic "${src}" $((8192 + 4)) 8)" == eGON.BT0 ]]; then
        info "Bootloader: Allwinner SPL found at 8 KiB."
        [[ "${L_LABEL}" != gpt ]] || (( 8192 >= from * L_SECTOR )) || \
            die "Allwinner SPL overlaps the GPT entry array; this layout is not supported."
    else
        info "Bootloader: raw data present before the first partition ($(human_bytes "${bytes}"))."
    fi
}

# Attach partition i of src as a loop device; result in ATTACHED.
attach_partition() {
    local src=$1 i=$2 read_only=$3 sectors
    local -a options=()
    sectors=${L_SIZE[i]}
    (( L_START[i] + sectors <= L_TOTAL )) || sectors=$((L_TOTAL - L_START[i]))
    (( sectors > 0 )) || die "Partition ${L_NUM[i]} starts beyond the end of ${src}."
    (( read_only )) && options+=(--read-only)
    ATTACHED=$(losetup --find --show "${options[@]}" --offset $((L_START[i] * L_SECTOR)) \
        --sizelimit $((sectors * L_SECTOR)) "${src}")
    LOOPS+=("${ATTACHED}")
}

fs_type() {
    blkid -p -o value -s TYPE "$1" 2>/dev/null || true
}

read_ext_geometry() {
    local device=$1 header
    header=$(dumpe2fs -h "${device}" 2>/dev/null) || \
        die "Cannot read the ext superblock of the rootfs. The image is most likely cut inside the filesystem (data lost; take the image again) or the filesystem is damaged."
    ROOT_BLOCK_SIZE=$(awk -F: '/^Block size:/ {gsub(/ /, "", $2); print $2}' <<< "${header}")
    ROOT_TOTAL_BLOCKS=$(awk -F: '/^Block count:/ {gsub(/ /, "", $2); print $2}' <<< "${header}")
    ROOT_FREE_BLOCKS=$(awk -F: '/^Free blocks:/ {gsub(/ /, "", $2); print $2}' <<< "${header}")
    [[ "${ROOT_BLOCK_SIZE}" =~ ^[0-9]+$ && "${ROOT_TOTAL_BLOCKS}" =~ ^[0-9]+$ && \
       "${ROOT_FREE_BLOCKS}" =~ ^[0-9]+$ ]] || die "Cannot read ext4 size information on ${device}."
    ROOT_FS_BYTES=$((ROOT_BLOCK_SIZE * ROOT_TOTAL_BLOCKS))
}

# ---------------------------------------------------------------- filesystem checks

kal_hint() {
    (( KAL )) && return
    printf ' Re-run with --kal to repair it.'
}

note_issue() {
    ISSUES+=("$1")
}

check_fat_readonly() {
    local device=$1 allow=$2 label=$3 rc=0
    fsck.fat -n "${device}" >&2 || rc=$?
    (( rc == 0 )) && return 0
    if (( allow && rc == 1 )); then
        note_issue "FAT ${label}: recoverable errors (dirty bit, boot sector backup, counters)"
        return 0
    fi
    die "FAT check failed on ${label} (status ${rc}).$( (( rc == 1 )) && kal_hint)"
}

check_ext_readonly() {
    local device=$1 allow=$2 label=$3 rc=0 output
    output=$(e2fsck -fn "${device}" 2>&1) || rc=$?
    [[ -z "${output}" ]] || printf '%s\n' "${output}" >&2
    if (( rc == 0 )) && dumpe2fs -h "${device}" 2>/dev/null | grep -q '^Filesystem features:.*needs_recovery'; then
        # Snapshot of a mounted filesystem: e2fsck -n skips the journal and reports OK.
        (( allow )) || die "ext ${label}: journal was not replayed (image taken from a mounted card).$(kal_hint)"
        note_issue "ext ${label}: journal not replayed (image taken while mounted)"
        return 0
    fi
    (( rc == 0 )) && return 0
    if grep -qi 'unsupported feature' <<< "${output}"; then
        die "This e2fsprogs is too old for ${label}. Update e2fsprogs (1.47+) and retry."
    fi
    if (( allow && (rc == 1 || rc == 4) )); then
        note_issue "ext ${label}: unclean filesystem (journal/orphans/counters)"
        return 0
    fi
    die "ext check failed on ${label} (status ${rc}).$( (( rc == 4 )) && kal_hint)"
}

repair_fat() {
    local device=$1 rc=0 bps backup
    fsck.fat -a -w "${device}" >&2 || rc=$?
    (( rc <= 1 )) || die "FAT repair failed on ${device} (status ${rc})."
    # fsck.fat -a never syncs the FAT32 backup boot sector; do it like 'fsck.fat -r' option 1.
    if [[ "$(read_magic "${device}" 82 8)" == "FAT32   " ]]; then
        bps=$(od -An -tu2 -j11 -N2 "${device}" | tr -d ' ')
        backup=$(od -An -tu2 -j50 -N2 "${device}" | tr -d ' ')
        if [[ "${bps}" =~ ^(512|1024|2048|4096)$ ]] && (( backup > 0 && backup < 65535 )) && \
           ! cmp -s -n "${bps}" "${device}" <(dd if="${device}" bs="${bps}" skip="${backup}" \
               count=1 status=none); then
            info "Copying the FAT32 boot sector to its backup (sector ${backup})."
            dd if="${device}" of="${TEMP_DIR}/fat-boot.bin" bs="${bps}" count=1 status=none
            dd if="${TEMP_DIR}/fat-boot.bin" of="${device}" bs="${bps}" seek="${backup}" \
                count=1 conv=notrunc,fsync status=none
        fi
    fi
}

repair_ext() {
    local device=$1 rc=0
    e2fsck -fy "${device}" >&2 || rc=$?
    (( rc <= 3 )) || die "e2fsck could not repair ${device} (status ${rc})."
}

# Check every filesystem of the layout in src. allow=1 records repairable problems
# in ISSUES instead of stopping. The root loop is kept attached in ROOT_LOOP.
ROOT_LOOP=
check_layout_filesystems() {
    local src=$1 allow=$2 check_fs=$3 i type label loop root_sectors
    ROOT_LOOP=
    for i in "${!L_NUM[@]}"; do
        label="partition ${L_NUM[i]}"
        attach_partition "${src}" "${i}" 1
        loop=${ATTACHED}
        type=$(fs_type "${loop}")
        info "Partition ${L_NUM[i]}: start ${L_START[i]}, $(human_bytes $((L_SIZE[i] * L_SECTOR))), ${type:-raw (no filesystem)}$( (( i == ROOT_IDX )) && printf ' [rootfs]')"
        if (( i == ROOT_IDX )); then
            [[ "${type}" =~ ^ext[234]$ ]] || die "The last partition must be ext2/3/4 rootfs; found '${type:-none}'."
            read_ext_geometry "${loop}"
            root_sectors=${L_SIZE[i]}
            (( L_START[i] + root_sectors <= L_TOTAL )) || root_sectors=$((L_TOTAL - L_START[i]))
            (( ROOT_FS_BYTES <= root_sectors * L_SECTOR )) || \
                die "The image is cut inside the rootfs: filesystem $(human_bytes "${ROOT_FS_BYTES}"), only $(human_bytes $((root_sectors * L_SECTOR))) present. Data is lost; take the image again."
            if (( root_sectors < L_SIZE[i] )); then
                note_issue "rootfs partition entry ends $(human_bytes $(( (L_SIZE[i] - root_sectors) * L_SECTOR ))) beyond the image (filesystem itself is complete)"
            fi
            (( check_fs )) && step "Read-only ext check: ${label}" && check_ext_readonly "${loop}" "${allow}" "${label}"
            ROOT_LOOP=${loop}
            continue
        fi
        (( L_START[i] + L_SIZE[i] <= L_START[ROOT_IDX] )) || \
            die "Partition ${L_NUM[i]} overlaps or follows the rootfs; rootfs must be the last partition."
        (( L_START[i] + L_SIZE[i] <= L_TOTAL )) || die "The image is cut inside partition ${L_NUM[i]}."
        if (( check_fs )); then
            case "${type}" in
                vfat)
                    require_commands fsck.fat
                    step "Read-only FAT check: ${label}"
                    check_fat_readonly "${loop}" "${allow}" "${label}"
                    ;;
                ext2|ext3|ext4)
                    step "Read-only ext check: ${label}"
                    check_ext_readonly "${loop}" "${allow}" "${label}"
                    ;;
                '') ;;
                *) warn "Partition ${L_NUM[i]} has ${type}; it is copied as-is without checks." ;;
            esac
        fi
        detach_loop "${loop}"
    done
}

# Inspect an image file or a card. Leaves L_* and ROOT_* describing it and the
# root partition attached read-only in ROOT_LOOP.
inspect_source() {
    local src=$1 allow=$2 check_fs=$3 issue
    ISSUES=()
    read_layout "${src}"
    info "Partition table: ${L_LABEL^^}, ${#L_NUM[@]} partition(s), sector ${L_SECTOR} bytes"
    if (( L_DAMAGED )); then
        note_issue "GPT is damaged: backup header missing or misplaced (typical after dd + truncate)"
    fi
    describe_boot_area "${src}"
    check_layout_filesystems "${src}" "${allow}" "${check_fs}"
    ((${#ISSUES[@]})) || return 0
    for issue in "${ISSUES[@]}"; do
        warn "Found: ${issue}"
    done
    (( allow )) || die "${#ISSUES[@]} problem(s) found in ${src}.$(kal_hint)"
    REPAIR_NEEDED=1
    warn "--kal: these problems will be repaired on the copy; ${src} itself stays untouched."
}

# Strict re-check without --kal tolerance (used on outputs we produced).
strict_inspect() {
    local target=$1 saved=${KAL}
    KAL=0
    inspect_source "${target}" 0 1
    KAL=${saved}
    [[ -z "${ROOT_LOOP}" ]] || detach_loop "${ROOT_LOOP}"
    ROOT_LOOP=
}

# Write the layout in L_* to target. root_sectors=0 grows rootfs to the end.
write_partition_table() {
    local target=$1 root_sectors=$2 script i size before after verify
    ensure_temp_dir
    script=${TEMP_DIR}/layout.sfdisk
    {
        printf '%s\n' "${L_HEADER[@]}"
        printf 'unit: sectors\n\n'
        for i in "${!L_NUM[@]}"; do
            size=", size=${L_SIZE[i]}"
            if (( i == ROOT_IDX )); then
                if (( root_sectors > 0 )); then size=", size=${root_sectors}"; else size=''; fi
            fi
            printf 'start=%s%s%s\n' "${L_START[i]}" "${size}" "${L_SPEC[i]:+, ${L_SPEC[i]}}"
        done
    } > "${script}"

    before=$(boot_area_hash "${target}")
    dd if="${target}" of="${TEMP_DIR}/mbr-code.bin" bs=440 count=1 status=none
    sfdisk --no-reread --no-tell-kernel --wipe never --wipe-partitions never -q \
        "${target}" < "${script}" >/dev/null
    dd if="${TEMP_DIR}/mbr-code.bin" of="${target}" bs=440 count=1 conv=notrunc,fsync status=none
    sync
    after=$(boot_area_hash "${target}")
    [[ "${before}" == "${after}" ]] || die "The bootloader area changed while writing the partition table of ${target}."
    if [[ "${L_LABEL}" == gpt ]]; then
        verify=$(sgdisk -v "${target}" 2>&1 </dev/null) || true
        grep -q 'No problems found' <<< "${verify}" || {
            printf '%s\n' "${verify}" >&2
            die "GPT on ${target} is still invalid after rewriting it."
        }
    fi
}

# ---------------------------------------------------------------- data transfer

copy_with_bar() {
    local input=$1 output=$2 bytes=$3
    if command -v pv >/dev/null 2>&1; then
        dd if="${input}" bs=16M count="${bytes}" iflag=count_bytes,fullblock status=none |
            pv --progress --timer --eta --rate --bytes --size "${bytes}" |
            dd of="${output}" bs=16M iflag=fullblock conv=sparse,notrunc status=none
    else
        warn "pv is not installed; using dd numeric progress."
        dd if="${input}" of="${output}" bs=16M count="${bytes}" \
            iflag=count_bytes,fullblock conv=sparse,notrunc status=progress
    fi
}

write_with_bar() {
    local input=$1 output=$2 bytes=$3
    if command -v pv >/dev/null 2>&1; then
        dd if="${input}" bs=16M count="${bytes}" iflag=count_bytes,fullblock status=none |
            pv --progress --timer --eta --rate --bytes --size "${bytes}" |
            dd of="${output}" bs=16M iflag=fullblock oflag=direct conv=fsync status=none
    else
        warn "pv is not installed; using dd numeric progress."
        dd if="${input}" of="${output}" bs=16M count="${bytes}" iflag=count_bytes,fullblock \
            oflag=direct conv=fsync status=progress
    fi
}

hash_prefix_with_bar() {
    local file=$1 bytes=$2
    if command -v pv >/dev/null 2>&1; then
        dd if="${file}" bs=16M count="${bytes}" iflag=count_bytes,fullblock status=none |
            pv --progress --timer --eta --rate --bytes --size "${bytes}" |
            sha256sum | awk '{print $1}'
    else
        dd if="${file}" bs=16M count="${bytes}" iflag=count_bytes,fullblock status=none |
            sha256sum | awk '{print $1}'
    fi
}

# ---------------------------------------------------------------- backup / shrink

prepare_output_image() {
    local output_image=$1
    [[ "${output_image}" != /dev/* ]] || die "Image output must be a regular file, not a device."
    mkdir -p -- "$(dirname -- "${output_image}")"
    if [[ -e "${output_image}" ]]; then
        (( FORCE )) || die "Image already exists: ${output_image}. Use --force to overwrite it."
        warn "Overwriting existing image because --force was supplied: ${output_image}"
        rm -f -- "${output_image}"
    fi
}

compact_source_to_image() {
    local source=$1 output_image=$2 check_fs=$3
    local root_offset_bytes root_start root_avail_sectors tail_sectors
    local minimum_blocks reserve_blocks target_fs_blocks partition_fs_blocks
    local required_root_sectors target_end root_target_sectors root_target_bytes
    local source_root_end fs_used_blocks i type loop owner_uid owner_gid sha_file image_hash

    step "Inspecting source ${source}"
    inspect_source "${source}" "${KAL}" "${check_fs}"
    root_start=${L_START[ROOT_IDX]}
    root_offset_bytes=$((root_start * L_SECTOR))
    root_avail_sectors=${L_SIZE[ROOT_IDX]}
    (( root_start + root_avail_sectors <= L_TOTAL )) || root_avail_sectors=$((L_TOTAL - root_start))
    tail_sectors=0
    [[ "${L_LABEL}" == gpt ]] && tail_sectors=${GPT_TAIL_SECTORS}
    fs_used_blocks=$((ROOT_TOTAL_BLOCKS - ROOT_FREE_BLOCKS))

    if (( IMAGE_BYTES_GIVEN )); then
        (( IMAGE_BYTES % L_SECTOR == 0 )) || die "Image size must be divisible by sector size ${L_SECTOR}."
        (( IMAGE_BYTES < $(source_bytes "${source}") )) || die "Target image must be smaller than the source."
        (( IMAGE_BYTES > root_offset_bytes + tail_sectors * L_SECTOR )) || die "Target image ends before rootfs begins."
    fi

    ensure_temp_dir
    info "Source root: partition ${L_NUM[ROOT_IDX]} ($(human_bytes $((root_avail_sectors * L_SECTOR))))"
    info "Output:      ${output_image}"
    info "ext4 usage:  $(human_bytes $((fs_used_blocks * ROOT_BLOCK_SIZE))) allocated"
    if (( IMAGE_BYTES_GIVEN )); then
        info "Requested final size: $(human_bytes "${IMAGE_BYTES}") (${IMAGE_BYTES} bytes)"
    else
        info "Free space retained after compaction: $(human_bytes "${FREE_BYTES}")"
    fi

    step "[1/9] Copying partition table, raw bootloader area and boot partitions"
    copy_with_bar "${source}" "${output_image}" "${root_offset_bytes}"

    step "[2/9] Copying only allocated ext4 blocks"
    e2image -rap -O "${root_offset_bytes}" "${ROOT_LOOP}" "${output_image}"
    detach_loop "${ROOT_LOOP}"
    ROOT_LOOP=
    (( $(stat -c %s "${output_image}") >= root_offset_bytes + ROOT_FS_BYTES )) || \
        truncate -s $((root_offset_bytes + ROOT_FS_BYTES)) "${output_image}"

    step "[3/9] Repairing the cloned ext4 filesystem (source stays read-only)"
    loop=$(losetup --find --show --offset "${root_offset_bytes}" \
        --sizelimit "${ROOT_FS_BYTES}" "${output_image}")
    LOOPS+=("${loop}")
    repair_ext "${loop}"
    step "[4/9] Minimizing the cloned ext4 filesystem"
    resize2fs -p -M "${loop}"
    repair_ext "${loop}"
    minimum_blocks=$(dumpe2fs -h "${loop}" 2>/dev/null | awk -F: '/^Block count:/ {gsub(/ /, "", $2); print $2}')
    [[ "${minimum_blocks}" =~ ^[0-9]+$ ]] || die "Cannot read the minimized ext4 size."
    info "Safe minimum ext4 size after compaction: $(human_bytes $((minimum_blocks * ROOT_BLOCK_SIZE)))"
    source_root_end=$((root_start + root_avail_sectors))

    if (( IMAGE_BYTES_GIVEN )); then
        target_end=$(( (IMAGE_BYTES / L_SECTOR - tail_sectors) / ALIGNMENT_SECTORS * ALIGNMENT_SECTORS ))
        (( target_end > source_root_end )) && target_end=${source_root_end}
    else
        reserve_blocks=$(((FREE_BYTES + ROOT_BLOCK_SIZE - 1) / ROOT_BLOCK_SIZE))
        target_fs_blocks=$((minimum_blocks + reserve_blocks))
        (( target_fs_blocks > ROOT_TOTAL_BLOCKS )) && target_fs_blocks=${ROOT_TOTAL_BLOCKS}
        required_root_sectors=$(((target_fs_blocks * ROOT_BLOCK_SIZE + L_SECTOR - 1) / L_SECTOR))
        target_end=$(((root_start + required_root_sectors + ALIGNMENT_SECTORS - 1) / ALIGNMENT_SECTORS * ALIGNMENT_SECTORS))
        (( target_end > source_root_end )) && target_end=${source_root_end}
        IMAGE_BYTES=$(((target_end + tail_sectors) * L_SECTOR))
    fi

    root_target_sectors=$((target_end - root_start))
    (( root_target_sectors > 0 )) || die "Target image ends before the root filesystem begins."
    root_target_bytes=$((root_target_sectors * L_SECTOR))
    partition_fs_blocks=$((root_target_bytes / ROOT_BLOCK_SIZE))
    (( partition_fs_blocks >= minimum_blocks )) || die "Data cannot fit safely: partition=${partition_fs_blocks}, minimum=${minimum_blocks} blocks."
    if (( IMAGE_BYTES_GIVEN )); then
        target_fs_blocks=${partition_fs_blocks}
    else
        (( target_fs_blocks > partition_fs_blocks )) && target_fs_blocks=${partition_fs_blocks}
    fi
    (( target_fs_blocks > ROOT_TOTAL_BLOCKS )) && target_fs_blocks=${ROOT_TOTAL_BLOCKS}
    (( target_fs_blocks >= minimum_blocks )) || die "Calculated ext4 target is smaller than its safe minimum."
    info "Compact image size: $(human_bytes "${IMAGE_BYTES}") (${IMAGE_BYTES} bytes)"
    info "ext4 target: $(human_bytes $((target_fs_blocks * ROOT_BLOCK_SIZE))); minimum: $(human_bytes $((minimum_blocks * ROOT_BLOCK_SIZE)))"

    step "[5/9] Restoring the retained free space in compact ext4"
    if (( target_fs_blocks > minimum_blocks )); then
        resize2fs -p "${loop}" "${target_fs_blocks}"
    fi
    repair_ext "${loop}"
    detach_loop "${loop}"

    step "[6/9] Trimming to ${IMAGE_BYTES} bytes and writing a fresh ${L_LABEL^^} partition table"
    truncate -s "${IMAGE_BYTES}" "${output_image}"
    L_TOTAL=$((IMAGE_BYTES / L_SECTOR))
    write_partition_table "${output_image}" "${root_target_sectors}"
    ok "Partition table rebuilt; GUIDs/IDs preserved, bootloader area unchanged."

    step "[7/9] Cleaning the cloned boot partitions"
    for i in "${!L_NUM[@]}"; do
        (( i == ROOT_IDX )) && continue
        attach_partition "${output_image}" "${i}" 0
        type=$(fs_type "${ATTACHED}")
        case "${type}" in
            vfat) require_commands fsck.fat; repair_fat "${ATTACHED}" ;;
            ext2|ext3|ext4) repair_ext "${ATTACHED}" ;;
        esac
        detach_loop "${ATTACHED}"
    done

    step "[8/9] Final read-only verification of the complete image"
    strict_inspect "${output_image}"
    ok "Image partition table, bootloader area and filesystems passed strict checks."

    step "[9/9] Calculating SHA-256"
    sha_file=${output_image}.sha256
    image_hash=$(hash_prefix_with_bar "${output_image}" "$(stat -c %s "${output_image}")")
    printf '%s  %s\n' "${image_hash}" "$(basename -- "${output_image}")" | tee "${sha_file}"

    owner_uid=${SUDO_UID:-${PKEXEC_UID:-0}}
    owner_gid=$(getent passwd "${owner_uid}" | cut -d: -f4)
    owner_gid=${owner_gid:-0}
    chown "${owner_uid}:${owner_gid}" "${output_image}" "${sha_file}"
    sync

    ok "Compact image created successfully."
    info "Logical image size: $(stat -c %s "${output_image}") bytes"
    info "Actual disk usage:  $(du -h "${output_image}" | awk '{print $1}') (sparse file)"
    info "Image:              ${output_image}"
    info "Checksum:           ${sha_file}"
}

backup_image() {
    select_device
    describe_device
    unmount_device

    if [[ -z "${IMAGE}" ]]; then
        IMAGE="$(pwd)/orange-pi-compact-$(date +%F).img"
    else
        IMAGE=$(readlink -m -- "${IMAGE}")
    fi
    prepare_output_image "${IMAGE}"
    # A card pulled from a running board is normally "dirty"; the clone is repaired
    # and strictly verified, so the source filesystems are not pre-checked.
    compact_source_to_image "${DEVICE}" "${IMAGE}" 0
}

shrink_image() {
    local input_bytes output_bytes

    IMAGE=$(readlink -f -- "${IMAGE}") || die "Image does not exist: ${IMAGE}"
    [[ -f "${IMAGE}" ]] || die "Not a regular image file: ${IMAGE}"
    input_bytes=$(stat -c %s "${IMAGE}")
    (( input_bytes > 0 )) || die "Image is empty."

    if [[ -z "${OUTPUT}" ]]; then
        case "${IMAGE}" in
            *.img) OUTPUT=${IMAGE%.img}.compact.img ;;
            *) OUTPUT=${IMAGE}.compact.img ;;
        esac
    else
        OUTPUT=$(readlink -m -- "${OUTPUT}")
    fi
    [[ "${OUTPUT}" != "${IMAGE}" ]] || die "Shrink output must differ from the source image."
    [[ ! -e "${OUTPUT}" || ! "${OUTPUT}" -ef "${IMAGE}" ]] || die "Shrink output points to the source image."
    prepare_output_image "${OUTPUT}"

    info "Source image: ${IMAGE} ($(human_bytes "${input_bytes}"))"
    compact_source_to_image "${IMAGE}" "${OUTPUT}" 1

    output_bytes=$(stat -c %s "${OUTPUT}")
    if (( output_bytes >= input_bytes )); then
        warn "The filesystem was already compact; output is not smaller than the source."
    else
        info "Removed $(human_bytes "$((input_bytes - output_bytes))") of unused image tail."
    fi
    ok "Original image was not modified: ${IMAGE}"
}

# ---------------------------------------------------------------- flash

full_verify_target() {
    local image=$1 target=$2 bytes=$3 expected actual
    step "Full verification: hashing ${bytes} bytes from the image"
    expected=$(hash_prefix_with_bar "${image}" "${bytes}")
    step "Full verification: reading and hashing ${bytes} bytes from ${target}"
    actual=$(hash_prefix_with_bar "${target}" "${bytes}")
    [[ "${actual}" == "${expected}" ]] || die "Full verification failed: image=${expected}, card=${actual}."
    ok "Full SHA-256 verification passed: ${actual}"
}

flash_image() {
    local image_bytes target_bytes write_bytes needed expected_hash actual_hash
    local i type root_tail

    [[ -n "${IMAGE}" ]] || die "--flash requires --image FILE."
    IMAGE=$(readlink -f -- "${IMAGE}") || die "Image does not exist: ${IMAGE}"
    [[ -f "${IMAGE}" ]] || die "Not a regular image file: ${IMAGE}"
    image_bytes=$(stat -c %s "${IMAGE}")
    (( image_bytes > 0 )) || die "Image is empty."

    select_device
    describe_device
    target_bytes=$(blockdev --getsize64 "${DEVICE}")
    [[ "${IMAGE}" != "${DEVICE}" ]] || die "Image and destination cannot be the same."

    step "[1/8] Verifying image before destructive write"
    inspect_source "${IMAGE}" "${KAL}" 1
    detach_loop "${ROOT_LOOP}"
    ROOT_LOOP=
    (( $(blockdev --getss "${DEVICE}") == L_SECTOR )) || die "Card sector size differs from the image (${L_SECTOR})."

    write_bytes=${image_bytes}
    root_tail=0
    [[ "${L_LABEL}" == gpt ]] && root_tail=34
    if (( image_bytes > target_bytes )); then
        # Only the bytes up to the end of the rootfs data matter.
        needed=$(( (L_START[ROOT_IDX] * L_SECTOR + ROOT_FS_BYTES + L_SECTOR - 1) / L_SECTOR * L_SECTOR ))
        if (( needed + root_tail * L_SECTOR <= target_bytes )); then
            (( KAL )) || die "Image ($(human_bytes "${image_bytes}")) is bigger than the card ($(human_bytes "${target_bytes}")), but its tail is unused.$(kal_hint)"
            warn "--kal: image is bigger than the card; writing only the used $(human_bytes "${needed}")."
            write_bytes=${needed}
            REPAIR_NEEDED=1
        else
            die "Card is too small: card=${target_bytes}, data=${needed} bytes. Make a compact copy first: ${PROGRAM} --shrink --image ${IMAGE}$( (( KAL )) && printf ' --kal')"
        fi
    fi

    if [[ -f "${IMAGE}.sha256" ]]; then
        step "Checking saved SHA-256 file"
        expected_hash=$(awk 'NR == 1 {print $1}' "${IMAGE}.sha256")
        [[ "${expected_hash}" =~ ^[[:xdigit:]]{64}$ ]] || die "Invalid checksum file: ${IMAGE}.sha256"
        actual_hash=$(hash_prefix_with_bar "${IMAGE}" "${image_bytes}")
        [[ "${actual_hash}" == "${expected_hash}" ]] || die "Image checksum mismatch: expected=${expected_hash}, actual=${actual_hash}."
        ok "Saved image checksum is valid: ${actual_hash}"
    else
        warn "No ${IMAGE}.sha256 file found; image checks passed, continuing."
    fi

    step "[2/8] Preparing destination card"
    unmount_device
    confirm_destructive_flash
    if (( CHECK_MEMORY )); then
        run_memory_check 1
    fi

    step "[3/8] Writing $(human_bytes "${write_bytes}") to ${DEVICE}"
    write_with_bar "${IMAGE}" "${DEVICE}" "${write_bytes}"
    blockdev --flushbufs "${DEVICE}"
    sync
    release_automounts

    step "[4/8] Byte verification"
    if (( FULL_VERIFY )); then
        full_verify_target "${IMAGE}" "${DEVICE}" "${write_bytes}"
    else
        info "Skipped. Use --full-verify for a complete byte comparison."
    fi

    step "[5/8] Rebuilding the ${L_LABEL^^} partition table for this card; rootfs fills the card"
    L_TOTAL=$((target_bytes / L_SECTOR))
    write_partition_table "${DEVICE}" 0
    blockdev --flushbufs "${DEVICE}"
    reread_partitions "${DEVICE}"
    release_automounts
    read_layout "${DEVICE}"
    (( ! L_DAMAGED )) || die "Partition table on ${DEVICE} is still damaged."
    ok "Partition table is valid; bootloader area is unchanged."

    ensure_temp_dir
    if (( REPAIR_NEEDED )); then
        step "[6/8] --kal: repairing filesystems on the card"
        for i in "${!L_NUM[@]}"; do
            attach_partition "${DEVICE}" "${i}" 0
            type=$(fs_type "${ATTACHED}")
            case "${type}" in
                vfat) info "Repairing FAT on partition ${L_NUM[i]}"; repair_fat "${ATTACHED}" ;;
                ext2|ext3|ext4) info "Repairing ext on partition ${L_NUM[i]}"; repair_ext "${ATTACHED}" ;;
            esac
            detach_loop "${ATTACHED}"
        done
    else
        step "[6/8] No repairs needed"
    fi

    step "[7/8] Strict checks of the flashed filesystems"
    strict_inspect "${DEVICE}"
    ok "Flashed partition table, bootloader area and filesystems passed strict checks."

    step "[8/8] Growing rootfs to the full partition"
    attach_partition "${DEVICE}" "${ROOT_IDX}" 0
    repair_ext "${ATTACHED}"
    resize2fs -p "${ATTACHED}"
    check_ext_readonly "${ATTACHED}" 0 "rootfs"
    detach_loop "${ATTACHED}"
    blockdev --flushbufs "${DEVICE}"
    sync
    reread_partitions "${DEVICE}"
    ok "Flash completed successfully. It is safe to remove ${DEVICE}."
    info "Rootfs now uses $(human_bytes $(( (L_TOTAL - L_START[ROOT_IDX]) * L_SECTOR ))) of the card."
}

# ---------------------------------------------------------------- memory check

# Probe the card with f3probe: detects counterfeit capacity and dead memory areas.
# destructive=1 skips restoring the probed blocks (only before flashing).
run_memory_check() {
    local destructive=$1 rc=0 output usable announced
    local -a args=(--time-ops)
    require_commands f3probe
    (( destructive )) && args+=(--destructive)
    step "Checking the card memory with f3probe$( (( destructive )) && printf ' (destructive, before writing)')"
    info "This usually takes from a few seconds to 15 minutes; please wait."
    output=$(f3probe "${args[@]}" "${DEVICE}" 2>&1 | tee /dev/stderr) || rc=$?
    usable=$(sed -n 's/^[[:space:]]*\*Usable\* size:[[:space:]]*//p' <<< "${output}" | head -n 1)
    announced=$(sed -n 's/^[[:space:]]*Announced size:[[:space:]]*//p' <<< "${output}" | head -n 1)
    usable=${usable%% (*}
    announced=${announced%% (*}
    if (( rc == 0 )) && grep -q '^Good news' <<< "${output}"; then
        ok "Card memory is genuine: ${usable:-?} usable of ${announced:-?} announced."
        return 0
    fi
    if grep -q '^Bad news' <<< "${output}"; then
        die "Card ${DEVICE} is FAKE or DAMAGED: only ${usable:-?} of ${announced:-?} actually works. Do not use it."
    fi
    die "f3probe could not check ${DEVICE} (status ${rc}). See its output above."
}

check_memory_mode() {
    local reply
    select_device
    describe_device
    unmount_device
    warn "f3probe temporarily overwrites parts of ${DEVICE} and restores them from RAM."
    warn "If the probe is interrupted or the card is bad, data on the card can be lost."
    if (( ! ASSUME_YES )); then
        printf '%sCheck the card now?%s [y/N] ' "${C_BOLD}" "${C_RESET}" >&2
        read -r reply
        [[ "${reply}" =~ ^[Yy]$ ]] || die "Cancelled by user."
    fi
    run_memory_check 0
}

main() {
    trap cleanup EXIT
    trap on_signal INT TERM
    trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

    parse_args "$@"
    require_commands lsblk findmnt blockdev readlink numfmt awk sed sort stat du sha256sum

    if [[ "${MODE}" == list ]]; then
        list_disks
        exit 0
    fi

    become_root
    require_commands dd sfdisk losetup udevadm blkid e2fsck resize2fs dumpe2fs e2image \
        truncate getent cut tee od cmp mktemp

    case "${MODE}" in
        backup) backup_image ;;
        flash) flash_image ;;
        shrink) shrink_image ;;
        check) check_memory_mode ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
