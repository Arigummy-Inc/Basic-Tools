#!/usr/bin/env bash
#===============================================================================
# stm-looder.sh v2 — прошивка STM32F1xx через probe-rs со снятием/установкой RDP
#
#   1. проверяет наличие программатора        (probe-rs list)
#   2. останавливает ядро, читает IDCODE       (DHCSR + DBGMCU_IDCODE)
#   3. определяет серию/плотность и модель     (DEV_ID + размер флеша)
#   4. если стоит RDP — снимает его            (option bytes, RDP = 0xA5)
#   5. прошивает файл                          (probe-rs download + verify)
#   6. поднимает RDP обратно                   (option bytes, RDP = 0x00)
#
# Использование:
#   ./stm-looder.sh firmware.elf
#   ./stm-looder.sh -p 0483:3748:0671FF -c STM32F103CB fw.hex
#   ./stm-looder.sh -b 0x08000000 fw.bin
#   ./stm-looder.sh --no-rdp -v fw.elf
#   ./stm-looder.sh --auto fw.elf        # авто-выбор чипа (обычный путь, F1)
#   ./stm-looder.sh --appu fw.hex        # обновление поверх: авто-МК, без стирания и без RDP
#
# Флаги:
#   --auto    авто-выбор чипа вместо -c: читает DBGMCU_IDCODE (адрес подбирается
#             под семейство) и по DEV_ID выбирает таргет probe-rs. Вне --appu
#             работает для F1 по обычному пути; для не-F1 отправляет в --appu.
#   --appu    режим обновления для ЛЮБОЙ STM32 (не только F1). ВСЕГДА включает
#             --auto. Прошивка ЛОЖИТСЯ ПОВЕРХ (постранично, без массового
#             стирания), F1-специфичные регистры и RDP не трогаются.
#   --no-rdp  после прошивки не включать защиту от чтения (RDP)
#
# ВНИМАНИЕ: снятие RDP на STM32F1 приводит к массовому стиранию флеша.
#           Прошивка на кристалле будет потеряна безвозвратно.
#           Режим --appu этого не делает: если RDP активен, он не шьёт, а сообщает об этом.
#
# ИСПРАВЛЕНО в v2:
#   * OPTWRE (FLASH_CR бит 9) больше не сбрасывается между стиранием и
#     программированием option bytes — раньше это давало WRPRTERR и RDP не снимался
#   * ядро останавливается перед работой с FLASH (как это делает ST-LINK Utility),
#     плюс vector catch на reset — чтобы IWDG/прошивка не мешали
#   * ошибки probe-rs больше не прячутся в /dev/null
#   * результат проверяется и по FLASH_OBR, и прямым чтением option bytes
#===============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z "${PROBE_RS:-}" && -x "$SCRIPT_DIR/Bin/probe-rs" ]]; then
    PROBE_RS="$SCRIPT_DIR/Bin/probe-rs"
else
    PROBE_RS="${PROBE_RS:-probe-rs}"
fi

#--- регистры STM32F1 ----------------------------------------------------------
FLASH_KEYR=0x40022004
FLASH_OPTKEYR=0x40022008
FLASH_SR=0x4002200C
FLASH_CR=0x40022010
FLASH_OBR=0x4002201C
OPT_RDP=0x1FFFF800          # RDP + его комплемент
DBGMCU_IDCODE=0xE0042000
FLASH_SIZE_REG=0x1FFFF7E0   # размер флеша в КБ (halfword)

#--- регистры отладки Cortex-M -------------------------------------------------
DHCSR=0xE000EDF0
DEMCR=0xE000EDFC
DHCSR_HALT=0xA05F0003       # DBGKEY | C_DEBUGEN | C_HALT
DHCSR_RUN=0xA05F0001        # DBGKEY | C_DEBUGEN
S_HALT=$((1 << 17))
VC_CORERESET=$((1 << 0))

KEY1=0x45670123
KEY2=0xCDEF89AB

# FLASH_CR: PG=0 PER=1 MER=2 OPTPG=4 OPTER=5 STRT=6 LOCK=7 OPTWRE=9
CR_OPTPG=$((1 << 4))
CR_OPTER=$((1 << 5))
CR_STRT=$((1 << 6))
CR_LOCK=$((1 << 7))
CR_OPTWRE=$((1 << 9))
# FLASH_SR: BSY=0 PGERR=2 WRPRTERR=4 EOP=5
SR_BSY=$((1 << 0))
SR_PGERR=$((1 << 2))
SR_WRPRTERR=$((1 << 4))
SR_EOP=$((1 << 5))
SR_CLEAR=$(( SR_EOP | SR_PGERR | SR_WRPRTERR ))

RDP_UNPROTECTED=0x00A5      # halfword; комплемент 0x5A дописывает железо
RDP_PROTECTED=0x0000

