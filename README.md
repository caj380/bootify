<p align="left">
  <img src="bootify-logo-simple-transparent.png" alt="Bootify logo" width="160">
</p>

# Bootify

Combine several OS installation ISOs into **one** installer ISO. Boot it once
and it installs every OS onto a single disk, one after another and unattended,
leaving a multi-boot machine with a GRUB menu.

```
./bootify.sh -o multi.iso -c bootify.conf \
    winxp.iso:key=XXXXX-XXXXX-XXXXX-XXXXX-XXXXX,size=20G \
    win7.iso:edition=Ultimate,size=50G \
    Win10_22H2_English_x64.iso:edition=Pro \
    ubuntu-24.04.1-live-server-amd64.iso \
    Fedora-Server-dvd-x86_64-41.iso \
    debian-13.8.0-amd64-netinst.iso:size=30G
```

Write `multi.iso` to a USB stick in **raw / dd mode** (`dd`, balenaEtcher, Rufus
"DD image" mode). Ventoy and similar "ISO-file" loaders are not supported. Boot the
target machine from it and leave the stick plugged in until it says *All done*.

## Requirements

* Build machine: macOS or Linux with Docker or Podman. On Apple Silicon the
  x86_64 build container runs under emulation, which is slower but works.
* Target machine: x86_64 with at least 2 GB RAM. The USB stick must stay first
  in the boot order for the whole installation, because the machine reboots
  several times.
* Output ISO size ≈ sum of all input ISOs + ~100 MB. Files over 4 GB are fine,
  but the result usually only fits on a USB stick, not a DVD.

## Supported media

| Type (auto-detected) | Examples | How it is installed |
|---|---|---|
| `windows-xp` | XP Home/Pro 32-bit (also 2000/2003-style `I386` media), including nLite / DriverPacks / hotfix-integrated ISOs | `I386` is laid out on the FAT32 target partition like `WINNT.EXE` does, then text-mode and GUI setup run unattended (`WINNT.SIF`) and the disk is converted to NTFS. A customised ISO's own `WINNT.SIF`, `$OEM$` and `\OEM` (DriverPacks) are kept; Bootify's settings are merged on top. |
| `windows-nt6` | Vista, 7, 8.x, 10, 11 (`sources/install.wim/esd/swm`) | The chosen edition is applied straight to an NTFS partition with wimlib, plus a generated `unattend.xml`. One WinPE pass (the newest `boot.wim`) runs `bcdboot` for all of them. OOBE finishes unattended on each Windows' first boot. Windows 11 TPM/Secure Boot checks don't apply because Setup isn't used. |
| `ubuntu` | Ubuntu Server ≥ 20.04, Ubuntu Desktop ≥ 24.04 | Subiquity **autoinstall**, booted from the staged ISO, installing into the pre-made partition. |
| `anaconda` | Fedora Server/Everything DVD or netinst, RHEL, Rocky, Alma, CentOS Stream | **Kickstart** (`inst.repo=hd:…iso`). Fedora *Live* ISOs can't be automated, so they are treated as `manual`. |
| `debian` | Debian netinst / DVD (not live), Kali Linux installer ISOs | `debootstrap` from the ISO's package pool, run directly by the installer: base system, kernel, user, DHCP networking. No reboot needed. Kali also gets `kali-linux-default` + `kali-desktop-xfce` from the ISO (what Kali's own installer picks by default; `kali=core` or `kali=minimal` installs less). |
| `manual` | anything else (Arch, Mint, openSUSE, Kubuntu…) | Gets its own empty partition and a GRUB entry that boots the ISO (via `loopback.cfg`), so you can install it by hand into that partition afterwards. |

Detection can be overridden per ISO with `type=…`.

## How it works

