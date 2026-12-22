# shellcheck shell=bash
# Bootify orchestrator - first run: analyse payloads, partition the disk, stage files.

# size spec -> MiB ("40G", "500M", "1T", bare number = GiB); "rest" -> -1; "" -> 0
size_mib() {
    local s=${1,,}
    case $s in
        '') echo 0 ;;
        rest) echo -1 ;;
        *t|*tb|*tib) echo $(( ${s%%[a-z]*} * 1024 * 1024 )) ;;
        *g|*gb|*gib) echo $(( ${s%%[a-z]*} * 1024 )) ;;
        *m|*mb|*mib) echo $(( ${s%%[a-z]*} )) ;;
        *[0-9]) echo $(( s * 1024 )) ;;
        *) echo 0 ;;
    esac
}

default_size_mib() {
    local i=$1
    case ${E_TYPE[$i]} in
        windows-xp) echo $((20 * 1024)) ;;
        windows-nt6) if [ "${E_BUILD[$i]:-0}" -lt 9200 ]; then echo $((40 * 1024)); else echo $((64 * 1024)); fi ;;
        *) echo $((32 * 1024)) ;;
    esac
}

is_staged_type() { case ${E_TYPE[$1]} in ubuntu|anaconda|manual) return 0 ;; esac; return 1; }

# ---- analysis ---------------------------------------------------------------
analyze_nt6() {
    local i=$1 m wim
    m=$(iso_mount "$i") || die "Cannot mount ${E_ISO[$i]}"
    wim=$(find "$m/" -maxdepth 2 -ipath '*/sources/install.*' \( -iname '*.wim' -o -iname '*.esd' -o -iname '*.swm' \) | sort | head -n1)
    [ -n "$wim" ] || die "${E_NAME[$i]}: no sources/install.wim|esd|swm found"
    E_WIMFILE[$i]=${wim#"$m"/}

    local tab
    tab=$(wiminfo "$wim" 2>>"$BFY_LOG" | awk -F': *' '
        /^Index:/ { if (idx) print idx "|" name "|" arch "|" maj "|" min "|" bld "|" lang; idx=$2; name=arch=maj=min=bld=lang="" }
        /^Name:/ { name=$2 } /^Architecture:/ { arch=$2 } /^Major Version:/ { maj=$2 }
        /^Minor Version:/ { min=$2 } /^Build:/ { bld=$2 } /^Default Language:/ { lang=$2 }
        END { if (idx) print idx "|" name "|" arch "|" maj "|" min "|" bld "|" lang }')
    [ -n "$tab" ] || die "${E_NAME[$i]}: could not read image list from $wim"

    local pick=""
    if [ -n "${E_INDEX[$i]}" ]; then
        pick=${E_INDEX[$i]}
    elif [ -n "${E_EDITION[$i]}" ]; then
        pick=$(awk -F'|' -v e="${E_EDITION[$i],,}" 'index(tolower($2), e) { print $1; exit }' <<<"$tab")
        [ -n "$pick" ] || warn "${E_NAME[$i]}: no edition matching '${E_EDITION[$i]}'"
    fi
    if [ -z "$pick" ]; then
        local def
        def=$(awk -F'|' 'tolower($2) ~ /(^| )(pro|professional)( |$)/ { print $1; exit }' <<<"$tab")
        [ -n "$def" ] || def=1
        if [ "$(wc -l <<<"$tab")" -gt 1 ] && [ "${CFG_AUTO_CONFIRM:-no}" != yes ]; then
            echo >&2
            echo "Editions available in ${E_LABEL[$i]} (${E_ISO[$i]##*/}):" >&2
            awk -F'|' '{ printf "   %2s) %s [%s]\n", $1, $2, $3 }' <<<"$tab" >&2
            pick=$(ask "Which edition to install? [$def]" "$def")
        else
            pick=$def
        fi
    fi
    local row
    row=$(awk -F'|' -v p="$pick" '$1==p' <<<"$tab")
    [ -n "$row" ] || die "${E_NAME[$i]}: image index '$pick' does not exist"
    IFS='|' read -r E_WIMIDX[$i] E_WIMNAME[$i] E_ARCH[$i] _maj _min E_BUILD[$i] E_LANG[$i] <<<"$row"
    E_VER[$i]="${_maj:-6}.${_min:-1}"
    if [ -z "${E_BUILD[$i]}" ]; then   # very old WIM XML without version info: guess from the name
        case ${E_WIMNAME[$i],,} in *vista*) E_BUILD[$i]=6002 ;; *" 7 "*|*" 7") E_BUILD[$i]=7601 ;; *8.1*) E_BUILD[$i]=9600 ;; *" 8 "*) E_BUILD[$i]=9200 ;; *) E_BUILD[$i]=10240 ;; esac
    fi
    [ -n "${E_LANG[$i]}" ] || E_LANG[$i]=en-US
    info "${E_NAME[$i]}: ${E_WIMNAME[$i]} (index ${E_WIMIDX[$i]}, ${E_ARCH[$i]}, build ${E_BUILD[$i]})"
    iso_umount "$i"
}