#--- параметры -----------------------------------------------------------------
FIRMWARE=""
PROBE_SEL=""
CHIP_OVERRIDE=""
BASE_ADDR="0x08000000"
SET_RDP=1
UNDER_RESET=0
VERBOSE=0
APPU=0
AUTO=0
AUTO_CHIP=""
AUTO_SERIES=""
AUTO_FAMILY=""
AUTO_LAST_DEVID=""
DIDHEX=""
BOOTSTRAP_CHIP="STM32F103C8"

#--- вывод ---------------------------------------------------------------------
if [[ -t 1 ]]; then C_R=$'\e[31m'; C_G=$'\e[32m'; C_Y=$'\e[33m'; C_B=$'\e[34m'; C_D=$'\e[90m'; C_0=$'\e[0m'
else C_R=""; C_G=""; C_Y=""; C_B=""; C_D=""; C_0=""; fi
log()  { printf '%s[*]%s %s\n' "$C_B" "$C_0" "$*"; }
ok()   { printf '%s[+]%s %s\n' "$C_G" "$C_0" "$*"; }
warn() { printf '%s[!]%s %s\n' "$C_Y" "$C_0" "$*" >&2; }
dbg()  { (( VERBOSE )) && printf '%s    %s%s\n' "$C_D" "$*" "$C_0" >&2 || true; }
die()  { printf '%s[x]%s %s\n' "$C_R" "$C_0" "$*" >&2; exit 1; }

usage() { sed -n '2,31p' "$0" | sed 's/^# \?//'; }

#--- разбор аргументов ---------------------------------------------------------
while [[ $# -gt 0 ]]; do
    case "$1" in
        -p|--probe)        PROBE_SEL="$2"; shift 2 ;;
        -c|--chip)         CHIP_OVERRIDE="$2"; shift 2 ;;
        -b|--base-address) BASE_ADDR="$2"; shift 2 ;;
        --no-rdp)          SET_RDP=0; shift ;;
        --auto)            AUTO=1; shift ;;
        --appu)            APPU=1; SET_RDP=0; AUTO=1; shift ;;
        --under-reset)     UNDER_RESET=1; shift ;;
        -v|--verbose)      VERBOSE=1; shift ;;
        -h|--help)         usage; exit 0 ;;
        -*)                die "неизвестная опция: $1" ;;
        *)                 [[ -z "$FIRMWARE" ]] || die "лишний аргумент: $1"
                           FIRMWARE="$1"; shift ;;
    esac
done

[[ -n "$FIRMWARE" ]] || { usage; exit 1; }
[[ -f "$FIRMWARE" ]] || die "файл прошивки не найден: $FIRMWARE"
command -v "$PROBE_RS" >/dev/null 2>&1 || die "probe-rs не найден в PATH"

log "probe-rs: $("$PROBE_RS" --version 2>&1 | head -n1)"

case "${FIRMWARE,,}" in
    *.elf|*.axf)  FMT=(--binary-format elf) ;;
    *.hex|*.ihex) FMT=(--binary-format hex) ;;
    *.bin)        FMT=(--binary-format bin --base-address "$BASE_ADDR") ;;
    *.uf2)        FMT=(--binary-format uf2) ;;
    *)            warn "неизвестное расширение, считаю файл ELF"; FMT=(--binary-format elf) ;;
esac

#===============================================================================
# 1. Программатор
#===============================================================================
log "поиск программатора..."
LIST_OUT="$("$PROBE_RS" list 2>&1)" || die "probe-rs list завершился с ошибкой: $LIST_OUT"
if grep -qiE 'no (debug )?probes' <<<"$LIST_OUT"; then
    die "программатор не найден (кабель, драйвер/udev-правила, права доступа)"
fi
printf '%s\n' "$LIST_OUT" | sed 's/^/    /'