```
 build (bootify.sh, in Docker)               target machine
 ─────────────────────────────               ───────────────────────────────────────────────
 detect ISO types                            USB GRUB ──► Bootify orchestrator (Alpine initramfs)
 Alpine rootfs + kernel ─► initramfs           1. analyse ISOs, ask for disk, partition, format
 GRUB BIOS + UEFI images                       2. XP: lay out $WIN_NT$.~LS/~BT, reboot ─► XP setup
 plan.sh (config + OS list)                    3. Windows 7/10/11: wimapply + unattend.xml
 payload ISOs grafted into one hybrid ISO      4. Debian: debootstrap
                                               5. reboot ─► WinPE: bcdboot for every Windows
                                               6. reboot ─► Ubuntu autoinstall / Anaconda kickstart
                                               7. install final GRUB menu, delete temp partitions
```

Progress is stored on a small FAT32 partition labelled `CIDATA` on the target
disk. On every boot, the USB's GRUB looks for `bootify-state/<id>/next.cfg` there
and continues the current step automatically. That step can be XP setup, WinPE,
an OS installer, or back to the orchestrator once the step's completion marker
appears. Interrupting is safe: boot the USB again and choose *start / continue*.

### Disk layout

**BIOS / MBR** (required when XP is included; chosen automatically when the USB
is booted in Legacy/CSM mode):

```
p1  WinXP (FAT32 → NTFS, active)          only if XP is in the plan
p2  BFY_BOOT (FAT32)   Bootify GRUB + shared Windows Boot Manager (bootmgr/BCD)
p3  extended
 p5…  Windows Vista+/7/8/10/11 (NTFS), then Linux (ext4) / manual partitions
 pN   BFY_STAGE (ext4) Linux ISOs during install, deleted at the end
```

**UEFI / GPT**:

```
ESP (512 MB) · MSR · CIDATA (temporary) · Windows… · Linux… · BFY_STAGE (temporary)
```

Partitions without an explicit `size=` share whatever space is left over.
Default sizes: XP 20 GB, Vista/7 40 GB, 8+ 64 GB, Linux 32 GB.

## Configuration

Copy `bootify.conf.example` to `bootify.conf`. The same user name and password
are created on every OS as administrator / sudo / wheel. **These values,
including the password, are stored in plain text on the ISO**, because Windows
answer files need them. Change the password after installing.

`TARGET_DISK=/dev/sda` together with `AUTO_CONFIRM=yes` makes the installer fully
hands-off. It will wipe that disk without asking, so be careful.

## Drivers, applications and packages

Per-ISO options add your own drivers, programs and packages to each OS:

```sh
./bootify.sh -o multi.iso -c bootify.conf \
    win7.iso:edition=Ultimate,drivers=/path/to/win7-drivers,apps=/path/to/win7-apps \
    winxp.iso:key=XXXXX-XXXXX-XXXXX-XXXXX-XXXXX,drivers=/path/to/xp-drivers,apps=/path/to/xp-apps \
    'debian-netinst.iso:packages=vim git htop' \
    kali-installer.iso:packages=/path/to/kali-packages.txt,kali=core
```

**`drivers=DIR`** (Windows): a folder of drivers in `.inf` form. Subfolders are
fine, so you can drop in extracted driver packages as they are. Drivers that only
come as a `setup.exe` belong in `apps=` instead.

* *Vista–11:* the WinPE stage adds them to the installed image with
  `dism /Add-Driver /Recurse` before Windows starts for the first time, so
  storage and network drivers work right away. They must match the Windows
  version and architecture (64-bit Windows also needs signed drivers). Results
  are in `bootify-winpe.log`.
* *XP:* the folder is copied to `C:\Bootify\drivers` and added to
  `OemPnPDriversPath`, so GUI setup installs matching drivers, including ones
  for devices XP has no driver for. Paths from the ISO's own `WINNT.SIF`
  (DriverPacks, nLite) are kept. *Text-mode* storage (SATA/AHCI/RAID) drivers
  are not slipstreamed: use an ISO with them integrated, or IDE mode.

**`apps=DIR`** (Windows): installers that run once, at the first logon of the
configured user, in file-name order (prefix names with `01-`, `02-`… to choose
the order). Only files at the top of the folder are run. Subfolders are copied
along, for installers that need their files. Progress and exit codes are written
to `C:\Bootify\apps.log`.

