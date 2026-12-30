# Contributing to Bootify

Bug reports and pull requests are welcome. This guide covers how the project is
laid out, how to build and test it, and the pitfalls already found the hard way.
It is written so you can hand it to Claude Code (or read it yourself) and get
productive quickly. `CLAUDE.md` in the repo root points Claude Code here
automatically.

## Ground rules

- **Never commit personal data.** `bootify.conf` holds a real password and is
  git-ignored; only `bootify.conf.example` (placeholder values) is tracked. Do not
  paste real passwords, product keys, usernames, hostnames, e-mail addresses or
  local paths into code, commits, issues or PRs. Use placeholders such as
  `XXXXX-XXXXX-XXXXX-XXXXX-XXXXX`, `user`, `/path/to/win7.iso`.
- **No ISOs, disk images or build output** in git (`*.iso`, `*.qcow2`, `out/`).
- Windows/Linux installer media are not redistributable. Bring your own ISOs.

## Repository layout

```
bootify.sh                 host entry point: runs builder/build.sh in an x86_64
                           Alpine container (Docker or Podman)
builder/build.sh           detects ISO types, builds the Alpine initramfs and
                           GRUB (BIOS + UEFI), writes plan.sh and the hybrid ISO
builder/grub.cfg           boot menu on the Bootify media
orchestrator/init          initramfs /init (mounts /proc, /dev, loads drivers)
orchestrator/bootify-run   state machine: resume, run steps, rescue menu
orchestrator/lib/
  common.sh                logging, die/rescue_menu, state, ISO mounting helpers
  prepare.sh               disk selection, partitioning, image inspection
  windows.sh               XP local-source layout, NT6 wimapply + unattend.xml,
                           WinPE/bcdboot pass
  linux.sh                 Ubuntu autoinstall, Anaconda kickstart, Debian/Kali
                           debootstrap
  nextcfg.sh               writes next.cfg, the GRUB menu for the next reboot
  finalize.sh              final GRUB menu, cleanup of temporary partitions
```

The flow is described in the README under *How it works*. In short: the target
machine reboots many times. Each time, the USB's GRUB reads
`CIDATA:/bootify-state/<id>/next.cfg` and either runs the next OS's own setup
(XP text mode, WinPE, an installer) or returns to the orchestrator, which looks
for each step's completion marker and moves on.

## Building

Requirements: macOS or Linux, Docker or Podman, bash. On Apple Silicon the
x86_64 container runs under emulation, so builds are slower.

```sh
cp bootify.conf.example bootify.conf     # edit; this file stays local
./bootify.sh -o out/test.iso -c bootify.conf \
    /path/to/debian-netinst.iso
```

Keep test builds small: one or two ISOs that exercise the code you changed.

## Checking your changes

There is no unit-test suite yet. At minimum, before every PR:

```sh
# syntax check everything in the same Alpine/bash the ISO uses
docker run --rm -v "$PWD":/w -w /w alpine:3.21 sh -c '
  apk add -q bash >/dev/null
  for f in builder/build.sh orchestrator/bootify-run orchestrator/lib/*.sh; do
    bash -n "$f" || exit 1; done
  sh -n orchestrator/init && echo OK'
```

`shellcheck` is recommended (the scripts carry `# shellcheck` directives).

Then boot the ISO in a VM (below) far enough to reach the code you changed.
In your PR, say which OS combinations, firmware (BIOS/UEFI) and steps you
actually ran, and which you didn't.

## Testing in a VM (QEMU)

Plain QEMU is the most scriptable option. UTM works for manual testing.

```sh
qemu-img create -f qcow2 disk.qcow2 120G
# BIOS (needed for Windows XP). Add -bios /path/to/OVMF.fd for UEFI.
qemu-system-x86_64 -m 4G -smp 2 \
  -drive file=disk.qcow2,if=ide,file.locking=off \
  -drive file=out/test.iso,media=cdrom \
  -boot order=dc -vga std \
  -monitor unix:/tmp/qmon.sock,server,nowait
```

Lessons learned:

- **Keep the VM disk on a local SSD.** A disk image on an SMB/NAS share hung
  QEMU's main loop partway through a long install.
- **Apple Silicon (TCG emulation):** `-accel tcg,thread=multi` crashed QEMU.
  Use the default TCG settings. Expect Windows and large Linux package installs
  to take a long time.
- `qemu-img create` directly on an SMB share can fail on file locking. Create it
  locally and move it, and use `file.locking=off`.
- Headless control: the monitor socket accepts `screendump shot.ppm` and
  `sendkey ret`, which lets you script and screenshot an install.
- For unattended test runs, set `TARGET_DISK=/dev/sda` and `AUTO_CONFIRM=yes`
  in a throwaway config (never in a real-machine config).
- Use IDE for XP (no AHCI driver in stock XP).

## Debugging a failed install

- At any error the orchestrator offers `[r]etry  [s]hell  [b]reboot ...`.
  `s` gives a root shell with sfdisk, wimlib, ntfs-3g, debootstrap and
  grub-install; `exit` returns to the menu and `r` resumes from the current
  step.
- Logs: `/tmp/bootify.log` while running, `CIDATA:/bootify-state/<id>/bootify.log`
  during the install, `bootify-logs/` next to the final GRUB afterwards, and
  `bootify-winpe.log` for the WinPE stage.
- Windows setup logs on the installed disk: `Windows/Panther/setupact.log`,
  `setuperr.log`, `Windows/Panther/UnattendGC/` (NT6), and
  `WINDOWS/setuperr.log`, `setupact.log` (XP). Mount the partition from any
  Linux (e.g. the rescue shell) to read them.
- Strip passwords and keys from logs and answer files before attaching them to
  an issue.

## Gotchas

**Initramfs environment**

- It is a minimal Alpine: `/dev` is a bare devtmpfs. `/init` creates `/dev/fd`
  for bash process substitution, but prefer `$(...)` and here-strings over
  `<(...)` anyway.
- The ISO's bash version is Alpine's, but your host may run macOS bash 3.2.
  Test bash-specific behaviour in the container.

**Windows XP**

- Installs WINNT.EXE-style from a FAT32 partition (`$WIN_NT$.~LS`/`~BT`).
  Text-mode setup *moves* files out of `~LS`, so:
  - TXTSETUP.SIF entries that share one source file get unique copies
    (`xp_fix_dupes`).
  - Files the GUI phase needs again are restored between the phases
    (`xp_refill`).
- GRUB's `ntldr` command uses the boot sector of `$root`, so `set root` to
  the partition first.
- The text-mode WINNT.SIF parser rejects `""` escapes inside quoted strings.
- Customised media (nLite, DriverPacks) carry their own WINNT.SIF, `$OEM$` and
  root `\OEM` folder. Bootify merges its settings over theirs (`sif_merge`) and
  copies `\OEM` to the partition root.
- The product key must match the media's licence channel (`SETUPP.INI` Pid
  suffix: 270 = volume, 335 = retail, OEM = OEM).

**Windows Vista–11**

- The image is applied with `wimapply` and configured by
  `Windows/Panther/unattend.xml`. If you change the answer file, test it on
  the oldest Windows version it applies to.

**Debian/Kali**

- Installs with debootstrap from the ISO's own pool in a chroot. apt output
  goes to the log only.

**Files Windows reads**

- Use CRLF line endings (pipe through `crlf`).

## Reporting bugs

Open an issue with:

- What you built: the ISO filenames and per-ISO options, with keys replaced by
  placeholders.
- Firmware mode and the hardware or VM.
- The step that failed and the exact message.
- The relevant log excerpts.

The maintainer may first track an unconfirmed bug privately while it is being
investigated. It is published as a regular issue together with the fix.

## Pull requests

- One topic per PR, with a clear description of the problem and the fix.
- Reference the issue (`Fixes #N`).
- List what you tested (see *Checking your changes*).
- Update the README if you change options, supported media or behaviour.
- Keep shell style consistent: bash, `set -euo pipefail` in entry points,
  small functions, comments that explain *why*.