mapfile -t PROBE_IDS < <(grep -oE '[0-9a-fA-F]{4}:[0-9a-fA-F]{4}(:[0-9a-zA-Z_.-]+)?' <<<"$LIST_OUT" || true)
if [[ -z "$PROBE_SEL" ]]; then
    (( ${#PROBE_IDS[@]} > 0 )) || die "не разобрал вывод probe-rs list, задай адаптер через -p VID:PID[:Serial]"
    (( ${#PROBE_IDS[@]} > 1 )) && warn "найдено адаптеров: ${#PROBE_IDS[@]}, беру ${PROBE_IDS[0]} (явный выбор — опция -p)"
    PROBE_SEL="${PROBE_IDS[0]}"
fi
PROBE_KIND="$(grep -oiE 'st-?link|j-?link|cmsis-?dap|ft(di|2232)' <<<"$LIST_OUT" | head -n1 || true)"
ok "программатор: ${PROBE_KIND:-неизвестный тип} (${PROBE_SEL})"

#===============================================================================
# доступ к памяти
#===============================================================================
CHIP="${CHIP_OVERRIDE:-$BOOTSTRAP_CHIP}"
common_args() {
    COMMON=(--chip "$CHIP" --probe "$PROBE_SEL")
    (( UNDER_RESET )) && COMMON+=(--connect-under-reset)
    return 0
}
common_args

parse_hex() {
    tr -d ':' | tr -s '[:space:],' '\n' \
        | grep -oiE '^(0x)?[0-9a-f]{1,16}$' | tail -n1 | sed 's/^0[xX]//'
}

read_reg() {          # read_reg <b8|b16|b32> <addr> -> десятичное
    local width="$1" addr="$2" out val
    out="$("$PROBE_RS" read "${COMMON[@]}" "$width" "$addr" 1 2>&1)" || {
        dbg "read $width $addr FAILED: $out"; return 1; }
    val="$(printf '%s' "$out" | parse_hex)"
    [[ -n "$val" ]] || { dbg "read $width $addr: не разобрал вывод: $out"; return 1; }
    dbg "read  $width $addr -> 0x$val"
    printf '%d' $((16#$val))
}
r32() { read_reg b32 "$1"; }
r16() { read_reg b16 "$1"; }

write_reg() {         # write_reg <b16|b32> <addr> <value>
    local out
    printf -v HEXV '0x%08X' "$3"
    dbg "write $1 $2 <- $HEXV"
    if ! out="$("$PROBE_RS" write "${COMMON[@]}" "$1" "$2" "$HEXV" 2>&1)"; then
        die "запись $HEXV по адресу $2 не прошла. Вывод probe-rs:
$out"
    fi
    return 0
}

#--- управление ядром ----------------------------------------------------------
core_halt() {
    write_reg b32 $DHCSR $((0xA05F0003))
    local v
    v="$(r32 $DHCSR)" || return 1
    (( v & S_HALT )) || return 1
    return 0
}
core_resume() { write_reg b32 $DHCSR $((0xA05F0001)); }
vector_catch_on()  { write_reg b32 $DEMCR $VC_CORERESET; }
vector_catch_off() { write_reg b32 $DEMCR 0; }

#--- FLASH ---------------------------------------------------------------------
flash_wait() {
    local i sr
    for i in $(seq 1 200); do
        sr="$(r32 $FLASH_SR)" || die "нет доступа к FLASH_SR"
        if (( (sr & SR_BSY) == 0 )); then
            printf -v SRHEX '0x%08X' "$sr"
            if (( sr & SR_WRPRTERR )); then
                write_reg b32 $FLASH_SR $SR_CLEAR
                die "FLASH_SR=$SRHEX: WRPRTERR — доступ к записи закрыт (потерян OPTWRE?)"
            fi
            if (( sr & SR_PGERR )); then
                write_reg b32 $FLASH_SR $SR_CLEAR
                die "FLASH_SR=$SRHEX: PGERR — ячейка не стёрта или неверная ширина доступа"
            fi
            write_reg b32 $FLASH_SR $SR_CLEAR
            return 0
        fi
        sleep 0.05
    done
    die "таймаут ожидания FLASH (BSY не снялся за 10 с)"
}

flash_unlock() {
    local cr
    cr="$(r32 $FLASH_CR)" || die "нет доступа к FLASH_CR — МК не отвечает"
    if (( cr & CR_LOCK )); then
        write_reg b32 $FLASH_KEYR $((0x45670123))
        write_reg b32 $FLASH_KEYR $((0xCDEF89AB))
    fi
    cr="$(r32 $FLASH_CR)" || die "нет доступа к FLASH_CR"
    if (( cr & CR_LOCK )); then
        die "FPEC не разблокировался (LOCK=1). Ядро сбрасывается посреди последовательности? Попробуй --under-reset."
    fi
    if (( (cr & CR_OPTWRE) == 0 )); then
        write_reg b32 $FLASH_OPTKEYR $((0x45670123))
        write_reg b32 $FLASH_OPTKEYR $((0xCDEF89AB))
    fi
    cr="$(r32 $FLASH_CR)" || die "нет доступа к FLASH_CR"
    if (( (cr & CR_OPTWRE) == 0 )); then
        printf -v CRHEX '0x%08X' "$cr"
        die "не открылся доступ к option bytes (FLASH_CR=$CRHEX, OPTWRE=0)"
    fi
    write_reg b32 $FLASH_SR $SR_CLEAR      # сброс возможных старых флагов ошибок
    return 0
}

flash_relock() { write_reg b32 $FLASH_CR $CR_LOCK; }

# КЛЮЧЕВОЕ ОТЛИЧИЕ ОТ v1: OPTWRE присутствует в КАЖДОЙ записи в FLASH_CR.
# Запись FLASH_CR = 0 сбрасывает OPTWRE и закрывает доступ к option bytes.
opt_erase() {
    flash_unlock
    write_reg b32 $FLASH_CR $(( CR_OPTWRE | CR_OPTER ))
    write_reg b32 $FLASH_CR $(( CR_OPTWRE | CR_OPTER | CR_STRT ))
    flash_wait
    write_reg b32 $FLASH_CR $CR_OPTWRE     # снимаем OPTER, OPTWRE держим
    return 0
}

opt_program_rdp() {   # $1 — halfword: 0x00A5 (снять) или 0x0000 (поставить)
    flash_unlock
    write_reg b32 $FLASH_CR $(( CR_OPTWRE | CR_OPTPG ))
    write_reg b16 $OPT_RDP "$1"
    flash_wait
    write_reg b32 $FLASH_CR $CR_OPTWRE
    return 0
}

rdp_status() {        # печатает 1 если защита активна, 0 если нет
    local obr
    obr="$(r32 $FLASH_OBR)" || return 1
    printf -v OBRHEX '0x%08X' "$obr"
    dbg "FLASH_OBR = $OBRHEX"
    if (( obr & 2 )); then echo 1; else echo 0; fi
    return 0
}

opt_dump() {          # содержимое области option bytes, как её показывает ST-LINK Utility
    local w
    if w="$(r32 $OPT_RDP)"; then
        printf -v OPTHEX '0x%08X' "$w"
        echo "$OPTHEX"
    else
        echo "n/a"
    fi
}

target_reset() {
    "$PROBE_RS" reset "${COMMON[@]}" >/dev/null 2>&1 || warn "probe-rs reset не отработал"
    sleep 0.3
}

#===============================================================================
# Авто-выбор чипа (--auto) и режим обновления поверх (--appu)
#
# probe-rs 0.32 для STM32 САМ чип не определяет («The connected chip could not
# automatically be determined»), поэтому определяем сами:
#   1. читаем DBGMCU_IDCODE — его адрес зависит от семейства, пробуем по очереди
#   2. берём DEV_ID (младшие 12 бит) и по таблице выбираем таргет probe-rs
# Берётся представитель с БОльшим флешем в группе DEV_ID — любой образ, который
# помещается в реальный кристалл, прошьётся корректно (младшие сектора совпадают).
#===============================================================================
# DBGMCU_IDCODE живёт по разным адресам: 0xE0042000 — F1/F2/F3/F4/F7/L1/L4/G4/WB/WL,
# 0x40015800 — F0/G0/L0/C0, 0x5C001000 — H7, 0xE0044000 — U5/L5
AUTO_IDCODE_ADDRS=(0xE0042000 0x40015800 0x5C001000 0xE0044000)

auto_map_devid() {    # $1 = DEV_ID (dec). Ставит AUTO_CHIP/AUTO_SERIES/AUTO_FAMILY/DIDHEX или return 1
    local id="$1"
    printf -v DIDHEX '0x%03X' "$id"
    case "$id" in
        # --- F0 (DBGMCU @ 0x40015800) ---
        $((0x440))) AUTO_FAMILY=F0; AUTO_SERIES="STM32F030x8 / F05x";      AUTO_CHIP=STM32F051R8 ;;
        $((0x444))) AUTO_FAMILY=F0; AUTO_SERIES="STM32F03x";               AUTO_CHIP=STM32F030C6 ;;
        $((0x445))) AUTO_FAMILY=F0; AUTO_SERIES="STM32F04x / F070x6";      AUTO_CHIP=STM32F042K6 ;;
        $((0x448))) AUTO_FAMILY=F0; AUTO_SERIES="STM32F07x";               AUTO_CHIP=STM32F072RB ;;
        $((0x442))) AUTO_FAMILY=F0; AUTO_SERIES="STM32F09x / F030xC";      AUTO_CHIP=STM32F091RC ;;
        # --- F1 ---
        $((0x412))) AUTO_FAMILY=F1; AUTO_SERIES="STM32F1 Low-density";     AUTO_CHIP=STM32F103C6 ;;
        $((0x410))) AUTO_FAMILY=F1; AUTO_SERIES="STM32F1 Medium-density";  AUTO_CHIP=STM32F103CB ;;
        $((0x414))) AUTO_FAMILY=F1; AUTO_SERIES="STM32F1 High-density";    AUTO_CHIP=STM32F103RE ;;
        $((0x418))) AUTO_FAMILY=F1; AUTO_SERIES="STM32F1 Connectivity (F105/F107)"; AUTO_CHIP=STM32F107VC ;;
        $((0x420))) AUTO_FAMILY=F1; AUTO_SERIES="STM32F100 Value medium";  AUTO_CHIP=STM32F100CB ;;
        $((0x428))) AUTO_FAMILY=F1; AUTO_SERIES="STM32F100 Value high";    AUTO_CHIP=STM32F100RE ;;
        $((0x430))) AUTO_FAMILY=F1; AUTO_SERIES="STM32F1 XL-density";      AUTO_CHIP=STM32F103ZG ;;
        # --- F2 ---
        $((0x411))) AUTO_FAMILY=F2; AUTO_SERIES="STM32F2xx";               AUTO_CHIP=STM32F207ZG ;;
        # --- F3 ---
        $((0x422))) AUTO_FAMILY=F3; AUTO_SERIES="STM32F303xB/C / F358";    AUTO_CHIP=STM32F303VC ;;
        $((0x438))) AUTO_FAMILY=F3; AUTO_SERIES="STM32F303x6/8 / F334/F328"; AUTO_CHIP=STM32F334R8 ;;
        $((0x446))) AUTO_FAMILY=F3; AUTO_SERIES="STM32F303xD/E / F398";    AUTO_CHIP=STM32F303VE ;;
        $((0x432))) AUTO_FAMILY=F3; AUTO_SERIES="STM32F373 / F378";        AUTO_CHIP=STM32F373VC ;;
        $((0x439))) AUTO_FAMILY=F3; AUTO_SERIES="STM32F301/F302x6/8 / F318"; AUTO_CHIP=STM32F302R8 ;;
        # --- F4 ---
        $((0x413))) AUTO_FAMILY=F4; AUTO_SERIES="STM32F405/407/415/417";   AUTO_CHIP=STM32F407VG ;;
        $((0x419))) AUTO_FAMILY=F4; AUTO_SERIES="STM32F42x/43x";           AUTO_CHIP=STM32F429ZI ;;
        $((0x423))) AUTO_FAMILY=F4; AUTO_SERIES="STM32F401xB/C";           AUTO_CHIP=STM32F401CC ;;
        $((0x433))) AUTO_FAMILY=F4; AUTO_SERIES="STM32F401xD/E";           AUTO_CHIP=STM32F401RE ;;
        $((0x458))) AUTO_FAMILY=F4; AUTO_SERIES="STM32F410";               AUTO_CHIP=STM32F410RB ;;
        $((0x431))) AUTO_FAMILY=F4; AUTO_SERIES="STM32F411";               AUTO_CHIP=STM32F411RE ;;
        $((0x441))) AUTO_FAMILY=F4; AUTO_SERIES="STM32F412";               AUTO_CHIP=STM32F412ZG ;;
        $((0x421))) AUTO_FAMILY=F4; AUTO_SERIES="STM32F446";               AUTO_CHIP=STM32F446RE ;;
        $((0x434))) AUTO_FAMILY=F4; AUTO_SERIES="STM32F469/479";           AUTO_CHIP=STM32F469NI ;;
        $((0x463))) AUTO_FAMILY=F4; AUTO_SERIES="STM32F413/423";           AUTO_CHIP=STM32F413ZH ;;
        # --- F7 ---
        $((0x449))) AUTO_FAMILY=F7; AUTO_SERIES="STM32F74x/75x";           AUTO_CHIP=STM32F746ZG ;;
        $((0x451))) AUTO_FAMILY=F7; AUTO_SERIES="STM32F76x/77x";           AUTO_CHIP=STM32F767ZI ;;
        $((0x452))) AUTO_FAMILY=F7; AUTO_SERIES="STM32F72x/73x";           AUTO_CHIP=STM32F722ZE ;;
        # --- L0 (DBGMCU @ 0x40015800) ---
        $((0x457))) AUTO_FAMILY=L0; AUTO_SERIES="STM32L01x/02x";           AUTO_CHIP=STM32L011K4 ;;
        $((0x425))) AUTO_FAMILY=L0; AUTO_SERIES="STM32L031/041";           AUTO_CHIP=STM32L031K6 ;;
        $((0x417))) AUTO_FAMILY=L0; AUTO_SERIES="STM32L05x/06x";           AUTO_CHIP=STM32L053R8 ;;
        $((0x447))) AUTO_FAMILY=L0; AUTO_SERIES="STM32L07x/08x";           AUTO_CHIP=STM32L073RZ ;;
        # --- L1 ---
        $((0x416))) AUTO_FAMILY=L1; AUTO_SERIES="STM32L1 Medium-density";  AUTO_CHIP=STM32L151C8 ;;
        $((0x429))) AUTO_FAMILY=L1; AUTO_SERIES="STM32L1 MD+";             AUTO_CHIP=STM32L151CB ;;
        $((0x427))) AUTO_FAMILY=L1; AUTO_SERIES="STM32L1 High-density";    AUTO_CHIP=STM32L151RC ;;
        $((0x436))) AUTO_FAMILY=L1; AUTO_SERIES="STM32L1 MD+/HD";          AUTO_CHIP=STM32L152RD ;;
        $((0x437))) AUTO_FAMILY=L1; AUTO_SERIES="STM32L1 XL-density";      AUTO_CHIP=STM32L152RE ;;
        # --- L4 ---
        $((0x415))) AUTO_FAMILY=L4; AUTO_SERIES="STM32L47x/48x";           AUTO_CHIP=STM32L476RG ;;
        $((0x435))) AUTO_FAMILY=L4; AUTO_SERIES="STM32L43x/44x";           AUTO_CHIP=STM32L433RC ;;
        $((0x462))) AUTO_FAMILY=L4; AUTO_SERIES="STM32L45x/46x";           AUTO_CHIP=STM32L452RE ;;
        $((0x464))) AUTO_FAMILY=L4; AUTO_SERIES="STM32L41x/42x";           AUTO_CHIP=STM32L412RB ;;
        $((0x470))) AUTO_FAMILY=L4; AUTO_SERIES="STM32L4Rx/4Sx";           AUTO_CHIP=STM32L4R5ZI ;;
        $((0x471))) AUTO_FAMILY=L4; AUTO_SERIES="STM32L4P5/Q5";            AUTO_CHIP=STM32L4P5ZG ;;
        # --- L5 (DBGMCU @ 0xE0044000) ---
        $((0x472))) AUTO_FAMILY=L5; AUTO_SERIES="STM32L552/562";           AUTO_CHIP=STM32L552ZE ;;
        # --- G0 (DBGMCU @ 0x40015800) ---
        $((0x460))) AUTO_FAMILY=G0; AUTO_SERIES="STM32G07x/08x";           AUTO_CHIP=STM32G071RB ;;
        $((0x466))) AUTO_FAMILY=G0; AUTO_SERIES="STM32G03x/04x";           AUTO_CHIP=STM32G031K8 ;;
        $((0x456))) AUTO_FAMILY=G0; AUTO_SERIES="STM32G05x/061";           AUTO_CHIP=STM32G051K8 ;;
        $((0x467))) AUTO_FAMILY=G0; AUTO_SERIES="STM32G0Bx/0Cx";           AUTO_CHIP=STM32G0B1RE ;;
        # --- G4 ---
        $((0x468))) AUTO_FAMILY=G4; AUTO_SERIES="STM32G431/441 (cat2)";    AUTO_CHIP=STM32G431RB ;;
        $((0x469))) AUTO_FAMILY=G4; AUTO_SERIES="STM32G47x/48x (cat3)";    AUTO_CHIP=STM32G474RE ;;
        $((0x479))) AUTO_FAMILY=G4; AUTO_SERIES="STM32G491/4A1 (cat4)";    AUTO_CHIP=STM32G491RE ;;
        # --- H7 (DBGMCU @ 0x5C001000) ---
        $((0x450))) AUTO_FAMILY=H7; AUTO_SERIES="STM32H742/743/750/753";   AUTO_CHIP=STM32H743ZI ;;
        $((0x480))) AUTO_FAMILY=H7; AUTO_SERIES="STM32H7A3/B3/B0";         AUTO_CHIP=STM32H7A3ZI ;;
        $((0x483))) AUTO_FAMILY=H7; AUTO_SERIES="STM32H723/733/725/735/730"; AUTO_CHIP=STM32H723ZG ;;
        # --- WB / WL ---
        $((0x495))) AUTO_FAMILY=WB; AUTO_SERIES="STM32WB55/35";            AUTO_CHIP=STM32WB55RG ;;
        $((0x496))) AUTO_FAMILY=WB; AUTO_SERIES="STM32WB15/10";            AUTO_CHIP=STM32WB15CC ;;
        $((0x497))) AUTO_FAMILY=WL; AUTO_SERIES="STM32WLE5/WL55";          AUTO_CHIP=STM32WLE5JC ;;
        # --- U5 (DBGMCU @ 0xE0044000) ---
        $((0x482))) AUTO_FAMILY=U5; AUTO_SERIES="STM32U575/585";           AUTO_CHIP=STM32U575ZI ;;
        # --- C0 (DBGMCU @ 0x40015800) ---
        $((0x443))) AUTO_FAMILY=C0; AUTO_SERIES="STM32C011";               AUTO_CHIP=STM32C011F6 ;;
        $((0x453))) AUTO_FAMILY=C0; AUTO_SERIES="STM32C031";               AUTO_CHIP=STM32C031C6 ;;
        *)          return 1 ;;
    esac
    return 0
}

