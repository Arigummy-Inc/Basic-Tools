#!/usr/bin/env bash
# Safe Raspberry Pi SD-card backup/shrink/flash utility.

set -Eeuo pipefail
shopt -s inherit_errexit 2>/dev/null || true

readonly PROGRAM=${0##*/}
readonly DEFAULT_FREE_BYTES=$((1024 * 1024 * 1024))
readonly ALIGNMENT_SECTORS=2048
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
FAT_DIRTY_ACCEPTED=0
SOURCE_LOOP_DEVICE=
LOOP_DEVICE=
TEMP_DIR=

if [[ -t 2 && -z "${NO_COLOR:-}" ]]; then
    C_RED=$'\033[38;5;196m'
    C_RASPBERRY=$'\033[38;5;197m'
    C_GREEN=$'\033[38;5;82m'
    C_DARK_GREEN=$'\033[38;5;34m'
    C_BOLD=$'\033[1m'
    C_RESET=$'\033[0m'
else
    C_RED= C_RASPBERRY= C_GREEN= C_DARK_GREEN= C_BOLD= C_RESET=
fi

log()  { printf '%s[%(%H:%M:%S)T]%s %s\n' "${C_DARK_GREEN}" -1 "${C_RESET}" "$*" >&2; }
info() { log "${C_GREEN}${C_BOLD}INFO:${C_RESET} $*"; }
step() { log "${C_RASPBERRY}${C_BOLD}==>${C_RESET} ${C_GREEN}$*${C_RESET}"; }
ok()   { log "${C_GREEN}${C_BOLD}OK:${C_RESET} $*"; }
warn() { log "${C_RASPBERRY}${C_BOLD}WARN:${C_RESET} $*"; }
die()  { log "${C_RED}${C_BOLD}ERROR:${C_RESET} $*"; exit 1; }

usage() {
    local h= a= g= b= r=
    if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
        h=$'\033[38;5;197m'
        a=$'\033[38;5;82m'
        g=$'\033[38;5;34m'
        b=$'\033[1m'
        r=$'\033[0m'
    fi
    cat <<EOF
${h}${b}Raspberry Pi SD Tool${r}

${g}${b}Usage:${r}
  ${a}${PROGRAM}${r} ${h}--backup${r} [OPTIONS]
  ${a}${PROGRAM}${r} ${h}--flash${r}  [OPTIONS]
  ${a}${PROGRAM}${r} ${h}--shrink${r} [OPTIONS]
  ${a}${PROGRAM}${r} ${h}--list${r}
  ${a}${PROGRAM}${r} ${h}--check-memory${r} [-d DEVICE]

${g}${b}Modes:${r}
  ${h}--backup${r}               Copy a Raspberry Pi SD card and shrink the image safely.
  ${h}--flash${r}                Write an image, then expand rootfs to fill the SD card.
  ${h}--shrink${r}               Create a compact copy of an existing image.
  ${h}--list${r}                 Show candidate removable disks and exit.

${g}${b}Options:${r}
  ${a}-d, --device DEVICE${r}    Source/target whole disk, for example /dev/sdb.
                         If omitted, the only safe removable disk is selected.
                         With --flash, an explicit device does not need re-entry.
  ${a}-i, --image FILE${r}       Backup output or flash/shrink input. Backup default:
                         ./raspberry-pi-compact-YYYY-MM-DD.img
  ${a}-o, --output FILE${r}      Shrink output. Default: INPUT.compact.img.
  ${a}--size-bytes N${r}         Force an exact backup/shrink size instead of automatic sizing.
  ${a}--free-bytes N${r}         Free ext4 space retained in an automatically sized image
                         (default: ${DEFAULT_FREE_BYTES}, i.e. 1 GiB).
  ${a}--full-verify${r}          After flashing, compare all written bytes using SHA-256.
                         This is slow because it reads the complete SD card again.
  ${a}--check-memory${r}         Probe the card with f3probe for fake capacity and dead
                         memory. Alone: non-destructive check of the card.
                         With --flash: destructive probe right before writing.
  ${a}-k, --kal${r}              Accept a FAT boot partition whose only problem is the
                         "dirty bit" (not cleanly unmounted). Any other FAT error
                         still stops the script. With --flash the dirty bit is
                         cleared on the card after writing.
  ${a}-y, --yes${r}              Do not ask for interactive confirmation.
  ${a}-f, --force${r}            Permit overwriting an existing backup/shrink output.
  ${a}-h, --help${r}             Show this help.

${g}${b}Examples:${r}
  ${a}sudo ./${PROGRAM}${r} ${h}--backup${r} --device /dev/sdb --image ./raspberry.img
  ${a}sudo ./${PROGRAM}${r} ${h}--flash${r}  --device /dev/sdb --image ./raspberry.img
  ${a}sudo ./${PROGRAM}${r} ${h}--flash${r}  --device /dev/sdb --image ./raspberry.img --yes
  ${a}sudo ./${PROGRAM}${r} ${h}--flash${r}  --device /dev/sdb --image ./raspberry.img --kal
  ${a}sudo ./${PROGRAM}${r} ${h}--shrink${r} --image ./full.img --output ./compact.img
EOF
}

cleanup() {
    local rc=$?
    if [[ -n "${LOOP_DEVICE}" ]]; then
        losetup -d "${LOOP_DEVICE}" 2>/dev/null || true
        LOOP_DEVICE=
    fi
    if [[ -n "${SOURCE_LOOP_DEVICE}" ]]; then
        losetup -d "${SOURCE_LOOP_DEVICE}" 2>/dev/null || true
        SOURCE_LOOP_DEVICE=
    fi
    if [[ -n "${TEMP_DIR}" && -d "${TEMP_DIR}" ]]; then
        rm -rf -- "${TEMP_DIR}"
    fi
    if (( rc != 0 )); then
        log "${C_RED}${C_BOLD}Stopped with status ${rc}.${C_RESET} See the error above."
    fi
    exit "${rc}"
}

on_signal() {
    warn "Interrupted by user."
    exit 130
}

on_error() {
    local rc=$1 line=$2 command=$3
    log "${C_RED}${C_BOLD}Command failed${C_RESET} at line ${line} (status ${rc}): ${command}"
}

trap cleanup EXIT
trap on_signal INT TERM
trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR

require_commands() {
    local command
    for command in "$@"; do
        command -v "${command}" >/dev/null 2>&1 || die "Required command is missing: ${command}"
    done
}

human_bytes() {
    numfmt --to=iec-i --suffix=B "$1"
}

parse_args() {
    while (($#)); do
        case "$1" in
            --backup)
                [[ -z "${MODE}" ]] || die "Choose exactly one mode."
                MODE=backup
                ;;
            --flash)
                [[ -z "${MODE}" ]] || die "Choose exactly one mode."
                MODE=flash
                ;;
            --shrink)
                [[ -z "${MODE}" ]] || die "Choose exactly one mode."
                MODE=shrink
                ;;
            --list)
                [[ -z "${MODE}" ]] || die "Choose exactly one mode."
                MODE=list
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

