#!/usr/bin/env bash
# Bootify - combine several OS installation ISOs into ONE installer ISO that
# installs all of them, unattended and one after another, onto a single disk,
# leaving a multi-boot system with a GRUB menu.
#
# Runs the actual build inside an x86_64 Alpine container (Docker or Podman),
# so it works the same on macOS (Intel or Apple Silicon) and Linux.
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
IMAGE=${BOOTIFY_IMAGE:-alpine:3.21}

usage() {
    cat <<'EOF'
Usage: bootify.sh -o OUTPUT.iso [-c bootify.conf] ISO[:opt=val,...] [ISO[:opt=val,...] ...]

Builds a single hybrid (BIOS + UEFI, DVD or USB) installer ISO.

Per-ISO options (after a colon, comma separated):
  size=40G        partition size (M/G/T suffix; "rest" = all remaining space).
                  Entries without size= share any leftover space.
  name=win10      short id (a-z 0-9 -) used for partitions/hostnames
  label="..."     menu label
  type=TYPE       override detection: windows-xp windows-nt6 ubuntu anaconda debian manual
  edition=Pro     Windows: pick the image whose name contains this text
  index=6         Windows: pick image by index in install.wim
  key=XXXXX-...   Windows product key (required for unattended XP)
  drivers=DIR     Windows: folder of drivers (.inf + files, any subfolders) to add
                  (NT6: injected offline with DISM; XP: installed during setup)
  apps=DIR        Windows: folder of installers run at first logon, in name order:
                  .msi (silent), .exe (silent switch auto-detected for Inno, NSIS,
                  WiX, InstallShield; or put switches in FILE.exe.args), .cmd/.bat, .reg
  packages=LIST   Debian/Ubuntu/Kali: packages to install, space separated
                  ("vim git htop") or a file with one package per line
  kali=SET        Kali: default (tools + Xfce), core (Xfce, no tool set) or minimal

Config file (KEY=VALUE lines): USERNAME PASSWORD HOSTNAME TIMEZONE WIN_TIMEZONE
  XP_TIMEZONE LOCALE KEYMAP ORG TARGET_DISK AUTO_CONFIRM  (see bootify.conf.example)

Example:
  ./bootify.sh -o multi.iso -c bootify.conf \
      winxp.iso:key=XXXXX-XXXXX-XXXXX-XXXXX-XXXXX,size=20G \
      win7.iso:edition=Ultimate,size=50G \
      Win10_22H2.iso:edition=Pro \
      ubuntu-24.04-live-server-amd64.iso \
      Fedora-Server-dvd-x86_64-41.iso \
      debian-12.8.0-amd64-netinst.iso
EOF
}

die() { echo "bootify: $*" >&2; exit 1; }
abspath() { (cd "$(dirname "$1")" && printf '%s/%s' "$(pwd)" "$(basename "$1")"); }

OUT=""; CONF=""; ENTRIES=()
while [ $# -gt 0 ]; do
    case $1 in
        -o|--output) OUT=${2:-}; shift 2 ;;
        -c|--config) CONF=${2:-}; shift 2 ;;
        -h|--help) usage; exit 0 ;;
        -*) die "unknown option $1 (see --help)" ;;
        *) ENTRIES+=("$1"); shift ;;
    esac
done
[ -n "$OUT" ] && [ ${#ENTRIES[@]} -gt 0 ] || { usage; exit 1; }

ENGINE=""
for e in docker podman; do command -v "$e" >/dev/null 2>&1 && { ENGINE=$e; break; }; done
[ -n "$ENGINE" ] || die "Docker or Podman is required"

OUT=$(abspath "$OUT")
OUTDIR=$(dirname "$OUT")
[ -d "$OUTDIR" ] || die "output directory $OUTDIR does not exist"

ARGS=(run --rm -i --platform linux/amd64
      -v "$SCRIPT_DIR:/bootify:ro" -v "$OUTDIR:/out")
BUILD_ARGS=("/out/$(basename "$OUT")")
if [ -n "$CONF" ]; then
    [ -f "$CONF" ] || die "config file $CONF not found"
    ARGS+=(-v "$(abspath "$CONF"):/conf/bootify.conf:ro")
    BUILD_ARGS+=(/conf/bootify.conf)
else
    BUILD_ARGS+=(-)
fi

i=0
for e in "${ENTRIES[@]}"; do
    path=$e; opts=""
    if [[ $e == *:* ]] && [[ ${e##*:} == *=* ]]; then path=${e%:*}; opts=${e##*:}; fi
    [ -f "$path" ] || die "ISO not found: $path"
    [[ $opts != *'|'* ]] || die "options must not contain '|'"
    ARGS+=(-v "$(abspath "$path"):/in/$i.iso:ro")
    # apps=/drivers= name host folders and packages= may name a list file: mount them
    # into the container and point the option at the mount
    new=""; kv=()
    [ -z "$opts" ] || IFS=',' read -ra kv <<<"$opts"
    for p in ${kv[@]+"${kv[@]}"}; do
        k=${p%%=*}; v=${p#*=}
        case $k in
            apps|drivers)
                [ -d "$v" ] || die "$k folder not found: $v"
                ARGS+=(-v "$(abspath "$v"):/in/$i-$k:ro"); p="$k=/in/$i-$k" ;;
            packages)
                if [ -f "$v" ]; then ARGS+=(-v "$(abspath "$v"):/in/$i-packages.txt:ro"); p="packages=@/in/$i-packages.txt"; fi ;;
        esac
        new="${new:+$new,}$p"
    done
    opts=$new
    BUILD_ARGS+=("/in/$i.iso|$(basename "$path")|$opts")
    i=$((i + 1))
done

exec "$ENGINE" "${ARGS[@]}" "$IMAGE" \
    sh -c 'apk add --no-cache -q bash >/dev/null && exec bash /bootify/builder/build.sh "$@"' bootify "${BUILD_ARGS[@]}"