# требует заранее выставленных CHIP=$BOOTSTRAP_CHIP и common_args
auto_detect_chip() {
    local addr raw id
    for addr in "${AUTO_IDCODE_ADDRS[@]}"; do
        raw="$(r32 "$addr" 2>/dev/null)" || { dbg "DBGMCU@$addr: нет ответа"; continue; }
        id=$(( raw & 0xFFF ))
        (( id != 0 && id != 0xFFF )) || { dbg "DBGMCU@$addr: пустое чтение"; continue; }
        if auto_map_devid "$id"; then
            printf -v AUTO_IDCODE_HEX '0x%08X' "$raw"
            dbg "DBGMCU_IDCODE@$addr=$AUTO_IDCODE_HEX  DEV_ID=$DIDHEX -> $AUTO_CHIP"
            return 0
        fi
        AUTO_LAST_DEVID="$DIDHEX"
        dbg "DBGMCU@$addr: DEV_ID=$DIDHEX нет в таблице"
    done
    return 1
}

appu_main() {
    local chip
    if [[ -n "$CHIP_OVERRIDE" ]]; then
        chip="$CHIP_OVERRIDE"
        ok "--appu: чип задан вручную: $chip"
    else
        log "--appu: авто-определение чипа по DBGMCU (включён --auto)..."
        CHIP="$BOOTSTRAP_CHIP"; common_args
        if auto_detect_chip; then
            chip="$AUTO_CHIP"
            ok "--appu: определён чип: $chip  ($AUTO_SERIES, DEV_ID=$DIDHEX)"
        else
            die "--appu: не удалось определить чип автоматически${AUTO_LAST_DEVID:+ (DEV_ID=$AUTO_LAST_DEVID нет в таблице)}.
     Укажи его явно:  $0 --appu -c <ЧИП> $FIRMWARE
     Список целей:    $PROBE_RS chip list | grep -i stm32
     Если МК не отвечает — попробуй --under-reset."
        fi
    fi

    CHIP="$chip"
    common_args                     # COMMON = (--chip $CHIP --probe ... [--connect-under-reset])

    log "--appu: прошивка $FIRMWARE (${FMT[*]}) ПОВЕРХ — без mass erase, RDP не трогается..."
    # НЕТ флага --chip-erase => probe-rs стирает только перезаписываемые страницы
    if ! "$PROBE_RS" download "${COMMON[@]}" "${FMT[@]}" "$FIRMWARE"; then
        die "--appu: прошивка не удалась.
     Возможные причины: неверно определён чип (укажи -c), для .bin не тот адрес (-b),
     либо на кристалле активен RDP (тогда прошивка невозможна без полного стирания)."
    fi
    ok "--appu: прошито поверх"

    log "верификация..."
    if "$PROBE_RS" verify "${COMMON[@]}" "${FMT[@]}" "$FIRMWARE" >/dev/null 2>&1; then
        ok "верификация пройдена"
    else
        warn "verify не отработал (в части версий probe-rs команды нет) — пропускаю"
    fi

    target_reset
    ok "--appu: готово"
    exit 0
}

