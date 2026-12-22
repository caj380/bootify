# shellcheck shell=bash
# Bootify orchestrator - shared helpers.
# Sourced by bootify-run; runs inside the Bootify initramfs (Alpine based).

BFY_MEDIA=/media/bootify          # the Bootify USB/DVD (iso9660)
BFY_SMNT=/media/bfy-state         # the CIDATA partition on the target disk (state, seeds, WinPE)
BFY_LOG=/tmp/bootify.log
BFY_ID=$(sed -n 's/.*bootify\.id=\([^ ]*\).*/\1/p' /proc/cmdline)

# Partition type GUIDs (GPT)
GPT_ESP=C12A7328-F81F-11D2-BA4B-00A0C93EC93B
GPT_MSR=E3C9E316-0B5C-4DB8-817D-F92DF00215AE
GPT_BASIC=EBD0A0A2-B9E5-4433-87C0-68B6B72699C7
GPT_LINUX=0FC63DAF-8483-4772-8E79-3D69D8477DE4

log()  { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" >>"$BFY_LOG"; }
say()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*" >&2; log "==> $*"; }
info() { printf '    %s\n' "$*" >&2; log "    $*"; }
warn() { printf '\033[1;33mWARNING:\033[0m %s\n' "$*" >&2; log "WARNING: $*"; }

# run CMD...: log the command and its output; output also shown on screen.
run() {
    log "+ $*"
    "$@" 2>&1 | tee -a "$BFY_LOG"
    local rc=${PIPESTATUS[0]}
    [ "$rc" -eq 0 ] || log "  -> exit $rc"
    return "$rc"
}
# runq CMD...: like run, but output only goes to the log.
runq() {
    log "+ $*"
    "$@" >>"$BFY_LOG" 2>&1
    local rc=$?
    [ "$rc" -eq 0 ] || log "  -> exit $rc"
    return "$rc"
}

die() {
    printf '\n\033[1;31mERROR:\033[0m %s\n' "$*" >&2
    log "ERROR: $*"
    save_log
    rescue_menu
}

rescue_menu() {
    while true; do
        printf '\n[r]etry from current state  [s]hell  [b]reboot  [p]oweroff  [l]og > ' >&2
        local a; read -r a || a=s
        case $a in
            r|R) exec /bin/bash /usr/local/bin/bootify-run ;;
            s|S) echo "Type 'exit' to return to this menu. Log: $BFY_LOG" >&2; bash -l ;;
            b|B) do_reboot ;;
            p|P) sync; poweroff -f ;;
            l|L) less "$BFY_LOG" ;;
        esac
    done
}

ask() { # ask "prompt" [default] -> echo answer
    local a
    printf '%s ' "$1" >&2
    read -r a || a=
    [ -n "$a" ] || a=${2-}
    printf '%s' "$a"
}

save_log() {
    if mountpoint -q "$BFY_SMNT" && [ -d "$BFY_SMNT/bootify-state/$BFY_ID" ]; then
        cat "$BFY_LOG" >>"$BFY_SMNT/bootify-state/$BFY_ID/bootify.log" 2>/dev/null
        : >"$BFY_LOG"
        sync
    fi
}

do_reboot() {
    save_log
    sync
    umount -a -r 2>/dev/null
    reboot -f
}

# reboot_countdown "message": give the user a chance to interrupt.
reboot_countdown() {
    say "$1"
    printf 'Rebooting in 10 seconds (press Enter for a shell instead)... ' >&2
    if read -r -t 10 _; then
        echo "Type 'exit' to reboot." >&2
        bash -l
    fi
    do_reboot
}

# partdev DISK N  ->  /dev/sda5 or /dev/nvme0n1p5
partdev() {
    case $1 in
        *[0-9]) printf '%sp%s' "$1" "$2" ;;
        *) printf '%s%s' "$1" "$2" ;;
    esac
}
disk_of_part() { printf '/dev/%s' "$(basename "$(readlink -f "/sys/class/block/$(basename "$1")/..")")"; }
part_start()   { cat "/sys/class/block/$(basename "$1")/start"; }
fs_uuid()      { blkid -p -s UUID -o value "$1" 2>/dev/null; }
part_uuid()    { blkid -p -s PART_ENTRY_UUID -o value "$1" 2>/dev/null; }
disk_bytes()   { echo $(( $(cat "/sys/block/$(basename "$1")/size") * 512 )); }

# sfd_field DEV start|size : value (in sectors) from the partition table
sfd_field() {
    sfdisk -d "$(disk_of_part "$1")" | awk -v d="$1" -v f="$2" '
        $1==d { for (i=2;i<=NF;i++) { if ($i ~ "^"f"=") { v=$i; sub("^"f"=","",v); if (v=="") v=$(i+1); gsub(",","",v); print v; exit } } }'
}

wait_for_dev() { local i; for i in $(seq 1 30); do [ -b "$1" ] && return 0; sleep 1; done; return 1; }

# ipath BASE REL: resolve REL under BASE case-insensitively (ISO9660 name mapping varies)
ipath() {
    local cur=$1 comp next
    local IFS=/
    for comp in $2; do
        [ -n "$comp" ] || continue
        next=$(find "$cur" -mindepth 1 -maxdepth 1 -iname "$comp" 2>/dev/null | head -n1)
        [ -n "$next" ] || return 1
        cur=$next
    done
    printf '%s' "$cur"
}