analyze_xp() {
    local i=$1 m
    m=$(iso_mount "$i") || die "Cannot mount ${E_ISO[$i]}"
    ipath "$m" I386/TXTSETUP.SIF >/dev/null || die "${E_NAME[$i]}: I386/TXTSETUP.SIF not found"
    ipath "$m" I386/SETUPLDR.BIN >/dev/null || die "${E_NAME[$i]}: I386/SETUPLDR.BIN not found"
    E_ARCH[$i]=x86; E_BUILD[$i]=2600; E_VER[$i]=5.1
    iso_umount "$i"
}

analyze_all() {
    say "Analysing installation media"
    local i
    for i in "${!E_NAME[@]}"; do
        case ${E_TYPE[$i]} in
            windows-nt6) analyze_nt6 "$i" ;;
            windows-xp) analyze_xp "$i" ;;
            *) info "${E_NAME[$i]}: ${E_LABEL[$i]} [${E_TYPE[$i]}]" ;;
        esac
    done
}

validate_plan() {
    local i
    for i in "${!E_NAME[@]}"; do
        case ${E_TYPE[$i]} in
            windows-xp)
                [ "$FW" = bios ] || die "Windows XP cannot be installed on a UEFI system. Reboot the Bootify media in Legacy/CSM (BIOS) mode, or remove XP from the plan." ;;
            windows-nt6)
                case ${E_ARCH[$i]} in
                    x86_64|amd64) ;;
                    x86|i386) [ "$FW" = bios ] || die "${E_NAME[$i]}: 32-bit Windows cannot be installed in UEFI mode here. Boot in Legacy/CSM mode or use a 64-bit image." ;;
                    *) die "${E_NAME[$i]}: unsupported Windows architecture '${E_ARCH[$i]}'" ;;
                esac
                if [ "$FW" = uefi ] && [ "${E_BUILD[$i]}" -lt 7600 ]; then
                    die "${E_NAME[$i]}: Windows Vista cannot be installed in UEFI mode by Bootify."
                fi ;;
        esac
    done
}