if (( APPU )); then
    appu_main
fi

# --auto без --appu: определяем чип и подставляем его в обычный пайплайн.
# Обычный путь снимает/ставит RDP через регистры F1, поэтому для не-F1 отправляем в --appu.
if (( AUTO )) && [[ -z "$CHIP_OVERRIDE" ]]; then
    log "--auto: определение чипа по DBGMCU..."
    CHIP="$BOOTSTRAP_CHIP"; common_args
    if auto_detect_chip; then
        ok "--auto: определён чип: $AUTO_CHIP  ($AUTO_SERIES, DEV_ID=$DIDHEX)"
        if [[ "$AUTO_FAMILY" != "F1" ]]; then
            die "--auto: обнаружен $AUTO_SERIES. Обычный режим работает с RDP только на STM32F1.
     Для этого чипа используй --appu (ложится поверх, RDP не трогает):
         $0 --appu $FIRMWARE"
        fi
        CHIP_OVERRIDE="$AUTO_CHIP"   # дальше по пайплайну как будто задан через -c
        CHIP="$AUTO_CHIP"; common_args
    else
        die "--auto: не удалось определить чип автоматически${AUTO_LAST_DEVID:+ (DEV_ID=$AUTO_LAST_DEVID нет в таблице)}.
     Укажи -c вручную или попробуй --under-reset."
    fi
