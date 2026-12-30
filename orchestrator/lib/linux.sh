# shellcheck shell=bash
# Bootify orchestrator - Linux adapters.
#
#  ubuntu   : Ubuntu Server >= 20.04 / Desktop >= 24.04 (subiquity autoinstall).
#             Booted from the staged ISO via GRUB loopback + iso-scan; the
#             autoinstall config is served by cloud-init NoCloud from the CIDATA
#             partition. Storage config reuses the pre-made partition.
#  anaconda : Fedora / RHEL / Rocky / Alma / CentOS Stream DVD or netinst ISOs
#             (kickstart, inst.repo=hd:...iso).
#  debian   : Debian netinst/DVD: installed directly from the orchestrator with
#             debootstrap using the ISO's package pool (no reboot needed).

password_hash() { openssl passwd -6 "$CFG_PASSWORD"; }

linux_done() {
    local t=/media/lchk r=1
    mkdir -p "$t"
    mount -o ro "$(pdev "${E_PART[$1]}")" "$t" 2>/dev/null || return 1
    [ -e "$t/bootify-done" ] && r=0
    umount "$t"; return $r
}

# yaml_part ID NUMBER FLAG [extra]  - a preserved partition entry for curtin
yaml_part() {
    local dev; dev=$(pdev "$2")
    local ss; ss=$(blockdev --getss "$DISK")
    local start size; start=$(sfd_field "$dev" start); size=$(sfd_field "$dev" size)
    printf '      - {type: partition, id: %s, device: bfy-disk, number: %s, offset: %s, size: %s, flag: %s, preserve: true%s}\n' \
        "$1" "$2" $(( start * ss )) $(( size * ss )) "$3" "${4:-}"
}

ubuntu_prepare() {
    local i=$1 c=$BFY_SMNT hash rootpu
    hash=$(password_hash)
    rootpu=$(part_uuid "$(pdev "${E_PART[$i]}")")
    rm -f "$c/user-data" "$c/meta-data"
    printf 'instance-id: bootify-%s-%s\nlocal-hostname: %s\n' "$BFY_ID" "${E_NAME[$i]}" "$(hostname_for "$i")" >"$c/meta-data"
    {
        cat <<EOF
#cloud-config
autoinstall:
  version: 1
  interactive-sections: []
  refresh-installer: {update: false}
  locale: ${CFG_LOCALE:-en_US.UTF-8}
  keyboard: {layout: ${CFG_KEYMAP:-us}}
  timezone: ${CFG_TIMEZONE:-UTC}
  identity: {hostname: $(hostname_for "$i"), realname: '${CFG_USERNAME}', username: '${CFG_USERNAME}', password: '${hash}'}
  ssh: {install-server: false}
  apt: {fallback: offline-install}
  early-commands:
    - |
      n=\$(lsblk -rno NAME,PARTUUID | awk -v u="${rootpu}" 'tolower(\$2)==tolower(u) {print \$1; exit}')
      d=\$(lsblk -rno PKNAME "/dev/\$n" | head -n1)
      sed -i "s#__BOOTIFY_DISK__#/dev/\$d#g" /autoinstall.yaml
      efibootmgr 2>/dev/null | sed -n 's/^BootOrder: //p' > /run/bfy-bootorder || true
  storage:
    swap: {size: 0}
    config:
EOF
        if [ "$FW" = uefi ]; then
            echo "      - {type: disk, id: bfy-disk, path: __BOOTIFY_DISK__, ptable: gpt, preserve: true}"
            yaml_part bfy-esp "$PN_ESP" boot ", grub_device: true"
            echo "      - {type: format, id: bfy-esp-fmt, volume: bfy-esp, fstype: fat32, preserve: true}"
            echo "      - {type: mount, id: bfy-esp-mnt, device: bfy-esp-fmt, path: /boot/efi}"
            yaml_part bfy-root "${E_PART[$i]}" linux
        else
            echo "      - {type: disk, id: bfy-disk, path: __BOOTIFY_DISK__, ptable: msdos, preserve: true, grub_device: true}"
            yaml_part bfy-ext "$PN_EXT" extended
            yaml_part bfy-root "${E_PART[$i]}" logical
        fi
        cat <<EOF
      - {type: format, id: bfy-root-fmt, volume: bfy-root, fstype: ext4, preserve: false}
      - {type: mount, id: bfy-root-mnt, device: bfy-root-fmt, path: /}
  late-commands:
    - curtin in-target --target=/target -- sh -c "printf '%s\\n' 'grub-pc grub-pc/install_devices multiselect' 'grub-pc grub-pc/install_devices_empty boolean true' | debconf-set-selections" || true
    - sh -c '[ -s /run/bfy-bootorder ] && efibootmgr -o "\$(cat /run/bfy-bootorder)" || true'
$( if [ -n "${E_PKGS[$i]}" ]; then
     d=$(mktemp -d)
     pkg_firstboot_files "$d" "${E_PKGS[$i]}"
     echo "    - sh -c 'echo $(tar -czf - -C "$d" etc usr | base64 -w0) | base64 -d | tar -xzf - -C /target'"
     rm -rf "$d"
   fi )
    - touch /target/bootify-done
  shutdown: reboot
EOF
    } >"$c/user-data"
    sync
}

