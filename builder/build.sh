#!/bin/bash
# Bootify builder - runs inside an Alpine Linux (x86_64) container.
#   build.sh OUTPUT.iso CONFIG|- ENTRY...
# ENTRY = /in/NN.iso|origname|key=val,key=val
set -euo pipefail

SRC=/bootify
OUT=$1; CONF=$2; shift 2
WORK=/work
TREE=$WORK/tree
ROOT=$WORK/rootfs
ALPINE_PKGS="alpine-baselayout alpine-baselayout-data busybox busybox-binsh musl-utils bash coreutils
 findutils grep sed gawk util-linux e2fsprogs dosfstools ntfs-3g ntfs-3g-progs wimlib 7zip
 grub grub-bios grub-efi efibootmgr debootstrap binutils xz zstd tar openssl kmod pv less nano
 ncurses-terminfo-base linux-lts linux-firmware-none"

msg() { printf '\033[1;32m[bootify]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[bootify] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }
# never exit silently: report the failing command
trap 'rc=$?; printf "\033[1;31m[bootify] ERROR:\033[0m command failed (exit %s, build.sh line %s): %s\n" "$rc" "$LINENO" "$BASH_COMMAND" >&2' ERR

msg "Installing build tools"
apk add --no-cache -q xorriso grub grub-bios grub-efi mtools dosfstools 7zip cpio gzip kmod openssl findutils coreutils grep >/dev/null

# ---------------------------------------------------------------- config
declare -A CFG=([USERNAME]=user [PASSWORD]=bootify [HOSTNAME]=bootify [TIMEZONE]=UTC
                [WIN_TIMEZONE]=UTC [XP_TIMEZONE]=85 [LOCALE]=en_US.UTF-8 [KEYMAP]=us
                [ORG]="" [TARGET_DISK]="" [AUTO_CONFIRM]=no)
if [ "$CONF" != - ]; then
    while IFS= read -r line || [ -n "$line" ]; do
        line=${line%$'\r'}
        [[ $line =~ ^[[:space:]]*(#|$) ]] && continue
        [[ $line =~ ^[[:space:]]*([A-Z_][A-Z0-9_]*)=(.*)$ ]] || die "bad config line: $line"
        k=${BASH_REMATCH[1]}; v=${BASH_REMATCH[2]}
        v=${v#\"}; v=${v%\"}; v=${v#\'}; v=${v%\'}
        [[ -v CFG[$k] ]] || die "unknown config key: $k"
        CFG[$k]=$v
    done <"$CONF"
fi
[[ ${CFG[USERNAME]} =~ ^[a-z_][a-z0-9_-]{0,19}$ ]] || die "USERNAME must be a lowercase Unix-style name (max 20 chars)"
[[ ${CFG[HOSTNAME]} =~ ^[A-Za-z0-9-]{1,15}$ ]] || die "HOSTNAME must be 1-15 letters/digits/dashes"
[[ ${CFG[PASSWORD]} != *[\"\'\ ]* ]] || die "PASSWORD must not contain quotes or spaces (it is embedded in answer files)"
[ "${CFG[PASSWORD]}" = bootify ] && msg "WARNING: using the default password 'bootify' (set PASSWORD in the config file)"

# ---------------------------------------------------------------- detect ISOs
E_NAME=(); E_TYPE=(); E_ISO=(); E_ISOMB=(); E_SIZE=(); E_LABEL=(); E_EDITION=(); E_INDEX=(); E_KEY=()
E_APPS=(); E_DRIVERS=(); E_PKGS=(); E_KALI=()
GRAFTS=()

crlf() { sed 's/$/\r/'; }

# app_args FILE : silent-install switches for a Windows .exe installer
# (FILE.args next to it wins; otherwise detect common installer frameworks)
app_args() {
    local f=$1
    if [ -f "$f.args" ]; then tr -d '\r' <"$f.args" | head -n1; return; fi
    if grep -qaF 'Inno Setup' "$f"; then echo '/VERYSILENT /SUPPRESSMSGBOXES /NORESTART /SP-'
    elif grep -qaF -e 'Nullsoft' -e 'NullsoftInst' "$f"; then echo '/S'
    elif grep -qaF '.wixburn' "$f"; then echo '/quiet /norestart'
    elif grep -qaF 'InstallShield' "$f"; then echo '/s /v"/qn REBOOT=ReallySuppress"'
    else return 1; fi
}

# apps_cmd DIR NAME : writes install-apps.cmd for the installers at the top of DIR
apps_cmd() {
    local dir=$1 name=$2 f b args n=0 total
    total=$(find "$dir" -maxdepth 1 -type f \( -iname '*.msi' -o -iname '*.msp' -o -iname '*.exe' -o -iname '*.cmd' -o -iname '*.bat' -o -iname '*.reg' \) | wc -l)
    [ "$total" -gt 0 ] || die "$name: apps folder has no .msi/.msp/.exe/.cmd/.bat/.reg files at its top level"
    echo '@echo off'
    echo 'rem Bootify: installs the apps in the apps folder (generated at build time)'
    echo 'set D=%~dp0apps'
    echo 'set LOG=%~dp0apps.log'
    echo 'title Bootify: installing applications'
    echo '>> "%LOG%" echo Bootify app installation %DATE% %TIME%'
    while IFS= read -r f; do
        b=$(basename "$f"); n=$((n + 1))
        echo "echo [$n/$total] Installing $b ..."
        case ${b,,} in
            *.msi) echo "start \"\" /wait msiexec /i \"%D%\\$b\" /qn /norestart" ;;
            *.msp) echo "start \"\" /wait msiexec /p \"%D%\\$b\" /qn /norestart" ;;
            *.cmd|*.bat) echo "call \"%D%\\$b\"" ;;
            *.reg) echo "regedit /s \"%D%\\$b\"" ;;
            *.exe)
                if args=$(app_args "$f"); then
                    printf '      %s: %s\n' "$b" "$args" >&2
                else
                    args=""
                    msg "WARNING: $name: no silent switch known for $b - it will run interactively. Put its switches in $b.args to make it silent." >&2
                fi
                echo "start \"\" /wait \"%D%\\$b\" $args" ;;
        esac
        # redirect first: in "echo ... 0>> file" cmd reads the digit as a stream number
        echo ">> \"%LOG%\" echo $b: exit code %ERRORLEVEL%"
    done < <(find "$dir" -maxdepth 1 -type f \( -iname '*.msi' -o -iname '*.msp' -o -iname '*.exe' -o -iname '*.cmd' -o -iname '*.bat' -o -iname '*.reg' \) | LC_ALL=C sort)
    echo '>> "%LOG%" echo Done.'
}

# win_names DIR WHAT : Windows (FAT32 during XP setup, NTFS) can't store these names
win_names() {
    local bad
    bad=$(find "$1" -name '*[:*?"<>|\\]*' 2>/dev/null | head -n 5)
    [ -z "$bad" ] || die "$2 folder has names Windows can't store (: * ? \" < > | \\):
$(sed "s|^$1/|    |" <<<"$bad")"
}

# read_pkgs VALUE : packages= value (inline list or @file) -> space-separated names
read_pkgs() {
    local v=$1 list
    if [[ $v == @* ]]; then list=$(sed 's/#.*//' "${v#@}" | tr -d '\r'); else list=$v; fi
    list=$(tr -s ' \t\n' ' ' <<<"$list" | sed 's/^ //; s/ $//')
    [[ -z $list || $list =~ ^[a-z0-9][a-z0-9+.:=~-]*( [a-z0-9][a-z0-9+.:=~-]*)*$ ]] || die "invalid package list: $list"
    printf '%s' "$list"
}

detect() { # detect ISO -> prints "type|label"
    local iso=$1 list info
    # 7z exits non-zero on harmless ISO quirks, so judge by what it lists instead
    list=$({ 7z l -ba -slt "$iso" 2>/dev/null || true; } | sed -n 's/^Path = //p' | tr '\\' '/')
    info=$(7z e -so "$iso" .disk/info 2>/dev/null | tr -d '\r' | head -n1 || true)
    has() { grep -qiE "$1" <<<"$list"; }
    if has '^sources/install\.(wim|esd|swm)$'; then
        echo "windows-nt6|Windows"
    elif has '^i386/txtsetup\.sif$'; then
        has '^amd64/' && { echo "manual|Windows XP x64 (unsupported)"; return; }
        echo "windows-xp|Windows XP"
    elif has '^images/install\.img$' && has '^images/pxeboot/vmlinuz$'; then
        local ti name ver
        ti=$(7z e -so "$iso" .treeinfo 2>/dev/null || true)
        name=$(awk -F' *= *' '/^\[(general|release)\]/{s=1;next} /^\[/{s=0} s&&$1=="name"{print $2; exit}' <<<"$ti")
        ver=$(awk -F' *= *' '/^\[(general|release)\]/{s=1;next} /^\[/{s=0} s&&$1=="version"{print $2; exit}' <<<"$ti")
        [ -n "$name" ] || name="Fedora/RHEL"
        [[ $name == *"$ver"* ]] || name="$name $ver"
        echo "anaconda|$name"
    elif has '^casper/' && [[ $info == Ubuntu* ]]; then
        local v; v=$(grep -oE '[0-9]{2}\.[0-9]{2}' <<<"$info" | head -n1)
        local maj=${v%%.*}
        if [[ $info == Ubuntu-Server* ]] && [ "${maj:-0}" -ge 20 ]; then echo "ubuntu|Ubuntu Server $v"
        elif [ "${maj:-0}" -ge 24 ]; then echo "ubuntu|Ubuntu $v"
        else echo "manual|${info%% - *}"; fi
    elif [[ $info == Kali* ]] && has '^dists/kali' && has '^pool/main/' && ! has '^live/'; then
        echo "debian|Kali Linux $(grep -oE '[0-9]{4}\.[0-9]+' <<<"$info" | head -n1)"
    elif [[ $info == Debian* ]] && has '^dists/' && has '^pool/main/' && ! has '^live/'; then
        echo "debian|$(sed -E 's/ *-.*//; s/ "[^"]*"//' <<<"$info")"
    else
        echo "manual|${info%% - *}"
    fi
}

# iso_check ISO NAME : catch truncated / incomplete downloads early
iso_check() {
    local iso=$1 orig=$2 have want blocks bs
    have=$(stat -c %s "$iso")
    [ "$(dd if="$iso" bs=1 skip=32769 count=5 2>/dev/null)" = CD001 ] || return 0   # no ISO9660 PVD (UDF-only): skip
    blocks=$(od -An -tu4 -j $((32768 + 80)) -N4 "$iso" | tr -d ' ')
    bs=$(od -An -tu2 -j $((32768 + 128)) -N2 "$iso" | tr -d ' ')
    want=$((blocks * bs))
    if [ "$want" -gt "$have" ]; then
        die "$orig is truncated or incomplete: the file is $((have / 1048576)) MiB but its filesystem says $((want / 1048576)) MiB. Re-download it (and check its SHA-1/SHA-256)."
    fi
}

n=0
for entry in "$@"; do
    IFS='|' read -r path orig opts <<<"$entry"
    [ -f "$path" ] || die "missing $path"
    declare -A o=()
    IFS=',' read -ra kv <<<"$opts"
    for p in "${kv[@]}"; do [ -n "$p" ] && o[${p%%=*}]=${p#*=}; done
    for k in "${!o[@]}"; do case $k in name|type|size|label|edition|index|key|apps|drivers|packages|kali) ;; *) die "$orig: unknown option '$k'" ;; esac; done

    msg "Inspecting $orig"
    iso_check "$path" "$orig"
    det=$(detect "$path") || die "$orig: could not inspect the ISO (is it a valid, complete image?)"
    IFS='|' read -r typ label <<<"$det"
    [ -n "${o[type]:-}" ] && typ=${o[type]}
    case $typ in windows-xp|windows-nt6|ubuntu|anaconda|debian|manual) ;; *) die "$orig: invalid type $typ" ;; esac
    [ -n "${o[label]:-}" ] && label=${o[label]}
    [ -n "$label" ] || label=${orig%.*}
    name=${o[name]:-$(basename "$orig" | sed -E 's/\.[Ii][Ss][Oo]$//' | tr 'A-Z' 'a-z' | tr -cs 'a-z0-9' '-' | sed 's/^-//; s/-$//' | cut -c1-24)}
    [[ $name =~ ^[a-z0-9][a-z0-9-]*$ ]] || die "$orig: invalid name '$name' (use a-z, 0-9, -)"
    for x in "${E_NAME[@]}"; do [ "$x" = "$name" ] && name="$name-$n"; done
    [ "$typ" = manual ] && label="$label"
    printf '      type=%-12s name=%-20s label=%s\n' "$typ" "$name" "$label"

    iso_rel=payloads/$(printf '%02d' "$n")-$name.iso
    E_NAME+=("$name"); E_TYPE+=("$typ"); E_ISO+=("$iso_rel"); E_LABEL+=("$label")
    E_ISOMB+=($(( ($(stat -c %s "$path") + 1048575) / 1048576 )))
    E_SIZE+=("${o[size]:-}"); E_EDITION+=("${o[edition]:-}"); E_INDEX+=("${o[index]:-}"); E_KEY+=("${o[key]:-}")
    GRAFTS+=("/$iso_rel=$path")

    # optional extras: Windows drivers/apps, Linux packages, Kali package set
    ex=extras/$name; apps_rel=""; drv_rel=""; pkgs=""; kali=""
    if [ -n "${o[apps]:-}" ] || [ -n "${o[drivers]:-}" ]; then
        case $typ in windows-xp|windows-nt6) ;; *) die "$orig: apps= and drivers= are for Windows media (use packages= for Linux)" ;; esac
    fi
    if [ -n "${o[apps]:-}" ]; then
        win_names "${o[apps]}" "$orig: apps"
        mkdir -p "$TREE/$ex"
        apps_cmd "${o[apps]}" "$name" | crlf >"$TREE/$ex/install-apps.cmd"
        GRAFTS+=("/$ex/apps=${o[apps]}"); apps_rel=$ex
        printf '      apps: %s installer(s)\n' "$(grep -c '^echo \[' "$TREE/$ex/install-apps.cmd")"
    fi
    if [ -n "${o[drivers]:-}" ]; then
        [ -n "$(find "${o[drivers]}" -type f -iname '*.inf' | head -n1)" ] || die "$orig: drivers folder contains no .inf files"
        win_names "${o[drivers]}" "$orig: drivers"
        GRAFTS+=("/$ex/drivers=${o[drivers]}"); drv_rel=$ex/drivers
        printf '      drivers: %s .inf file(s)\n' "$(find "${o[drivers]}" -type f -iname '*.inf' | wc -l)"
    fi
    if [ -n "${o[packages]:-}" ]; then
        case $typ in ubuntu|debian) ;; *) die "$orig: packages= is supported for Debian, Ubuntu and Kali media" ;; esac
        pkgs=$(read_pkgs "${o[packages]}")
        printf '      packages: %s\n' "$pkgs"
    fi
    if [ -n "${o[kali]:-}" ]; then
        [[ $label == Kali* ]] || die "$orig: kali= only applies to Kali Linux media"
        case ${o[kali]} in default|core|minimal) kali=${o[kali]} ;; *) die "$orig: kali= must be default, core or minimal" ;; esac
    fi
    E_APPS+=("$apps_rel"); E_DRIVERS+=("$drv_rel"); E_PKGS+=("$pkgs"); E_KALI+=("$kali")
    unset o
    n=$((n + 1))
