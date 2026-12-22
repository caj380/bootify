# shellcheck shell=bash
# Bootify orchestrator - writes CIDATA:/bootify-state/<id>/next.cfg.
#
# The GRUB on the Bootify media searches every disk for that file and sources it
# on every boot, so the machine automatically continues with the current step
# (a Windows setup phase, an OS installer, or back to the orchestrator once the
# step's completion marker shows up).

nextcfg_write() {
    local step=$1 kind=${1%%:*} i=${1#*:}
    local f="$BFY_SMNT/bootify-state/$BFY_ID/next.cfg"
    local extra; extra=$(tr ' ' '\n' </proc/cmdline | grep -E '^(console|earlyprintk)=' | paste -sd' ' -)
    local cid_uuid stg_uuid=""
    cid_uuid=$(fs_uuid "$(pdev "$PN_CIDATA")")
    [ -n "$PN_STAGE" ] && stg_uuid=$(fs_uuid "$(pdev "$PN_STAGE")")
    local cont='menuentry "Bootify: step complete - continue installation" { bfy_orch }'
    local orch='menuentry "Bootify: open the installer (orchestrator)" { bfy_orch }'
    local tgt="(\${bfy_disk},\${bfy_pt}${E_PART[$i]:-0})"
    {
        echo "# Bootify step $((STEP_IDX + 1))/${#STEPS[@]}: $step"
        echo "set bfy_pt=$PT"
        echo "set bfy_extra=\"$extra\""
        echo "set timeout=5"
        echo "set default=0"
        case $kind in
        xp) cat <<EOF
set bfy_xp="$tgt"
if [ -f "\${bfy_xp}/bootify-xp.done" ]; then
  $cont
elif [ -f "\${bfy_xp}/ntldr" -a ! -f "\${bfy_xp}/bootify-xp.refilled" ]; then
  menuentry "Bootify: ${E_LABEL[$i]} - prepare GUI setup" { bfy_orch }
elif [ -f "\${bfy_xp}/ntldr" ]; then
  menuentry "Bootify: ${E_LABEL[$i]} - continue setup (GUI phase)" { set root="\${bfy_xp}"; bfy_swap; ntldr /ntldr }
  $orch
else
  menuentry "Bootify: ${E_LABEL[$i]} - text-mode setup" { set root="\${bfy_xp}"; bfy_swap; ntldr /setupldr.bin }
  $orch
fi
EOF
        ;;
        winpe) cat <<EOF
search --no-floppy --fs-uuid --set=bfy_wp $cid_uuid
if [ -f "(\${bfy_wp})/bootify-winpe.done" ]; then
  $cont
else
  menuentry "Bootify: configure Windows boot (WinPE)" {
    if [ "\$grub_platform" = efi ]; then chainloader "(\${bfy_wp})/efi/boot/bootx64.efi"; else set root="\${bfy_wp}"; ntldr /bootmgr; fi
  }
  $orch
fi
EOF
        ;;
        ubuntu|anaconda)
            local m kern initrd args
            m=$(iso_mount "$i") || die "Cannot mount ${E_ISO[$i]}"
            if [ "$kind" = ubuntu ]; then
                kern=$(cd "$m" && ls casper/vmlinuz* 2>/dev/null | grep -v hwe | head -n1)
                initrd=$(cd "$m" && ls casper/initrd* 2>/dev/null | grep -v hwe | head -n1)
                args="iso-scan/filename=${E_STAGED[$i]} autoinstall ds=nocloud ---"
            else
                kern=images/pxeboot/vmlinuz; initrd=images/pxeboot/initrd.img
                args="inst.repo=hd:UUID=${stg_uuid}:${E_STAGED[$i]} inst.ks=hd:UUID=${cid_uuid}:/bootify-ks-${E_NAME[$i]}.cfg inst.text"
            fi
            iso_umount "$i"
            [ -n "$kern" ] && [ -n "$initrd" ] || die "${E_NAME[$i]}: kernel/initrd not found on ISO"
            cat <<EOF
if [ -f "$tgt/bootify-done" ]; then
  $cont
else
  menuentry "Bootify: install ${E_LABEL[$i]}" {
    search --no-floppy --fs-uuid --set=bfy_stg $stg_uuid
    loopback bfyloop "(\${bfy_stg})${E_STAGED[$i]}"
    linux (bfyloop)/$kern $args \${bfy_extra}
    initrd (bfyloop)/$initrd
  }
  $orch
fi
EOF
        ;;
        *) echo "$orch" ;;
        esac
    } >"$f"
    sync
}

nextcfg_clear() { rm -f "$BFY_SMNT/bootify-state/$BFY_ID/next.cfg"; sync; }