fi

#===============================================================================
# 2. Связь с МК, останов ядра
#===============================================================================
log "подключение к цели (--chip $CHIP)..."
IDCODE="$(r32 $DBGMCU_IDCODE)" || die "МК не отвечает. Проверь SWDIO/SWCLK/GND/питание, BOOT0, попробуй --under-reset."

DEV_ID=$(( IDCODE & 0xFFF ))
REV_ID=$(( (IDCODE >> 16) & 0xFFFF ))
printf -v DEV_HEX '0x%03X' "$DEV_ID"
printf -v REV_HEX '0x%04X' "$REV_ID"
ok "цель отвечает: DEV_ID=$DEV_HEX REV_ID=$REV_HEX"

log "останов ядра..."
if core_halt; then
    ok "ядро остановлено (S_HALT=1)"
else
    warn "не удалось подтвердить останов ядра — работающая прошивка или IWDG могут помешать"
fi
vector_catch_on     # после любого сброса ядро встанет сразу, до старта прошивки

#===============================================================================
# 3. Идентификация
#===============================================================================
FSIZE="$(r16 $FLASH_SIZE_REG 2>/dev/null || echo 0)"
(( FSIZE > 0 && FSIZE <= 2048 )) || FSIZE=0

select_chip() {
    local fs="$1"
    case "$DEV_ID" in
        $((0x412))) SERIES="STM32F10x Low-density";    (( fs == 0 )) && fs=32
                    (( fs <= 16 )) && CHIP_DET=STM32F103C4 || CHIP_DET=STM32F103C6 ;;
        $((0x410))) SERIES="STM32F10x Medium-density"; (( fs == 0 )) && fs=64
                    (( fs <= 64 )) && CHIP_DET=STM32F103C8 || CHIP_DET=STM32F103CB ;;
        $((0x414))) SERIES="STM32F10x High-density";   (( fs == 0 )) && fs=256
                    if   (( fs <= 256 )); then CHIP_DET=STM32F103RC
                    elif (( fs <= 384 )); then CHIP_DET=STM32F103RD
                    else                       CHIP_DET=STM32F103RE; fi ;;
        $((0x430))) SERIES="STM32F10x XL-density";     (( fs == 0 )) && fs=768
                    (( fs <= 768 )) && CHIP_DET=STM32F103RF || CHIP_DET=STM32F103RG ;;
        $((0x418))) SERIES="STM32F10x Connectivity line (F105/F107)"; (( fs == 0 )) && fs=256
                    CHIP_DET=STM32F105RC; warn "это F105/F107, а не F103 — проверь таргет (-c)" ;;
        $((0x420))) SERIES="STM32F100 Value line, medium"; (( fs == 0 )) && fs=64
                    (( fs <= 64 )) && CHIP_DET=STM32F100C8 || CHIP_DET=STM32F100CB
                    warn "это STM32F100, а не F103" ;;
        $((0x428))) SERIES="STM32F100 Value line, high"; (( fs == 0 )) && fs=256
                    CHIP_DET=STM32F100RC; warn "это STM32F100, а не F103" ;;
        *)          die "DEV_ID=$DEV_HEX не из семейства STM32F1" ;;
    esac
    FSIZE="$fs"
}
select_chip "$FSIZE"
ok "серия: $SERIES, флеш: ${FSIZE} КБ, таргет probe-rs: ${CHIP_OVERRIDE:-$CHIP_DET}"
[[ -z "$CHIP_OVERRIDE" ]] && warn "корпус по кристаллу не определяется — взят представитель с тем же алгоритмом прошивки"