anaconda_prepare() {
    local i=$1 hash rootpu esppu=""
    hash=$(password_hash)
    rootpu=$(part_uuid "$(pdev "${E_PART[$i]}")")
    [ "$FW" = uefi ] && esppu=$(part_uuid "$(pdev "$PN_ESP")")
    cat >"$BFY_SMNT/bootify-ks-${E_NAME[$i]}.cfg" <<EOF
# Bootify generated kickstart for ${E_LABEL[$i]}
text
lang ${CFG_LOCALE:-en_US.UTF-8}
keyboard --vckeymap=${CFG_KEYMAP:-us} --xlayouts=${CFG_KEYMAP:-us}
timezone ${CFG_TIMEZONE:-UTC} --utc
network --bootproto=dhcp --hostname=$(hostname_for "$i") --activate
rootpw --lock
user --name=${CFG_USERNAME} --groups=wheel --iscrypted --password=${hash}
firstboot --disable

%pre --log=/tmp/bfy-pre.log
pname() { lsblk -rno NAME,PARTUUID | awk -v u="\$1" 'tolower(\$2)==tolower(u) {print \$1; exit}'; }
efibootmgr 2>/dev/null | sed -n 's/^BootOrder: //p' > /tmp/bfy-bootorder || true
{
  echo "part / --onpart=\$(pname ${rootpu}) --fstype=ext4"
$( if [ "$FW" = uefi ]; then
     echo "  echo \"part /boot/efi --onpart=\$(pname ${esppu}) --fstype=efi --noformat\""
     echo "  echo \"bootloader --leavebootorder\""
   else
     echo "  echo \"bootloader --location=partition\""
   fi )
} > /tmp/bfy-part.ks
%end

%include /tmp/bfy-part.ks
reboot

%post --nochroot
[ -s /tmp/bfy-bootorder ] && efibootmgr -o "\$(cat /tmp/bfy-bootorder)" || true
%end

%post
touch /bootify-done
%end
EOF
    sync
}

# ---- extra packages (packages=...) ----------------------------------------------
# pkg_firstboot_files ROOT "PKGS" : adds a first-boot service to the system at ROOT
# that installs PKGS from the distribution's online repositories. It waits for the
# network and retries on every boot until the repositories are reachable.
pkg_firstboot_files() {
    local r=$1 pkgs=$2
    mkdir -p "$r/usr/local/sbin" "$r/etc/systemd/system/multi-user.target.wants" "$r/etc/bootify"
    # shellcheck disable=SC2086
    printf '%s\n' $pkgs >"$r/etc/bootify/packages"
    cat >"$r/usr/local/sbin/bootify-packages" <<'EOF'
#!/bin/sh
# Bootify: installs the packages in /etc/bootify/packages (the packages= build option)
# that could not be installed from the installation media.
LIST=/etc/bootify/packages
[ -s "$LIST" ] || exit 0
exec >>/var/log/bootify-packages.log 2>&1
echo "=== $(date)"
export DEBIAN_FRONTEND=noninteractive
APT="apt-get -y -o DPkg::Lock::Timeout=600"
n=0
until $APT update; do
  n=$((n + 1))
  if [ $n -ge 30 ]; then echo "repositories not reachable - will retry at next boot"; exit 1; fi
  sleep 20
done
pkgs=$(cat "$LIST")
if ! $APT install $pkgs; then
  failed=""
  for p in $pkgs; do $APT install "$p" || failed="$failed $p"; done
  [ -z "$failed" ] || echo "could not install:$failed"
fi
rm -f "$LIST"
systemctl disable bootify-packages.service
echo "done"
EOF
    chmod 755 "$r/usr/local/sbin/bootify-packages"
    cat >"$r/etc/systemd/system/bootify-packages.service" <<'EOF'
[Unit]
Description=Bootify: install requested packages
Wants=network-online.target
After=network-online.target
ConditionPathExists=/etc/bootify/packages

[Service]
Type=oneshot
ExecStart=/usr/local/sbin/bootify-packages
TimeoutStartSec=0

[Install]
WantedBy=multi-user.target
EOF
    ln -sf /etc/systemd/system/bootify-packages.service \
        "$r/etc/systemd/system/multi-user.target.wants/bootify-packages.service"
}