# ---- disk selection -----------------------------------------------------------
choose_disk() {
    local media_disk="" d
    [ -n "${BFY_MEDIA_DEV:-}" ] && media_disk=$(basename "$BFY_MEDIA_DEV" | sed -E 's/p?[0-9]+$//')
    local disks=()
    for d in /sys/block/*; do
        d=$(basename "$d")
        case $d in loop*|ram*|zram*|sr*|fd*|dm-*|md*) continue ;; esac
        [ "$d" = "$media_disk" ] && continue
        [ "$(cat "/sys/block/$d/size")" -gt 0 ] || continue
        [ "$(cat "/sys/block/$d/removable" 2>/dev/null)" = 1 ] && [ "$d" != "${CFG_TARGET_DISK#/dev/}" ] && continue
        disks+=("/dev/$d")
    done

    if [ -n "${CFG_TARGET_DISK:-}" ]; then
        DISK=$CFG_TARGET_DISK
        [ -b "$DISK" ] || die "Configured TARGET_DISK $DISK does not exist"
    else
        [ ${#disks[@]} -gt 0 ] || die "No suitable target disk found"
        say "Available target disks"
        for d in "${disks[@]}"; do
            printf '    %-14s %8s  %s\n' "$d" "$(( $(disk_bytes "$d") / 1000000000 ))GB" \
                "$(cat "/sys/block/$(basename "$d")/device/model" 2>/dev/null | xargs)" >&2
        done
        while true; do
            DISK=$(ask "Install to which disk? [${disks[0]}]" "${disks[0]}")
            [ -b "$DISK" ] && break
            warn "$DISK is not a block device"
        done
    fi
    [ "$(basename "$DISK")" != "$media_disk" ] || die "$DISK is the Bootify media itself"

    if [ "${CFG_AUTO_CONFIRM:-no}" != yes ] || [ -z "${CFG_TARGET_DISK:-}" ]; then
        echo >&2
        printf '\033[1;31m!!! ALL DATA ON %s (%s GB) WILL BE PERMANENTLY ERASED !!!\033[0m\n' \
            "$DISK" "$(( $(disk_bytes "$DISK") / 1000000000 ))" >&2
        [ "$(ask 'Type ERASE to continue:')" = ERASE ] || die "Aborted by user"
    fi
}

# ---- layout -------------------------------------------------------------------
# Builds L_* arrays describing partitions in on-disk order, then partitions.
partition_disk() {
    local i ss nt6=0 xp=-1 staged_mib=0 nlogical=0
    ss=$(blockdev --getss "$DISK")
    for i in "${!E_NAME[@]}"; do
        [ "${E_TYPE[$i]}" = windows-nt6 ] && nt6=1
        [ "${E_TYPE[$i]}" = windows-xp ] && xp=$i
        is_staged_type "$i" && staged_mib=$(( staged_mib + E_ISOMB[i] + 64 ))
    done
    [ "$xp" -ge 0 ] && [ "$ss" != 512 ] && die "Windows XP needs a disk with 512-byte sectors ($DISK uses $ss)"

    # OS install order on disk: XP (primary, first), NT6 by build, then the rest in plan order
    local nt6_order linux_order=()
    nt6_order=$(for i in "${!E_NAME[@]}"; do [ "${E_TYPE[$i]}" = windows-nt6 ] && echo "${E_BUILD[$i]} $i"; done | sort -n | awk '{print $2}')
    for i in "${!E_NAME[@]}"; do case ${E_TYPE[$i]} in windows-*) ;; *) linux_order+=("$i") ;; esac; done
    OS_ORDER=($nt6_order "${linux_order[@]}")

    # sizes
    local cid_mib=512 total=0 extra disk_mib want=() recipients=() rest=-1
    [ "$nt6" = 1 ] && cid_mib=2048
    disk_mib=$(( $(disk_bytes "$DISK") / 1048576 ))
    for i in "${!E_NAME[@]}"; do
        want[$i]=$(size_mib "${E_SIZE[$i]}")
        if [ "${want[$i]}" -eq -1 ]; then rest=$i; want[$i]=$(default_size_mib "$i")
        elif [ "${want[$i]}" -eq 0 ]; then want[$i]=$(default_size_mib "$i"); [ "${E_TYPE[$i]}" != windows-xp ] && recipients+=("$i")
        fi
        total=$(( total + want[i] ))
    done
    if [ "$FW" = uefi ]; then total=$(( total + 512 + 16 + cid_mib )); else total=$(( total + cid_mib )); nlogical=${#OS_ORDER[@]}; fi
    [ "$staged_mib" -gt 0 ] && { total=$(( total + staged_mib + 256 )); nlogical=$(( nlogical + 1 )); }
    total=$(( total + 4 + nlogical * 2 + 32 ))
    if [ "$total" -gt "$disk_mib" ]; then
        die "Disk too small: plan needs $(( total / 1024 )) GiB, $DISK has $(( disk_mib / 1024 )) GiB. Reduce sizes with size=... in the plan."
    fi
    extra=$(( disk_mib - total ))
    if [ "$rest" -ge 0 ]; then recipients=("$rest"); fi
    if [ ${#recipients[@]} -gt 0 ]; then
        local share=$(( extra / ${#recipients[@]} ))
        for i in "${recipients[@]}"; do want[$i]=$(( want[i] + share )); done
    fi

    # build sfdisk script
    local script n=1
    PN_ESP=""; PN_MSR=""; PN_EXT=""; PN_STAGE=""
    if [ "$FW" = uefi ]; then
        PT=gpt
        script="label: gpt"$'\n'
        script+="$(partdev "$DISK" $n) : size=512MiB, type=$GPT_ESP, name=\"EFI system partition\""$'\n'; PN_ESP=$n; n=$((n+1))
        script+="$(partdev "$DISK" $n) : size=16MiB, type=$GPT_MSR, name=\"Microsoft reserved partition\""$'\n'; PN_MSR=$n; n=$((n+1))
        script+="$(partdev "$DISK" $n) : size=${cid_mib}MiB, type=$GPT_BASIC, name=\"BOOTIFY-CIDATA\""$'\n'; PN_CIDATA=$n; n=$((n+1))
        for i in "${OS_ORDER[@]}"; do
            local t=$GPT_LINUX; [ "${E_TYPE[$i]}" = windows-nt6 ] && t=$GPT_BASIC
            script+="$(partdev "$DISK" $n) : size=${want[$i]}MiB, type=$t, name=\"${E_LABEL[$i]//\"/}\""$'\n'
            E_PART[$i]=$n; n=$((n+1))
        done
        [ "$staged_mib" -gt 0 ] && { script+="$(partdev "$DISK" $n) : size=$(( staged_mib + 256 ))MiB, type=$GPT_LINUX, name=\"BOOTIFY-STAGE\""$'\n'; PN_STAGE=$n; }
    else
        PT=msdos
        script="label: dos"$'\n'
        if [ "$xp" -ge 0 ]; then
            script+="$(partdev "$DISK" $n) : size=${want[$xp]}MiB, type=c, bootable"$'\n'; E_PART[$xp]=$n; n=$((n+1))
            script+="$(partdev "$DISK" $n) : size=${cid_mib}MiB, type=c"$'\n'; PN_CIDATA=$n; n=$((n+1))
        else
            script+="$(partdev "$DISK" $n) : size=${cid_mib}MiB, type=c, bootable"$'\n'; PN_CIDATA=$n; n=$((n+1))
        fi
        if [ ${#OS_ORDER[@]} -gt 0 ] || [ "$staged_mib" -gt 0 ]; then
            script+="$(partdev "$DISK" $n) : type=f"$'\n'; PN_EXT=$n
            n=5
            for i in "${OS_ORDER[@]}"; do
                local t=83; [ "${E_TYPE[$i]}" = windows-nt6 ] && t=7
                script+="$(partdev "$DISK" $n) : size=${want[$i]}MiB, type=$t"$'\n'
                E_PART[$i]=$n; n=$((n+1))
            done
            [ "$staged_mib" -gt 0 ] && { script+="$(partdev "$DISK" $n) : size=$(( staged_mib + 256 ))MiB, type=83"$'\n'; PN_STAGE=$n; }
        fi
    fi

    say "Partition layout for $DISK ($FW / $PT)"
    printf '%s' "$script" | sed 's/^/    /' >&2
    log "$script"

    # wipe and partition
    local p
    for p in /sys/block/"$(basename "$DISK")"/"$(basename "$DISK")"*; do
        [ -e "$p" ] && umount "/dev/$(basename "$p")" 2>/dev/null
    done
    runq wipefs -a -f "$DISK"
    printf '%s' "$script" | runq sfdisk --wipe always --wipe-partitions always "$DISK" || die "sfdisk failed (see log)"
    runq blockdev --rereadpt "$DISK"; sleep 2
    for i in "${!E_NAME[@]}"; do wait_for_dev "$(pdev "${E_PART[$i]}")" || die "partition ${E_PART[$i]} did not appear"; done
}

format_partitions() {
    say "Formatting partitions"
    local i dev
    if [ -n "$PN_ESP" ]; then runq mkfs.vfat -F 32 -n EFI "$(pdev "$PN_ESP")" || die "mkfs ESP failed"; fi
    dev=$(pdev "$PN_CIDATA")
    runq mkfs.vfat -F 32 -n CIDATA -h "$(part_start "$dev")" "$dev" || die "mkfs CIDATA failed"
    if [ -n "$PN_STAGE" ]; then
        runq mkfs.ext4 -q -F -L BFY_STAGE -O ^metadata_csum_seed,^orphan_file "$(pdev "$PN_STAGE")" || die "mkfs STAGE failed"
    fi
    for i in "${!E_NAME[@]}"; do
        dev=$(pdev "${E_PART[$i]}")
        case ${E_TYPE[$i]} in
            windows-xp) runq mkfs.vfat -F 32 -n WINXP -h "$(part_start "$dev")" "$dev" || die "mkfs XP failed" ;;
            windows-nt6) runq mkntfs -Q -L "$(cut -c1-32 <<<"${E_NAME[$i]}")" -p "$(part_start "$dev")" "$dev" || die "mkntfs failed" ;;
            manual) runq wipefs -a "$dev" ;;
            *) runq mkfs.ext4 -q -F -L "$(cut -c1-16 <<<"${E_NAME[$i]}")" "$dev" ;;
        esac
    done
}

stage_payloads() {
    [ -n "$PN_STAGE" ] || return 0
    say "Copying Linux installation media to the staging partition"
    local m=/media/stage i
    mkdir -p "$m"; mount "$(pdev "$PN_STAGE")" "$m" || die "cannot mount staging partition"
    mkdir -p "$m/payloads"
    for i in "${!E_NAME[@]}"; do
        is_staged_type "$i" || continue
        info "${E_LABEL[$i]}"
        pv -N "${E_NAME[$i]}" "$BFY_MEDIA/${E_ISO[$i]}" >"$m/payloads/${E_NAME[$i]}.iso" ||
            die "copy of ${E_ISO[$i]} failed"
        E_STAGED[$i]=/payloads/${E_NAME[$i]}.iso
    done
    sync; umount "$m"
}

build_steps() {
    STEPS=()
    local i has_nt6=0
    for i in "${!E_NAME[@]}"; do [ "${E_TYPE[$i]}" = windows-xp ] && STEPS+=("xp:$i"); done
    for i in "${OS_ORDER[@]}"; do [ "${E_TYPE[$i]}" = windows-nt6 ] && { STEPS+=("nt6apply:$i"); has_nt6=1; }; done
    for i in "${OS_ORDER[@]}"; do [ "${E_TYPE[$i]}" = debian ] && STEPS+=("debian:$i"); done
    [ "$has_nt6" = 1 ] && STEPS+=("winpe:0")
    for i in "${OS_ORDER[@]}"; do
        case ${E_TYPE[$i]} in ubuntu|anaconda) STEPS+=("${E_TYPE[$i]}:$i") ;; esac
    done
    STEPS+=("finalize:0")
    STEP_IDX=0; STEP_LAUNCHED=0
}

prepare() {
    FW=bios; [ -d /sys/firmware/efi ] && FW=uefi
    say "Bootify ${BFY_ID}: ${#E_NAME[@]} operating system(s), firmware mode: ${FW^^}"
    E_PART=(); E_VER=(); E_BUILD=(); E_ARCH=(); E_WIMIDX=(); E_WIMFILE=(); E_WIMNAME=(); E_LANG=(); E_STAGED=()
    analyze_all
    validate_plan
    choose_disk
    partition_disk
    format_partitions

    mount -t vfat "$(pdev "$PN_CIDATA")" "$BFY_SMNT" || die "cannot mount CIDATA"
    BFY_STATE_DEV=$(pdev "$PN_CIDATA")
    mkdir -p "$BFY_SMNT/bootify-state/$BFY_ID"
    build_steps
    state_save

    local i
    for i in "${!E_NAME[@]}"; do [ "${E_TYPE[$i]}" = windows-xp ] && xp_prepare "$i"; done
    stage_payloads
    state_save
    save_log
    say "Disk prepared. Installation steps: ${STEPS[*]}"
}