done
xp_count=0; for t in "${E_TYPE[@]}"; do [ "$t" = windows-xp ] && xp_count=$((xp_count + 1)); done
[ "$xp_count" -le 1 ] || die "only one Windows XP entry is supported"

ID=$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')
mkdir -p "$TREE/bootify" "$TREE/boot/bootify" "$TREE/boot/grub"
touch "$TREE/bootify/id-$ID"
{
    echo "# Bootify plan $ID - generated $(date -u +%FT%TZ)"
    for k in "${!CFG[@]}"; do declare "CFG_$k=${CFG[$k]}"; declare -p "CFG_$k"; done
    declare -p E_NAME E_TYPE E_ISO E_ISOMB E_SIZE E_LABEL E_EDITION E_INDEX E_KEY E_APPS E_DRIVERS E_PKGS E_KALI
} | sed -E 's/^declare -(-|a) /declare -g\1 /; s/^declare -g- /declare -g /' >"$TREE/bootify/plan.sh"

# ---------------------------------------------------------------- orchestrator rootfs
msg "Building the installer environment (Alpine rootfs + kernel)"
mkdir -p "$ROOT/etc/apk"
cp -r /etc/apk/keys "$ROOT/etc/apk/"
cp /etc/apk/repositories "$ROOT/etc/apk/"
# shellcheck disable=SC2086
apk add -q --root "$ROOT" --initdb --no-scripts --no-cache $ALPINE_PKGS >/dev/null
chroot "$ROOT" /bin/busybox --install -s 2>/dev/null || true
KVER=$(ls "$ROOT/lib/modules" | head -n1)
cp "$ROOT/boot/vmlinuz-lts" "$TREE/boot/bootify/vmlinuz"
rm -rf "$ROOT/boot/"vmlinuz* "$ROOT/boot/"System.map* "$ROOT/boot/"config*
# drop drivers we never need, to keep the initramfs small
for d in drivers/gpu drivers/net drivers/media drivers/staging drivers/infiniband drivers/iio \
         drivers/isdn drivers/bluetooth drivers/comedi drivers/hwmon drivers/w1 sound net; do
    rm -rf "${ROOT:?}/lib/modules/$KVER/kernel/$d"