# ---- Debian via debootstrap ---------------------------------------------------
debian_install() {
    local i=$1 m t=/media/target dev code arch karch hash
    say "Installing ${E_LABEL[$i]} with debootstrap"
    m=$(iso_mount "$i") || die "Cannot mount ${E_ISO[$i]}"
    for code in "$m"/dists/*; do [ -d "$code" ] && [ ! -L "$code" ] && break; done
    code=$(basename "$code")
    arch=$(find "$m/dists/$code/main" -maxdepth 1 -name 'binary-*' ! -name binary-all | head -n1 | sed 's/.*binary-//')
    [ -n "$code" ] && [ -n "$arch" ] || die "Could not determine Debian release/arch from ISO"
    case $arch in amd64) karch=amd64 ;; i386) karch=686 ;; arm64) karch=arm64 ;; *) karch=$arch ;; esac
    info "release: $code, architecture: $arch"

    dev=$(pdev "${E_PART[$i]}")
    runq mkfs.ext4 -q -F -L "$(cut -c1-16 <<<"${E_NAME[$i]}")" "$dev" || die "mkfs failed"
    mkdir -p "$t"; mount "$dev" "$t" || die "cannot mount $dev"

    local script=/usr/share/debootstrap/scripts/$code
    [ -e "$script" ] || script=/usr/share/debootstrap/scripts/sid
    # Newer releases (13+) expect the usr-is-merged marker package, which netinst ISOs lack.
    local dbx=()
    [ -n "$(find "$m/pool" -name 'usr-is-merged_*' 2>/dev/null | head -n1)" ] || dbx=(--exclude=usr-is-merged)
    run debootstrap --no-check-gpg "${dbx[@]}" --arch="$arch" "$code" "$t" "file://$m" "$script" ||
        { warn "default variant failed, retrying with minbase"; rm -rf "${t:?}"/*;
          run debootstrap --no-check-gpg "${dbx[@]}" --variant=minbase --arch="$arch" "$code" "$t" "file://$m" "$script"; } ||
        die "debootstrap failed"

    mkdir -p "$t/media/cdrom"
    mount --bind "$m" "$t/media/cdrom"
    mount -t proc proc "$t/proc"; mount -t sysfs sys "$t/sys"; mount --bind /dev "$t/dev"; mount --bind /dev/pts "$t/dev/pts"
    local comps="main"
    for c in contrib non-free non-free-firmware; do [ -d "$m/dists/$code/$c" ] && comps="$comps $c"; done
    echo "deb [trusted=yes] file:///media/cdrom $code $comps" >"$t/etc/apt/sources.list"
    hash=$(password_hash)
    local uuid; uuid=$(fs_uuid "$dev")
    echo "UUID=$uuid / ext4 errors=remount-ro 0 1" >"$t/etc/fstab"
    echo "$(hostname_for "$i")" >"$t/etc/hostname"
    printf '127.0.0.1 localhost\n127.0.1.1 %s\n' "$(hostname_for "$i")" >"$t/etc/hosts"
    mkdir -p "$t/etc/systemd/network"
    printf '[Match]\nName=en* eth*\n\n[Network]\nDHCP=yes\n' >"$t/etc/systemd/network/80-bootify-dhcp.network"

    # Kali: install what Kali's own installer installs by default (tools + Xfce), from the ISO
    local kali=0 extra=""
    [[ $code == kali* ]] && kali=1
    if [ "$kali" = 1 ]; then
        local want
        case ${E_KALI[$i]:-default} in
            core) want="kali-linux-core kali-desktop-xfce" ;;
            minimal) want="kali-linux-core" ;;
            *) want="kali-linux-default kali-desktop-xfce" ;;
        esac
        info "Kali package set: ${E_KALI[$i]:-default}"
        local p; for p in $want; do
            [ -n "$(find "$m/pool" -name "${p}_*.deb" 2>/dev/null | head -n1)" ] && extra="$extra $p"
        done
        info "Kali packages: ${extra:-none found on the ISO} (this takes a while)"
    fi

    cat >"$t/tmp/bootify-setup.sh" <<EOF
#!/bin/sh
set -x
export DEBIAN_FRONTEND=noninteractive LANG=C.UTF-8
apt-get update
apt-get install -y linux-image-$karch || apt-get install -y linux-image-generic || exit 1
for p in sudo locales systemd-resolved; do apt-get install -y \$p || true; done
id '${CFG_USERNAME}' >/dev/null 2>&1 || useradd -m -s /bin/bash '${CFG_USERNAME}'
usermod -p '${hash}' '${CFG_USERNAME}'
getent group sudo >/dev/null && usermod -aG sudo '${CFG_USERNAME}'
if [ -n "${extra}" ]; then
  apt-get install -y ${extra} || apt-get install -y kali-linux-core || true
fi
if [ -n "${E_PKGS[$i]}" ]; then
  # packages= : install what the ISO has now; the rest goes to the first-boot service
  avail=""; miss=""
  for p in ${E_PKGS[$i]}; do
    if apt-cache show "\$p" >/dev/null 2>&1; then avail="\$avail \$p"; else miss="\$miss \$p"; fi
  done
  if [ -n "\$avail" ] && ! apt-get install -y \$avail; then miss="\$miss \$avail"; fi
  printf '%s\\n' \$miss > /tmp/bootify-missing
fi
if [ -x /usr/sbin/NetworkManager ]; then
  # a desktop with NetworkManager manages networking (and DNS) itself
  rm -f /etc/systemd/network/80-bootify-dhcp.network
elif [ -e /lib/systemd/systemd-resolved ] || [ -e /usr/lib/systemd/systemd-resolved ]; then
  systemctl enable systemd-networkd systemd-resolved 2>/dev/null
else
  systemctl enable systemd-networkd 2>/dev/null
  # no resolved on this media: static fallback DNS until the user installs it
  rm -f /etc/resolv.conf; printf 'nameserver 9.9.9.9\\nnameserver 1.1.1.1\\n' > /etc/resolv.conf
fi
ln -sf /usr/share/zoneinfo/${CFG_TIMEZONE:-UTC} /etc/localtime
if [ -f /etc/locale.gen ]; then sed -i 's/^# *\\(${CFG_LOCALE:-en_US.UTF-8}\\)/\\1/' /etc/locale.gen; locale-gen || true; fi
exit 0
EOF
    chroot_setup "$t"
    # the chroot's apt output goes to the log; show a heartbeat so long installs don't look hung
    ( while sleep 30; do
        printf '\r    %s packages installed so far...' "$(chroot "$t" dpkg-query -W -f='.\n' 2>/dev/null | wc -l)" >&2
      done ) &
    local hb=$!
    chroot "$t" /bin/sh /tmp/bootify-setup.sh >>"$BFY_LOG" 2>&1 || { kill $hb 2>/dev/null; echo >&2; chroot_cleanup "$t"; umount_target "$t"; die "Debian chroot configuration failed (see log)"; }
    kill $hb 2>/dev/null; wait $hb 2>/dev/null; echo >&2
    chroot_cleanup "$t"
    rm -f "$t/tmp/bootify-setup.sh"
    local miss; miss=$(tr '\n' ' ' <"$t/tmp/bootify-missing" 2>/dev/null | sed 's/^ *//; s/ *$//')
    if [ -n "$miss" ]; then
        info "not on the ISO, installed at first boot (needs network): $miss"
        pkg_firstboot_files "$t" "$miss"
    fi
    rm -f "$t/tmp/bootify-missing"
    if [ "$kali" = 1 ]; then
        echo "deb http://http.kali.org/kali $code $comps" >"$t/etc/apt/sources.list"
    else
    cat >"$t/etc/apt/sources.list" <<EOF
deb http://deb.debian.org/debian $code $comps
deb http://deb.debian.org/debian $code-updates $comps
deb http://security.debian.org/debian-security $code-security $comps
EOF
    fi
    touch "$t/bootify-done"
    umount_target "$t"
    iso_umount "$i"
}