list_disks() {
    local disk header_color= header_reset=
    if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
        header_color=$'\033[38;5;82m\033[1m'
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
    local mountpoint
    mapfile -t mounts < <(mounted_children | awk 'NF' | sort -r)
    ((${#mounts[@]})) || return 0

    warn "Mounted filesystems must be unmounted: ${mounts[*]}"
    if (( ! ASSUME_YES )); then
        printf '%sUnmount them and continue?%s [y/N] ' "${C_RASPBERRY}${C_BOLD}" "${C_RESET}" >&2
        read -r reply
        [[ "${reply}" =~ ^[Yy]$ ]] || die "Cancelled by user."
    fi
    for mountpoint in "${mounts[@]}"; do
        step "Unmounting ${mountpoint}"
        umount -- "${mountpoint}" || die "Cannot unmount ${mountpoint}. Close programs using it."
    done
    ok "All card filesystems are unmounted."
}

confirm_destructive_flash() {
    (( ASSUME_YES )) && {
        warn "--yes supplied: destructive confirmation skipped for ${DEVICE}."
        return
    }
    (( DEVICE_GIVEN )) && {
        info "Destination explicitly selected with --device: ${DEVICE}"
        return
    }
    printf '\n%sALL DATA ON %s WILL BE DESTROYED.%s\n' "${C_RED}${C_BOLD}" "${DEVICE}" "${C_RESET}" >&2
    printf '%sType the exact device name%s (%s) to continue: ' \
        "${C_RASPBERRY}${C_BOLD}" "${C_RESET}" "${DEVICE}" >&2
    read -r reply
    [[ "${reply}" == "${DEVICE}" ]] || die "Device name did not match; cancelled."
}

partition_info() {
    local disk=$1
    lsblk -bnrpo NAME,TYPE,START,SIZE,FSTYPE "${disk}"
}

find_single_partition_by_fs() {
    local disk=$1 fs_regex=$2 description=$3
    local -a matches=()
    local name type start size fstype
    while read -r name type start size fstype; do
        [[ "${type}" == part && "${fstype}" =~ ${fs_regex} ]] || continue
        matches+=("${name}")
    done < <(partition_info "${disk}")
    ((${#matches[@]} == 1)) || die "Expected exactly one ${description} partition on ${disk}; found ${#matches[@]}."
    printf '%s\n' "${matches[0]}"
}

run_fsck_ext4_repair() {
    local device=$1 rc=0
    e2fsck -fy "${device}" || rc=$?
    (( rc <= 1 )) || die "e2fsck failed on ${device} (status ${rc})."
}

run_fsck_ext4_readonly() {
    local device=$1 rc=0
    e2fsck -fn "${device}" || rc=$?
    (( rc == 0 )) || die "Final ext4 check failed on ${device} (status ${rc})."
}

run_fsck_fat_repair() {
    local device=$1 rc=0
    fsck.fat -a -V "${device}" || rc=$?
    (( rc <= 1 )) || die "FAT repair failed on ${device} (status ${rc})."
}

# Returns success when a line of `fsck.fat -n` output only reports the FAT
# "dirty" flag (or the matching boot-sector/backup difference it causes).
is_benign_fat_dirty_line() {
    local line=$1
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    case "${line}" in
        ''|'fsck.fat '*|'Leaving filesystem unchanged.') return 0 ;;
        'There are differences between boot sector and its backup.') return 0 ;;
        'This is mostly harmless. Differences: (offset:original/backup)') return 0 ;;
        'Not automatically fixing this.') return 0 ;;
        'Dirty bit is set.'*|'Automatically removing dirty bit.') return 0 ;;
        *': '[0-9]*' files, '[0-9]*'/'[0-9]*' clusters') return 0 ;;
    esac
    # FAT32 keeps the dirty flag in bit 0 of boot-sector byte 65 (0x41).
    if [[ "${line}" =~ ^65:([[:xdigit:]]{2})/([[:xdigit:]]{2})$ ]]; then
        (( (16#${BASH_REMATCH[1]} ^ 16#${BASH_REMATCH[2]}) == 1 )) && return 0
    fi
    return 1
}

# Usage: run_fsck_fat_readonly DEVICE [ALLOW_DIRTY]   (ALLOW_DIRTY defaults to --kal)
run_fsck_fat_readonly() {
    local device=$1 allow_dirty=${2:-${KAL}} rc=0 output line
    local -a unexpected=()
    output=$(fsck.fat -n "${device}" 2>&1) || rc=$?
    [[ -z "${output}" ]] || printf '%s\n' "${output}" >&2
    (( rc == 0 )) && return 0
    (( allow_dirty && rc == 1 )) || die "Final FAT check failed on ${device} (status ${rc})."

    while IFS= read -r line; do
        is_benign_fat_dirty_line "${line}" || unexpected+=("${line}")
    done <<< "${output}"
    if ((${#unexpected[@]})); then
        log "Unexpected FAT problems: $(printf '[%s] ' "${unexpected[@]}")"
        die "FAT check on ${device} found more than a dirty bit (status ${rc}); --kal does not cover this."
    fi
    FAT_DIRTY_ACCEPTED=1
    warn "FAT on ${device} has only the dirty bit set; accepted because --kal was supplied."
}

clear_target_fat_dirty_bit() {
    local target=$1 boot_part
    boot_part=$(find_single_partition_by_fs "${target}" '^(vfat|fat|fat32)$' 'FAT boot')
    step "Clearing the FAT dirty bit on ${boot_part} (--kal)"
    run_fsck_fat_repair "${boot_part}"
    run_fsck_fat_readonly "${boot_part}" 0
    ok "FAT boot partition on the card is clean."
}

copy_with_bar() {
    local input=$1 output=$2 bytes=$3
    if command -v pv >/dev/null 2>&1; then
        dd if="${input}" bs=16M count="${bytes}" iflag=count_bytes,fullblock status=none |
            pv --progress --timer --eta --rate --bytes --size "${bytes}" |
            dd of="${output}" bs=16M iflag=fullblock conv=sparse status=none
    else
        warn "pv is not installed; using dd numeric progress."
        dd if="${input}" of="${output}" bs=16M count="${bytes}" \
            iflag=count_bytes,fullblock conv=sparse status=progress
    fi
}

write_with_bar() {
    local input=$1 output=$2 bytes=$3
    if command -v pv >/dev/null 2>&1; then
        pv --progress --timer --eta --rate --bytes --size "${bytes}" "${input}" |
            dd of="${output}" bs=16M iflag=fullblock oflag=direct conv=fsync status=none
    else
        warn "pv is not installed; using dd numeric progress."
        dd if="${input}" of="${output}" bs=16M iflag=fullblock \
            oflag=direct conv=fsync status=progress
    fi
}

hash_file_with_bar() {
    local file=$1 bytes
    bytes=$(stat -c %s "${file}")
    if command -v pv >/dev/null 2>&1; then
        pv --progress --timer --eta --rate --bytes --size "${bytes}" "${file}" |
            sha256sum | awk '{print $1}'
    else
        warn "pv is not installed; SHA-256 progress is unavailable."
        sha256sum "${file}" | awk '{print $1}'
    fi
}

make_layout_for_shrunk_image() {
    local source_disk=$1 root_partition=$2 root_sectors=$3 output_layout=$4
    sfdisk --dump "${source_disk}" |
        awk -v root="${root_partition}" -v new_size="${root_sectors}" '
            /^device:/ { next }
            /^[^[:space:]]+[[:space:]]*:[[:space:]]*start=/ {
                node=$1
                line=$0
                sub(/^[^:]*:[[:space:]]*/, "", line)
                if (node == root) {
                    sub(/size=[[:space:]]*[0-9]+/, "size=" new_size, line)
                }
                print line
                next
            }
            { print }
        ' > "${output_layout}"
}

verify_image_filesystems() {
    local image=$1 boot_part root_part
    step "Verifying partition table in ${image}"
    sfdisk --verify "${image}" >/dev/null

    LOOP_DEVICE=$(losetup --find --show --read-only --partscan "${image}")
    udevadm settle 2>/dev/null || true
    boot_part=$(find_single_partition_by_fs "${LOOP_DEVICE}" '^(vfat|fat|fat32)$' 'FAT boot')
    root_part=$(find_single_partition_by_fs "${LOOP_DEVICE}" '^ext[234]$' 'ext root')
    step "Read-only FAT check: ${boot_part}"
    run_fsck_fat_readonly "${boot_part}"
    step "Read-only ext4 check: ${root_part}"
    run_fsck_ext4_readonly "${root_part}"
    losetup -d "${LOOP_DEVICE}"
    LOOP_DEVICE=
    ok "Image partition table, FAT, and ext4 checks passed."
}

prepare_output_image() {
    local output_image=$1
    [[ "${output_image}" != /dev/* ]] || die "Image output must be a regular file, not a device."
    mkdir -p -- "$(dirname -- "${output_image}")"
    if [[ -e "${output_image}" ]]; then
        (( FORCE )) || die "Image already exists: ${output_image}. Use --force to overwrite it."
        warn "Overwriting existing image because --force was supplied: ${output_image}"
    fi
}

compact_source_to_image() {
    local source_disk=$1 source_input=$2 output_image=$3
    local pttype sector_size source_bytes
    local boot_part root_part root_start root_source_bytes boot_start boot_bytes
    local root_offset_bytes source_root_sectors source_root_end target_end
    local root_target_sectors root_target_bytes required_root_sectors
    local fs_block_size target_fs_blocks partition_fs_blocks minimum_blocks reserve_blocks layout_file
    local fs_header minimum_header fs_total_blocks fs_free_blocks fs_used_blocks
    local owner_uid owner_gid sha_file image_hash

    pttype=$(lsblk -dnro PTTYPE "${source_disk}" | tr -d ' ')
    [[ "${pttype}" == dos ]] || die "Only DOS/MBR Raspberry Pi layouts are supported; found '${pttype:-none}'."
    sector_size=$(blockdev --getss "${source_disk}")
    source_bytes=$(blockdev --getsize64 "${source_disk}")
    if (( IMAGE_BYTES_GIVEN )); then
        (( IMAGE_BYTES < source_bytes )) || die "Target image must be smaller than the source card."
        (( IMAGE_BYTES % sector_size == 0 )) || die "Image size must be divisible by sector size ${sector_size}."
    fi

    boot_part=$(find_single_partition_by_fs "${source_disk}" '^(vfat|fat|fat32)$' 'FAT boot')
    root_part=$(find_single_partition_by_fs "${source_disk}" '^ext[234]$' 'ext root')
    read -r _ _ boot_start boot_bytes _ < <(lsblk -bnrpo NAME,TYPE,START,SIZE,FSTYPE "${boot_part}")
    read -r _ _ root_start root_source_bytes _ < <(lsblk -bnrpo NAME,TYPE,START,SIZE,FSTYPE "${root_part}")
    root_offset_bytes=$((root_start * sector_size))
    (( ! IMAGE_BYTES_GIVEN || IMAGE_BYTES > root_offset_bytes )) || die "Target image ends before rootfs begins."

    (( boot_start * sector_size + boot_bytes <= root_offset_bytes )) || die "Boot partition overlaps or follows rootfs."
    while read -r part _ start size _; do
        [[ "${part}" == "${root_part}" ]] && continue
        [[ "${part}" == "${source_disk}" ]] && continue
        (( start * sector_size + size <= root_offset_bytes )) || die "rootfs must be the final partition."
    done < <(partition_info "${source_disk}")

    # The final boundary is calculated after safely minimizing the cloned filesystem.
    fs_header=$(dumpe2fs -h "${root_part}" 2>/dev/null)
    fs_block_size=$(awk -F: '/Block size:/ {gsub(/ /, "", $2); print $2}' <<< "${fs_header}")
    fs_total_blocks=$(awk -F: '/Block count:/ {gsub(/ /, "", $2); print $2}' <<< "${fs_header}")
    fs_free_blocks=$(awk -F: '/Free blocks:/ {gsub(/ /, "", $2); print $2}' <<< "${fs_header}")
    [[ "${fs_block_size}" =~ ^[0-9]+$ && "${fs_total_blocks}" =~ ^[0-9]+$ && "${fs_free_blocks}" =~ ^[0-9]+$ ]] || die "Cannot read ext4 size information."
    fs_used_blocks=$((fs_total_blocks - fs_free_blocks))

    # The caller validates and prepares output_image.
    TEMP_DIR=$(mktemp -d)
    layout_file=${TEMP_DIR}/layout.sfdisk

    info "Source boot: ${boot_part} ($(human_bytes "${boot_bytes}"))"
    info "Source root: ${root_part} ($(human_bytes "${root_source_bytes}"))"
    info "Output:      ${output_image}"
    info "ext4 usage:  $(human_bytes "$((fs_used_blocks * fs_block_size))") allocated"
    if (( IMAGE_BYTES_GIVEN )); then
        info "Requested final size: $(human_bytes "${IMAGE_BYTES}") (${IMAGE_BYTES} bytes)"
    else
        info "Free space retained after compaction: $(human_bytes "${FREE_BYTES}")"
    fi

    step "[1/9] Copying MBR, partition gap, and boot partition"
    copy_with_bar "${source_input}" "${output_image}" "${root_offset_bytes}"

    step "[2/9] Copying only allocated ext4 blocks"
    e2image -rap -O "${root_offset_bytes}" "${root_part}" "${output_image}"

    step "[3/9] Repairing the cloned ext4 filesystem (source stays read-only)"
    LOOP_DEVICE=$(losetup --find --show --offset "${root_offset_bytes}" \
        --sizelimit "${root_source_bytes}" "${output_image}")
    run_fsck_ext4_repair "${LOOP_DEVICE}"
    step "[4/9] Minimizing the cloned ext4 filesystem"
    resize2fs -p -M "${LOOP_DEVICE}"
    run_fsck_ext4_repair "${LOOP_DEVICE}"
    minimum_header=$(dumpe2fs -h "${LOOP_DEVICE}" 2>/dev/null)
    minimum_blocks=$(awk -F: '/Block count:/ {gsub(/ /, "", $2); print $2}' <<< "${minimum_header}")
    [[ "${minimum_blocks}" =~ ^[0-9]+$ ]] || die "Cannot read the minimized ext4 size."
    info "Safe minimum ext4 size after compaction: $(human_bytes "$((minimum_blocks * fs_block_size))")"
    source_root_sectors=$((root_source_bytes / sector_size))
    source_root_end=$((root_start + source_root_sectors))

    if (( IMAGE_BYTES_GIVEN )); then
        target_end=$((IMAGE_BYTES / sector_size / ALIGNMENT_SECTORS * ALIGNMENT_SECTORS))
    else
        reserve_blocks=$(((FREE_BYTES + fs_block_size - 1) / fs_block_size))
        target_fs_blocks=$((minimum_blocks + reserve_blocks))
        (( target_fs_blocks > fs_total_blocks )) && target_fs_blocks=${fs_total_blocks}
        required_root_sectors=$(((target_fs_blocks * fs_block_size + sector_size - 1) / sector_size))
        target_end=$(((root_start + required_root_sectors + ALIGNMENT_SECTORS - 1) / ALIGNMENT_SECTORS * ALIGNMENT_SECTORS))
        (( target_end > source_root_end )) && target_end=${source_root_end}
        IMAGE_BYTES=$((target_end * sector_size))
    fi

    root_target_sectors=$((target_end - root_start))
    (( root_target_sectors > 0 )) || die "Target image ends before the root filesystem begins."
    root_target_bytes=$((root_target_sectors * sector_size))
    partition_fs_blocks=$((root_target_bytes / fs_block_size))
    (( partition_fs_blocks >= minimum_blocks )) || die "Data cannot fit safely: partition=${partition_fs_blocks}, minimum=${minimum_blocks} blocks."
    if (( IMAGE_BYTES_GIVEN )); then
        target_fs_blocks=${partition_fs_blocks}
    else
        (( target_fs_blocks > partition_fs_blocks )) && target_fs_blocks=${partition_fs_blocks}
    fi
    (( target_fs_blocks > fs_total_blocks )) && target_fs_blocks=${fs_total_blocks}
    (( target_fs_blocks >= minimum_blocks )) || die "Calculated ext4 target is smaller than its safe minimum."
    info "Compact image size: $(human_bytes "${IMAGE_BYTES}") (${IMAGE_BYTES} bytes)"
    info "ext4 target: $(human_bytes "$((target_fs_blocks * fs_block_size))"); minimum: $(human_bytes "$((minimum_blocks * fs_block_size))")"

    step "[5/9] Restoring the retained free space in compact ext4"
    if (( target_fs_blocks > minimum_blocks )); then
        resize2fs -p "${LOOP_DEVICE}" "${target_fs_blocks}"
    fi
    run_fsck_ext4_repair "${LOOP_DEVICE}"
    losetup -d "${LOOP_DEVICE}"
    LOOP_DEVICE=

    step "[6/9] Updating the cloned partition table and trimming to ${IMAGE_BYTES} bytes"
    make_layout_for_shrunk_image "${source_disk}" "${root_part}" "${root_target_sectors}" "${layout_file}"
    sfdisk --no-reread --wipe never "${output_image}" < "${layout_file}"
    truncate -s "${IMAGE_BYTES}" "${output_image}"

    step "[7/9] Cleaning and verifying the cloned FAT boot partition"
    LOOP_DEVICE=$(losetup --find --show --offset "$((boot_start * sector_size))" \
        --sizelimit "${boot_bytes}" "${output_image}")
    run_fsck_fat_repair "${LOOP_DEVICE}"
    run_fsck_fat_readonly "${LOOP_DEVICE}" 0
    losetup -d "${LOOP_DEVICE}"
    LOOP_DEVICE=

    step "[8/9] Final read-only verification of the complete image"
    verify_image_filesystems "${output_image}"

    step "[9/9] Calculating SHA-256"
    sha_file=${output_image}.sha256
    image_hash=$(hash_file_with_bar "${output_image}")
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
        IMAGE="$(pwd)/raspberry-pi-compact-$(date +%F).img"
    else
        IMAGE=$(readlink -m -- "${IMAGE}")
    fi
    prepare_output_image "${IMAGE}"
    compact_source_to_image "${DEVICE}" "${DEVICE}" "${IMAGE}"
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

    step "Verifying the source image before compaction"
    verify_image_filesystems "${IMAGE}"
    SOURCE_LOOP_DEVICE=$(losetup --find --show --read-only --partscan "${IMAGE}")
    udevadm settle 2>/dev/null || true
    info "Source image: ${IMAGE} ($(human_bytes "${input_bytes}"))"
    compact_source_to_image "${SOURCE_LOOP_DEVICE}" "${IMAGE}" "${OUTPUT}"
    losetup -d "${SOURCE_LOOP_DEVICE}"
    SOURCE_LOOP_DEVICE=

    output_bytes=$(stat -c %s "${OUTPUT}")
    if (( output_bytes >= input_bytes )); then
        warn "The filesystem was already compact; output is not smaller than the source."
    else
        info "Removed $(human_bytes "$((input_bytes - output_bytes))") of unused image tail."
    fi
    ok "Original image was not modified: ${IMAGE}"
}

verify_target_filesystems() {
    local target=$1 boot_part root_part
    blockdev --rereadpt "${target}" 2>/dev/null || true
    command -v partprobe >/dev/null 2>&1 && partprobe "${target}" 2>/dev/null || true
    udevadm settle 2>/dev/null || true
    sleep 1
    boot_part=$(find_single_partition_by_fs "${target}" '^(vfat|fat|fat32)$' 'FAT boot')
    root_part=$(find_single_partition_by_fs "${target}" '^ext[234]$' 'ext root')
    step "Checking flashed FAT partition: ${boot_part}"
    run_fsck_fat_readonly "${boot_part}"
    step "Checking flashed ext4 partition: ${root_part}"
    run_fsck_ext4_readonly "${root_part}"
    ok "Flashed FAT and ext4 filesystems passed read-only checks."
}

expand_target_rootfs() {
    local target=$1 sector_size target_bytes root_part root_start root_size new_root_size root_end free_tail
    local part type start size fstype part_number

    sector_size=$(blockdev --getss "${target}")
    target_bytes=$(blockdev --getsize64 "${target}")
    root_part=$(find_single_partition_by_fs "${target}" '^ext[234]$' 'ext root')
    read -r _ _ root_start root_size _ < <(lsblk -bnrpo NAME,TYPE,START,SIZE,FSTYPE "${root_part}")
    root_end=$((root_start * sector_size + root_size))

    while read -r part type start size fstype; do
        [[ "${type}" == part && "${part}" != "${root_part}" ]] || continue
        if (( start * sector_size + size > root_end )); then
            warn "Rootfs is not the final partition; leaving the remaining card space unchanged."
            return 0
        fi
    done < <(partition_info "${target}")

    free_tail=$((target_bytes - root_end))
    if (( free_tail < ALIGNMENT_SECTORS * sector_size )); then
        info "Rootfs already occupies the available card space."
        return 0
    fi

    part_number=$(lsblk -dnro PARTN "${root_part}" | tr -d ' ')
    [[ "${part_number}" =~ ^[0-9]+$ ]] || die "Cannot determine the root partition number for ${root_part}."
    step "[7/7] Expanding rootfs to use the remaining $(human_bytes "${free_tail}") on ${target}"
    printf ',+\n' |
        sfdisk --no-reread -N "${part_number}" "${target}" >/dev/null
    sfdisk --verify "${target}" >/dev/null
    if ! blockdev --rereadpt "${target}" 2>/dev/null; then
        command -v partprobe >/dev/null 2>&1 || die "Cannot re-read the expanded partition table."
        partprobe "${target}" || die "Cannot re-read the expanded partition table."
    fi
    udevadm settle 2>/dev/null || true
    sleep 1

    root_part=$(find_single_partition_by_fs "${target}" '^ext[234]$' 'ext root')
    new_root_size=$(lsblk -bnro SIZE "${root_part}" | tr -d ' ')
    (( new_root_size > root_size )) || die "Kernel did not expose the expanded size of ${root_part}."
    step "Checking and growing ext4 on ${root_part}"
    run_fsck_ext4_repair "${root_part}"
    resize2fs -p "${root_part}"
    run_fsck_ext4_readonly "${root_part}"
    ok "Rootfs now uses the available capacity of ${target}."
}

full_verify_target() {
    local image=$1 target=$2 bytes=$3 expected actual
    step "Full verification: hashing ${bytes} bytes from the image"
    expected=$(hash_file_with_bar "${image}")
    step "Full verification: reading and hashing ${bytes} bytes from ${target}"
    if command -v pv >/dev/null 2>&1; then
        actual=$(dd if="${target}" bs=16M count="${bytes}" iflag=count_bytes,fullblock status=none |
            pv --progress --timer --eta --rate --bytes --size "${bytes}" |
            sha256sum | awk '{print $1}')
    else
        actual=$(dd if="${target}" bs=16M count="${bytes}" iflag=count_bytes,fullblock status=progress |
            sha256sum | awk '{print $1}')
    fi
    [[ "${actual}" == "${expected}" ]] || die "Full verification failed: image=${expected}, card=${actual}."
    ok "Full SHA-256 verification passed: ${actual}"
}

flash_image() {
    local image_bytes target_bytes expected_hash actual_hash

    [[ -n "${IMAGE}" ]] || die "--flash requires --image FILE."
    IMAGE=$(readlink -f -- "${IMAGE}") || die "Image does not exist: ${IMAGE}"
    [[ -f "${IMAGE}" ]] || die "Not a regular image file: ${IMAGE}"
    image_bytes=$(stat -c %s "${IMAGE}")
    (( image_bytes > 0 )) || die "Image is empty."

    select_device
    describe_device
    target_bytes=$(blockdev --getsize64 "${DEVICE}")
    (( target_bytes >= image_bytes )) || die "Card is too small: card=${target_bytes}, image=${image_bytes} bytes."
    [[ "${IMAGE}" != "${DEVICE}" ]] || die "Image and destination cannot be the same."

    step "[1/7] Verifying image before destructive write"
    verify_image_filesystems "${IMAGE}"
    if [[ -f "${IMAGE}.sha256" ]]; then
        step "Checking saved SHA-256 file"
        expected_hash=$(awk 'NR == 1 {print $1}' "${IMAGE}.sha256")
        [[ "${expected_hash}" =~ ^[[:xdigit:]]{64}$ ]] || die "Invalid checksum file: ${IMAGE}.sha256"
        actual_hash=$(hash_file_with_bar "${IMAGE}")
        [[ "${actual_hash}" == "${expected_hash}" ]] || die "Image checksum mismatch: expected=${expected_hash}, actual=${actual_hash}."
        ok "Saved image checksum is valid: ${actual_hash}"
    else
        warn "No ${IMAGE}.sha256 file found; filesystem checks passed, continuing."
    fi

    step "[2/7] Preparing destination card"
    unmount_device
    confirm_destructive_flash
    if (( CHECK_MEMORY )); then
        run_memory_check 1
    fi

    step "[3/7] Writing $(human_bytes "${image_bytes}") to ${DEVICE}"
    write_with_bar "${IMAGE}" "${DEVICE}" "${image_bytes}"
    blockdev --flushbufs "${DEVICE}"
    sync

    step "[4/7] Re-reading the destination partition table"
    blockdev --rereadpt "${DEVICE}" 2>/dev/null || true
    command -v partprobe >/dev/null 2>&1 && partprobe "${DEVICE}" 2>/dev/null || true
    udevadm settle 2>/dev/null || true

    step "[5/7] Verifying flashed filesystems"
    verify_target_filesystems "${DEVICE}"

    step "[6/7] Final byte verification"
    if (( FULL_VERIFY )); then
        full_verify_target "${IMAGE}" "${DEVICE}" "${image_bytes}"
    else
        info "Fast structural verification completed. Use --full-verify for a complete byte comparison."
    fi
    if (( FAT_DIRTY_ACCEPTED )); then
        clear_target_fat_dirty_bit "${DEVICE}"
    fi
    expand_target_rootfs "${DEVICE}"
    blockdev --flushbufs "${DEVICE}"
    sync
    ok "Flash completed successfully. It is safe to remove ${DEVICE}."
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
    parse_args "$@"
    require_commands lsblk findmnt blockdev readlink numfmt awk sed sort stat du sha256sum

    if [[ "${MODE}" == list ]]; then
        list_disks
        exit 0
    fi

    become_root
    require_commands dd sfdisk losetup udevadm e2fsck resize2fs dumpe2fs e2image fsck.fat truncate getent cut tee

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