done
depmod -b "$ROOT" "$KVER"
rm -rf "$ROOT/var/cache/apk/"* "$ROOT/usr/share/man" "$ROOT/usr/share/doc"

install -m 0755 "$SRC/orchestrator/init" "$ROOT/init"
install -m 0755 "$SRC/orchestrator/bootify-run" "$ROOT/usr/local/bin/bootify-run"
mkdir -p "$ROOT/usr/local/lib/bootify"
install -m 0644 "$SRC"/orchestrator/lib/*.sh "$ROOT/usr/local/lib/bootify/"
printf 'export PS1="bootify:\\w# "\n' >"$ROOT/root/.bashrc"
echo 'root::0:0:root:/root:/bin/bash' >"$ROOT/etc/passwd.new" && grep -v '^root:' "$ROOT/etc/passwd" >>"$ROOT/etc/passwd.new" && mv "$ROOT/etc/passwd.new" "$ROOT/etc/passwd"

msg "Packing initramfs"
(cd "$ROOT" && find . | cpio -o -H newc --quiet | gzip -6) >"$TREE/boot/bootify/initramfs.img"

# ---------------------------------------------------------------- GRUB (BIOS + UEFI)
msg "Building GRUB boot images"
cat >"$WORK/early.cfg" <<EOF
search --no-floppy --set=root --file /bootify/id-$ID
set prefix=(\$root)/boot/grub
EOF
sed "s/@ID@/$ID/g" "$SRC/builder/grub.cfg" >"$TREE/boot/grub/grub.cfg"
mkdir -p "$TREE/boot/grub/i386-pc" "$TREE/boot/grub/x86_64-efi"
cp /usr/lib/grub/i386-pc/*.mod /usr/lib/grub/i386-pc/*.lst "$TREE/boot/grub/i386-pc/"
cp /usr/lib/grub/x86_64-efi/*.mod /usr/lib/grub/x86_64-efi/*.lst "$TREE/boot/grub/x86_64-efi/"
CORE_MODS="part_msdos part_gpt iso9660 fat ext2 search search_fs_file search_fs_uuid normal configfile echo test"
# shellcheck disable=SC2086
grub-mkimage -O i386-pc-eltorito -p /boot/grub -c "$WORK/early.cfg" -o "$TREE/boot/grub/i386-pc/eltorito.img" biosdisk $CORE_MODS
# shellcheck disable=SC2086
grub-mkimage -O x86_64-efi -p /boot/grub -c "$WORK/early.cfg" -o "$WORK/BOOTX64.EFI" $CORE_MODS
rm -f "$WORK/efiboot.img"
mkfs.vfat -C -n BOOTIFYEFI "$WORK/efiboot.img" 8192 >/dev/null
mmd -i "$WORK/efiboot.img" ::/EFI ::/EFI/BOOT
mcopy -i "$WORK/efiboot.img" "$WORK/BOOTX64.EFI" ::/EFI/BOOT/BOOTX64.EFI

# ---------------------------------------------------------------- ISO
msg "Writing $OUT (this can take a while for large payloads)"
cp "$SRC/README.md" "$TREE/README.txt" 2>/dev/null || true
xorriso -as mkisofs -iso-level 3 -r -V BOOTIFY -o "$OUT" \
    -partition_offset 16 --grub2-mbr /usr/lib/grub/i386-pc/boot_hybrid.img \
    -append_partition 2 0xef "$WORK/efiboot.img" -appended_part_as_gpt \
    -c /boot.catalog \
    -b /boot/grub/i386-pc/eltorito.img -no-emul-boot -boot-load-size 4 -boot-info-table --grub2-boot-info \
    -eltorito-alt-boot -e '--interval:appended_partition_2:::' -no-emul-boot \
    -graft-points "$TREE" "${GRAFTS[@]}" 2>&1 | grep -vE '^xorriso : UPDATE' || true
[ -s "$OUT" ] || die "xorriso failed"
msg "Done: $OUT ($(( $(stat -c %s "$OUT") / 1048576 )) MiB, id $ID)"