| File | Runs as |
|---|---|
| `.msi` / `.msp` | `msiexec /i` (or `/p`) `… /qn /norestart` |
| `.exe` | with the switches in `NAME.exe.args` if that file exists. Otherwise Bootify detects the installer type at build time: Inno Setup (`/VERYSILENT …`), NSIS (`/S`), WiX bundles (`/quiet /norestart`), InstallShield (`/s /v"/qn"`). If the type is unknown, the build prints a warning and the installer runs with its normal window. |
| `.cmd` / `.bat` | `call` |
| `.reg` | `regedit /s` |

**`packages=LIST`** (Debian, Kali, Ubuntu): package names separated by spaces
(quote the whole argument), or the path to a text file with one package per line
(`#` comments allowed).

* *Debian/Kali:* whatever is on the ISO is installed during installation.
* *The rest, and everything for Ubuntu:* installed on first boot from the
  distribution's online repositories by `bootify-packages.service`. The service
  waits for the network and retries at every boot until it succeeds. Its log is
  `/var/log/bootify-packages.log`.

**`kali=default|core|minimal`** (Kali):

* `default`: the standard tool set plus the Xfce desktop, like Kali's own
  installer. It is large: plan on an hour or more on old hardware.
* `core`: Xfce without the tool set.
* `minimal`: command line only.

On machines with under 4 GB of RAM the installer adds temporary swap during the
Debian/Kali package installation.

## Known limitations / caveats

* **Windows XP** needs Legacy BIOS boot and, on most SATA machines, the
  controller set to **IDE/Compatibility** mode (XP has no AHCI driver; otherwise
  text-mode setup stops with STOP 0x7B), unless the ISO has SATA drivers integrated.
  The product key must match the media's license channel (Retail / OEM / Volume
  License; the build log in the installer says which). A wrong key, or no key on
  media that doesn't carry its own, makes setup pause on the product key page.
  Leave `key=` out to use the key in a customised ISO's own `WINNT.SIF`. XP x64 is
  not supported.
* **UEFI**: Secure Boot must be **off** (the Bootify GRUB is unsigned). 32-bit
  Windows and Vista can only be installed in BIOS mode.
* Windows 7 on UEFI usually needs CSM/legacy video support, which is a Windows 7 limitation.
* Windows editions finish their own OOBE on first boot. Each auto-logs-on once
  as the configured user. Activation is up to you.
* Fast Startup/hibernation is disabled on Windows 8+ because it corrupts shared
  disks in multi-boot setups.
* The Ubuntu and Anaconda adapters depend on those installers honouring
  pre-existing partitions. They are written against current releases (Ubuntu
  24.04, Fedora 41, RHEL 9) but not exercised in CI. If one fails, its step
  offers **retry / skip / shell**, and you can install that OS manually into its
  partition later.
* One XP entry per plan. Multiple NT6 Windows, Linux distros and manual entries are fine.

## Files

```
bootify.sh                 host entry point (runs the builder in Docker/Podman)
bootify.conf.example       configuration template
builder/build.sh           detects ISOs, builds initramfs + GRUB, writes the hybrid ISO
builder/grub.cfg           boot menu on the Bootify media
orchestrator/init          initramfs /init
orchestrator/bootify-run   state machine (resume logic)
orchestrator/lib/*.sh      prepare / windows / linux / nextcfg / finalize
```

Want to fix something or add support for more media? See
[CONTRIBUTING.md](CONTRIBUTING.md) for the build, test and PR workflow.

## Troubleshooting

* Pick *rescue shell* in the USB menu for a root shell with all the tools
  (`sfdisk`, `wimlib`, `ntfs-3g`, `debootstrap`, `grub-install`…).
* Logs: `/tmp/bootify.log` while running, `CIDATA:/bootify-state/<id>/bootify.log`
  during the install, and `bootify-logs/` next to the final GRUB afterwards. The
  WinPE stage logs to `bootify-winpe.log`.
* *START OVER* in the USB menu discards the in-progress state and re-partitions.