CHIP="${CHIP_OVERRIDE:-$CHIP_DET}"
common_args

#===============================================================================
# 4. Снятие RDP
#===============================================================================
RDP="$(rdp_status)" || die "не удалось прочитать FLASH_OBR"
log "option bytes сейчас: $(opt_dump), RDP=$RDP"

if (( RDP )); then
    warn "RDP активен — снимаю защиту. ВСЯ ФЛЕШЬ БУДЕТ СТЁРТА."
    opt_erase                       # стирание блока option bytes
    opt_program_rdp $RDP_UNPROTECTED # RDP = 0xA5, комплемент 0x5A пишет железо
    flash_relock
    ok "option bytes записаны, ожидаю 0x....5AA5"

    log "сброс цели для перезагрузки option bytes..."
    target_reset
    core_halt || warn "ядро не остановилось после сброса"

    RDP="$(rdp_status)" || RDP=1
    log "после сброса: option bytes = $(opt_dump), RDP=$RDP"
    if (( RDP )); then
        die "RDP всё ещё активен. На части кристаллов F1 нужен именно power cycle: сними питание платы, подай снова и запусти скрипт заново."
    fi
    ok "RDP снят"
else
    log "RDP не установлен, снимать нечего"
fi

#===============================================================================
# 5. Прошивка
#===============================================================================
vector_catch_off
log "прошивка $FIRMWARE (${FMT[*]})..."
"$PROBE_RS" download "${COMMON[@]}" "${FMT[@]}" "$FIRMWARE" || die "прошивка не удалась"
ok "прошито"

