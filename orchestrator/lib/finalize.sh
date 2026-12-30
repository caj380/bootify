# shellcheck shell=bash
# Bootify orchestrator - final step: permanent GRUB menu for every installed OS.

grub_entry_bls() { # grub_entry_bls IDX MOUNT ROOTUUID : direct-kernel entries from BLS snippets
    local i=$1 mnt=$2 uuid=$3 f title linux initrd opts kopts=""
    [ -f "$mnt/boot/grub2/grubenv" ] && kopts=$(sed -n 's/^kernelopts=//p' "$mnt/boot/grub2/grubenv")
    for f in $(ls -r "$mnt"/boot/loader/entries/*.conf 2>/dev/null | head -n 2); do
        title=$(sed -n 's/^title[[:space:]]\+//p' "$f" | head -n1)
        linux=$(sed -n 's/^linux[[:space:]]\+//p' "$f" | head -n1)
        initrd=$(sed -n 's/^initrd[[:space:]]\+//p' "$f" | tr '\n' ' ')
        opts=$(sed -n 's/^options[[:space:]]\+//p' "$f" | head -n1)
        opts=${opts//\$kernelopts/$kopts}
        [ -n "$linux" ] || continue
        [ -e "$mnt$linux" ] || linux=/boot$linux
        local ird="" x
        for x in $initrd; do [ -e "$mnt$x" ] || x=/boot$x; ird="$ird $x"; done
        cat <<EOF
menuentry "${title:-${E_LABEL[$i]}} (direct kernel boot)" --class gnu-linux {
  savedefault
  search --no-floppy --fs-uuid --set=root $uuid
  linux $linux $opts
  initrd$ird
}
EOF
    done
}

grub_entries() {
    local i dev uuid t=/media/fin
    mkdir -p "$t"
    for i in "${!E_NAME[@]}"; do
        dev=$(pdev "${E_PART[$i]}")
        uuid=$(fs_uuid "$dev")
        local label=${E_LABEL[$i]//\"/}
        case ${E_TYPE[$i]} in
        windows-xp)
            cat <<EOF
menuentry "$label" --class windows {
  savedefault
  search --no-floppy --fs-uuid --set=root $uuid
  ntldr /ntldr
}
EOF
            ;;
        windows-nt6) ;;   # handled once below (shared Windows Boot Manager)
        ubuntu)
            cat <<EOF
menuentry "$label" --class ubuntu {
  savedefault
  search --no-floppy --fs-uuid --set=root $uuid
  configfile /boot/grub/grub.cfg
}
EOF
            ;;
        anaconda)
            mount -o ro "$dev" "$t" 2>/dev/null || { warn "cannot mount ${E_NAME[$i]}"; continue; }
            local id efi=""
            id=$(. "$t/etc/os-release" 2>/dev/null; echo "${ID:-fedora}")
            if [ "$FW" = uefi ]; then
                local esp=/media/finesp d; mkdir -p "$esp"; mount -o ro "$(pdev "$PN_ESP")" "$esp"
                for d in "$id" redhat centos fedora rocky almalinux; do
                    for x in grubx64.efi shimx64.efi; do
                        [ -z "$efi" ] && [ -f "$esp/EFI/$d/$x" ] && efi=/EFI/$d/$x
                    done
                done
                umount "$esp"
                [ -n "$efi" ] && cat <<EOF
menuentry "$label" --class fedora {
  savedefault
  search --no-floppy --fs-uuid --set=root $(fs_uuid "$(pdev "$PN_ESP")")
  chainloader $efi
}
EOF
            else
                cat <<EOF
menuentry "$label" --class fedora {
  savedefault
  search --no-floppy --fs-uuid --set=root $uuid
  chainloader +1
}
EOF
            fi
            grub_entry_bls "$i" "$t" "$uuid"
            umount "$t"
            ;;
        debian)
            cat <<EOF
menuentry "$label" --class debian {
  savedefault
  search --no-floppy --fs-uuid --set=root $uuid
  linux /vmlinuz root=UUID=$uuid ro quiet
  initrd /initrd.img
}
EOF
            ;;
        manual)
            local stg; stg=$(fs_uuid "$(pdev "$PN_STAGE")")
            cat <<EOF
menuentry "$label - boot installer ISO (install it onto partition ${E_PART[$i]})" --class iso {
  search --no-floppy --fs-uuid --set=root $stg
  set iso_path=${E_STAGED[$i]}
  export iso_path
  loopback loop \$iso_path
  set root=(loop)
  if [ -f /boot/grub/loopback.cfg ]; then configfile /boot/grub/loopback.cfg
  else echo "This ISO has no /boot/grub/loopback.cfg - it cannot be booted from disk."; sleep 10; fi
}
menuentry "$label - installed system (partition ${E_PART[$i]})" --class gnu-linux {
  savedefault
  set root=(hd0,${PT}${E_PART[$i]})
  if [ -f /boot/grub/grub.cfg ]; then configfile /boot/grub/grub.cfg
  elif [ -f /boot/grub2/grub.cfg ]; then configfile /boot/grub2/grub.cfg
  else chainloader +1; fi
}
EOF
            ;;
        esac
    done

    local has_nt6=0
    for i in "${!E_NAME[@]}"; do [ "${E_TYPE[$i]}" = windows-nt6 ] && has_nt6=1; done
    if [ "$has_nt6" = 1 ]; then
        local names; names=$(for i in "${!E_NAME[@]}"; do [ "${E_TYPE[$i]}" = windows-nt6 ] && printf '%s, ' "${E_WIMNAME[$i]:-${E_LABEL[$i]}}"; done)
        if [ "$FW" = uefi ]; then
            cat <<EOF
menuentry "Windows Boot Manager (${names%, })" --class windows {
  savedefault
  search --no-floppy --fs-uuid --set=root $(fs_uuid "$(pdev "$PN_ESP")")
  chainloader /EFI/Microsoft/Boot/bootmgfw.efi
}
EOF
        else
            cat <<EOF
menuentry "Windows Boot Manager (${names%, })" --class windows {
  savedefault
  search --no-floppy --fs-uuid --set=root $(fs_uuid "$(pdev "$PN_CIDATA")")
  ntldr /bootmgr
}
EOF
        fi
    fi
}

finalize() {
    say "Installing the Bootify boot menu"
    local bootdir g
    if [ "$FW" = uefi ]; then
        local esp=/media/esp; mkdir -p "$esp"
        mount "$(pdev "$PN_ESP")" "$esp" || die "cannot mount ESP"
        bootdir=$esp/bootify
        mkdir -p "$bootdir"
        run grub-install --target=x86_64-efi --efi-directory="$esp" --boot-directory="$bootdir" \
            --bootloader-id=Bootify --recheck || die "grub-install (EFI) failed"
        # also install to the fallback path, for firmware that ignores NVRAM entries
        runq grub-install --target=x86_64-efi --efi-directory="$esp" --boot-directory="$bootdir" \
            --removable --no-nvram || warn "could not install fallback EFI loader"
    else
        bootdir=$BFY_SMNT
        run grub-install --target=i386-pc --boot-directory="$bootdir" --recheck "$DISK" || die "grub-install (BIOS) failed"
    fi
    g=$bootdir/grub
    {
        cat <<'EOF'
# Bootify multi-boot menu (generated). Edit freely.
insmod part_msdos
insmod part_gpt
insmod fat
insmod ext2
insmod ntfs
insmod chain
insmod loopback
insmod search_fs_uuid
if [ "$grub_platform" = pc ]; then insmod ntldr; fi
if [ "$grub_platform" = efi ]; then insmod efi_gop; insmod efi_uga; fi
insmod all_video
set timeout=10
load_env
if [ -n "$saved_entry" ]; then set default="$saved_entry"; fi
function savedefault {
  if [ -z "$boot_once" ]; then saved_entry="$chosen"; save_env saved_entry; fi
}
EOF
        grub_entries
        cat <<'EOF'
if [ "$grub_platform" = efi ]; then
  menuentry "UEFI firmware settings" { fwsetup }
fi
menuentry "Reboot" { reboot }
menuentry "Power off" { halt }
EOF
    } >"$g/grub.cfg"
    grub-editenv "$g/grubenv" create
    log "final grub.cfg:"; cat "$g/grub.cfg" >>"$BFY_LOG"

    # completion marker: the Bootify media will boot the installed system instead
    # of offering to install again (see builder/grub.cfg and bootify-run)
    date -u +%FT%TZ >"$bootdir/bootify-complete-$BFY_ID"

    # keep a copy of the installation log next to the boot menu
    mkdir -p "$bootdir/bootify-logs"
    save_log
    cp "$BFY_SMNT/bootify-state/$BFY_ID/bootify.log" "$bootdir/bootify-logs/" 2>/dev/null
    cp "$BFY_SMNT"/bootify-winpe.log "$bootdir/bootify-logs/" 2>/dev/null

    if [ "$FW" = uefi ]; then
        local num order
        num=$(efibootmgr | sed -n 's/^Boot\([0-9A-Fa-f]\{4\}\)\*\{0,1\} Bootify.*/\1/p' | head -n1)
        order=$(efibootmgr | sed -n 's/^BootOrder: //p')
        [ -n "$num" ] && runq efibootmgr -o "$(printf '%s\n' "$num" $(tr ',' ' ' <<<"$order") | awk '!s[$0]++' | paste -sd, -)"
        sync; umount "$esp"
    fi

    # Remove temporary partitions. BIOS: CIDATA stays as the shared boot partition.
    say "Cleaning up temporary installation data"
    local f
    for f in sources efi bootmgr.efi user-data meta-data bootify-winpe.cmd bootify-winpe.done bootify-winpe.log bootify-state; do
        rm -rf "${BFY_SMNT:?}/$f"
    done
    rm -f "$BFY_SMNT"/bootify-ks-*.cfg
    sync
    local keep_stage=0 i
    for i in "${!E_NAME[@]}"; do [ "${E_TYPE[$i]}" = manual ] && keep_stage=1; done
    umount "$BFY_SMNT"
    if [ "$FW" = uefi ]; then
        runq sfdisk --delete "$DISK" "$PN_CIDATA"
    else
        runq fatlabel "$(pdev "$PN_CIDATA")" BFY_BOOT
        # BIOS Windows treats the ACTIVE partition as the system partition and opens
        # its BCD store there during first-boot setup (spbcd.dll). With XP in the plan
        # the XP partition was active (XP setup needs it), but WinPE put bootmgr + BCD
        # on this partition, so Vista/7 setup failed with "Windows could not complete
        # the installation". Make this partition the only active one. XP is unaffected:
        # GRUB starts its NTLDR directly.
        runq sfdisk --activate "$DISK" "$PN_CIDATA" || warn "could not mark partition $PN_CIDATA active"
    fi
    if [ -n "$PN_STAGE" ] && [ "$keep_stage" = 0 ]; then
        runq sfdisk --delete "$DISK" "$PN_STAGE"
    fi
    runq blockdev --rereadpt "$DISK"
    sync

    say "All done!"
    info "Installed:"
    for i in "${!E_NAME[@]}"; do info "  - ${E_WIMNAME[$i]:-${E_LABEL[$i]}}  (partition ${E_PART[$i]})"; done
    info ""
    info "Remove the Bootify media. Windows editions finish their first-boot setup"
    info "(OOBE) automatically the first time you select them in the menu."
    printf '\nPress Enter to reboot (or type "shell"): ' >&2
    local a; read -r a
    [ "$a" = shell ] && bash -l
    sync; reboot -f
}