# chroot_setup ROOT : keep package scripts from starting services inside the target
# (they can hang the install), and add temporary swap on low-memory machines, where
# a large apt run from the RAM-based installer can otherwise stall or be OOM-killed.
chroot_setup() {
    local t=$1 mem
    printf '#!/bin/sh\n# Bootify: no service starts during installation\nexit 101\n' >"$t/usr/sbin/policy-rc.d"
    chmod 755 "$t/usr/sbin/policy-rc.d"
    mem=$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo)
    if [ "${mem:-0}" -lt 4096 ]; then
        info "low memory (${mem} MiB): adding 2 GiB of temporary swap"
        if { fallocate -l 2G "$t/bootify.swap" 2>/dev/null || dd if=/dev/zero of="$t/bootify.swap" bs=1M count=2048 2>/dev/null; } &&
            chmod 600 "$t/bootify.swap" && mkswap "$t/bootify.swap" >/dev/null && swapon "$t/bootify.swap"; then :
        else warn "could not add swap"; rm -f "$t/bootify.swap"; fi
    fi
}
chroot_cleanup() {
    local t=$1
    rm -f "$t/usr/sbin/policy-rc.d"
    if [ -f "$t/bootify.swap" ]; then swapoff "$t/bootify.swap" 2>/dev/null; rm -f "$t/bootify.swap"; fi
}

umount_target() {
    local t=$1
    umount "$t/dev/pts" "$t/dev" "$t/sys" "$t/proc" "$t/media/cdrom" 2>/dev/null
    sync; umount "$t" 2>/dev/null
}