xml_escape() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g' <<<"$1"; }
crlf() { sed 's/$/\r/'; }

hostname_for() { # per-OS hostname, max 15 chars (NetBIOS)
    local h="${CFG_HOSTNAME}-${E_NAME[$1]}"
    h=$(printf '%s' "$h" | tr -c 'A-Za-z0-9-' '-' | cut -c1-15 | sed 's/-*$//')
    printf '%s' "$h"
}

# ---- ISO handling -----------------------------------------------------------
iso_mount() { # iso_mount IDX -> echoes mountpoint
    local i=$1 m="/media/iso$1" f="$BFY_MEDIA/${E_ISO[$1]}"
    mkdir -p "$m"
    mountpoint -q "$m" && { printf '%s' "$m"; return 0; }
    mount -o loop,ro -t udf "$f" "$m" 2>/dev/null ||
        mount -o loop,ro -t iso9660 "$f" "$m" 2>/dev/null ||
        { log "cannot mount $f"; return 1; }
    printf '%s' "$m"
}
iso_umount() { umount "/media/iso$1" 2>/dev/null; }

# ---- media / state discovery ------------------------------------------------
find_media() {
    mkdir -p "$BFY_MEDIA"
    mountpoint -q "$BFY_MEDIA" && [ -f "$BFY_MEDIA/bootify/id-$BFY_ID" ] && return 0
    local i dev
    for i in $(seq 1 45); do
        for dev in /dev/sr* /dev/sd* /dev/vd* /dev/nvme*n* /dev/mmcblk* /dev/xvd*; do
            [ -b "$dev" ] || continue
            mount -o ro -t iso9660 "$dev" "$BFY_MEDIA" 2>/dev/null || continue
            if [ -f "$BFY_MEDIA/bootify/id-$BFY_ID" ]; then
                BFY_MEDIA_DEV=$dev
                log "media found on $dev"
                return 0
            fi
            umount "$BFY_MEDIA"
        done
        [ "$i" = 1 ] && info "Waiting for the Bootify media to appear..."
        sleep 1
    done
    return 1
}

# Find an existing install in progress (CIDATA partition holding our state).
find_state() {
    mkdir -p "$BFY_SMNT"
    local dev
    for dev in $(blkid -c /dev/null -o device -t LABEL=CIDATA 2>/dev/null); do
        mount -t vfat "$dev" "$BFY_SMNT" 2>/dev/null || continue
        if [ -f "$BFY_SMNT/bootify-state/$BFY_ID/state.sh" ]; then
            BFY_STATE_DEV=$dev
            return 0
        fi
        umount "$BFY_SMNT"
    done
    return 1
}

# Was this plan already fully installed on some disk?
find_completed() {
    local dev m=/media/bfy-done f
    mkdir -p "$m"
    for dev in $(blkid -c /dev/null -o device -t TYPE=vfat 2>/dev/null); do
        mount -o ro -t vfat "$dev" "$m" 2>/dev/null || continue
        for f in "$m/bootify-complete-$BFY_ID" "$m/bootify/bootify-complete-$BFY_ID"; do
            [ -f "$f" ] && { umount "$m"; BFY_DONE_DEV=$dev; return 0; }
        done
        umount "$m"
    done
    return 1
}

STATE_VARS=(FW PT STEP_IDX STEP_LAUNCHED STEPS PN_ESP PN_MSR PN_CIDATA PN_EXT PN_STAGE
            E_PART E_VER E_BUILD E_ARCH E_WIMIDX E_WIMFILE E_WIMNAME E_LANG E_STAGED)

state_save() {
    local f="$BFY_SMNT/bootify-state/$BFY_ID/state.sh"
    mkdir -p "$(dirname "$f")"
    declare -p "${STATE_VARS[@]}" 2>/dev/null |
        sed -E 's/^declare -(-|a) /declare -g\1 /; s/^declare -g- /declare -g /' >"$f.tmp"
    mv "$f.tmp" "$f"
    sync
}

state_load() {
    # shellcheck disable=SC1090
    source "$BFY_SMNT/bootify-state/$BFY_ID/state.sh"
    DISK=$(disk_of_part "$BFY_STATE_DEV")
    log "state loaded: DISK=$DISK FW=$FW step=$STEP_IDX launched=$STEP_LAUNCHED steps=${STEPS[*]}"
}

pdev() { partdev "$DISK" "$1"; }        # pdev N -> device path on target disk

# Move the firmware entry we booted from (the Bootify media) to the front of
# the UEFI BootOrder, so reboots during installation come back to us even if
# an OS installer re-ordered things.
uefi_keep_media_first() {
    [ "$FW" = uefi ] || return 0
    local cur order new
    cur=$(efibootmgr 2>/dev/null | sed -n 's/^BootCurrent: //p')
    order=$(efibootmgr 2>/dev/null | sed -n 's/^BootOrder: //p')
    [ -n "$cur" ] && [ -n "$order" ] || return 0
    new=$(printf '%s\n' "$cur" $(tr ',' ' ' <<<"$order") | awk '!seen[$0]++' | paste -sd, -)
    [ "$new" = "$order" ] || runq efibootmgr -o "$new"
}