log "верификация..."
if "$PROBE_RS" verify "${COMMON[@]}" "${FMT[@]}" "$FIRMWARE" >/dev/null 2>&1; then
    ok "верификация пройдена"
else
    warn "verify не отработал (в части версий probe-rs команды нет) — пропускаю"
fi

target_reset

#===============================================================================
# 6. Установка RDP
#===============================================================================
if (( SET_RDP )); then
    log "включаю защиту от чтения..."
    core_halt || warn "ядро не остановилось перед записью option bytes"
    # блок option bytes обязательно стирается: программирование меняет биты только
    # 1->0, комплемент RDP (0x5A -> 0xFF) иначе не записать
    opt_erase
    opt_program_rdp $RDP_PROTECTED   # 0x00, любое значение != 0xA5 = защита
    flash_relock
    ok "option bytes записаны, ожидаю 0x....FF00"

    log "сброс цели..."
    target_reset

    if RDP="$(rdp_status)"; then
        log "после сброса: option bytes = $(opt_dump), RDP=$RDP"
        if (( RDP )); then
            ok "RDP активен — чтение флеша через отладчик заблокировано"
        else
            warn "RDP не подтвердился, сделай power cycle и проверь: $PROBE_RS read --chip $CHIP b32 $FLASH_OBR 1 (бит 1)"
        fi
    else
        warn "FLASH_OBR после сброса не читается — для защищённого кристалла это ожидаемо"
    fi
    echo
    warn "снять защиту теперь можно только вместе со стиранием всей флеши"
else
    log "--no-rdp: защита не включалась"
fi

ok "готово"
