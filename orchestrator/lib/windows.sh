# shellcheck shell=bash
# Bootify orchestrator - Windows adapters.
#
#  windows-xp : the I386 tree is laid out on the (FAT32) target partition exactly
#               like WINNT.EXE does for a "local source" install ($WIN_NT$.~LS /
#               $WIN_NT$.~BT + WINNT.SIF). GRUB then boots SETUPLDR.BIN directly.
#               Text-mode setup installs onto that same partition, unattended.
#  windows-nt6: Vista/7/8/10/11. The chosen image of install.wim/esd is applied
#               straight to an NTFS partition with wimlib, an unattend.xml is put
#               in \Windows\Panther, and a single WinPE pass (the newest boot.wim
#               in the plan) runs bcdboot for every applied Windows.

# ---- Windows XP ---------------------------------------------------------------
# xp_winnt_sif IDX KEY OEM [PNPPATH] : Bootify's answer-file settings (merged over the ISO's own
# WINNT.SIF by sif_merge). Keep values simple: text-mode setup's INF parser is strict
# (no "" escapes inside quoted strings).
xp_winnt_sif() {
    local i=$1 key=$2 oem=$3 pnp=${4:-} mode=FullUnattended
    [ -n "$key" ] || mode=DefaultHide     # setup will stop and ask for the product key
    cat <<EOF
[Data]
    AutoPartition=0
    MsDosInitiated="1"
    UnattendedInstall="Yes"
    floppyless="1"
    EulaComplete="1"

[SetupData]
    OsLoadOptions="/noguiboot /fastdetect"

[Unattended]
    UnattendMode=$mode
    OemSkipEula=Yes
    OemPreinstall=$oem
    TargetPath=\\WINDOWS
    Repartition=No
    FileSystem=ConvertNTFS
    UnattendSwitch=Yes
    WaitForReboot=No
    DriverSigningPolicy=Ignore
    NonDriverSigningPolicy=Ignore
    Hibernation=No
$( [ -n "$pnp" ] && printf '    OemPnPDriversPath="%s"\n' "$pnp" )

[GuiUnattended]
    AdminPassword="${CFG_PASSWORD}"
    EncryptedAdminPassword=No
    AutoLogon=Yes
    AutoLogonCount=1
    OEMSkipRegional=1
    OemSkipWelcome=1
    TimeZone=${CFG_XP_TIMEZONE:-85}

[UserData]
$( [ -n "$key" ] && printf '    ProductKey="%s"\n' "$key" )
    FullName="${CFG_USERNAME}"
    OrgName="${CFG_ORG:-}"
    ComputerName="$(hostname_for "$i")"

[Identification]
    JoinWorkgroup=WORKGROUP

[Networking]
    InstallDefaultComponents=Yes

[SetupParams]
    UserExecute="%SystemDrive%\\bootify-xp.cmd"
EOF
}

# [SetupParams] UserExecute: runs as SYSTEM at the very end of GUI setup, before setup's
# own reboot, so it needs no logon (customised media often change the auto-logon
# account). Creates the user, sets auto-logon to it (overriding the media's tweaks,
# which were applied earlier in setup) and writes the marker the Bootify GRUB menu
# looks for to move on to the next OS.
xp_firstlogon_cmd() {
    local wl='HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon'
    cat <<EOF
@echo off
net user ${CFG_USERNAME} ${CFG_PASSWORD} /add
net localgroup Administrators ${CFG_USERNAME} /add
reg add "$wl" /v AutoAdminLogon /t REG_SZ /d 1 /f
reg add "$wl" /v DefaultUserName /t REG_SZ /d ${CFG_USERNAME} /f
reg add "$wl" /v DefaultPassword /t REG_SZ /d ${CFG_PASSWORD} /f
reg add "$wl" /v DefaultDomainName /t REG_SZ /d %COMPUTERNAME% /f
reg add "$wl" /v AutoLogonCount /t REG_DWORD /d 1 /f
if exist %SystemDrive%\Bootify\install-apps.cmd reg add "HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\RunOnce" /v BootifyApps /t REG_SZ /d "%SystemDrive%\Bootify\install-apps.cmd" /f
echo done> %SystemDrive%\\bootify-xp.done
EOF
}

# sif_merge BASE OVERLAY : overlay Bootify's settings onto the ISO's own WINNT.SIF
# (nLite and similar customised media keep their tweaks). Keys are matched
# case-insensitively per section. Keyless list sections ([GuiRunOnce]) keep the
# ISO's entries first, then Bootify's (which must run last: it reboots).
sif_merge() {
    tr -d '\r' <"$1" | awk -v OVL="$2" '
    function trim(x) { gsub(/^[ \t]+|[ \t]+$/, "", x); return x }
    function sect(l) { return tolower(trim(substr(l, 2, index(l, "]") - 2))) }
    BEGIN {
        cs = ""
        while ((getline l < OVL) > 0) {
            sub(/\r$/, "", l); t = trim(l)
            if (t == "" || t ~ /^;/) continue
            if (t ~ /^\[/) { cs = sect(t); if (!(cs in osec)) { osec[cs] = 1; oord[++on] = cs; oname[cs] = t }; continue }
            if (index(t, "=") && t !~ /^"/) { k = tolower(trim(substr(t, 1, index(t, "=") - 1))); ov[cs, k] = t; okeys[cs] = okeys[cs] SUBSEP k }
            else olist[cs] = olist[cs] "\n    " t
        }
    }
    function flush(s,   n, a, j) {
        if (s == "" || !(s in osec)) return
        n = split(okeys[s], a, SUBSEP)
        for (j = 2; j <= n; j++) if (!((s, a[j]) in seen)) print "    " ov[s, a[j]]
        if (olist[s] != "") print substr(olist[s], 2)
        done[s] = 1
    }
    function out(x) { while (blank > 0) { print ""; blank-- }; print x }
    {
        t = trim($0)
        if (t == "") { blank++; next }
        if (t ~ /^\[/) { flush(cur); cur = sect(t); out($0); next }
        if (cur != "" && (cur in osec) && index(t, "=") && t !~ /^"/ && t !~ /^;/) {
            k = tolower(trim(substr(t, 1, index(t, "=") - 1)))
            if ((cur, k) in ov) { out("    " ov[cur, k]); seen[cur, k] = 1; next }
        }
        if (cur != "" && (cur in osec) && t !~ /^;/ && !index(t, "=") && index(olist[cur], t)) next
        out($0)
    }
    END {
        flush(cur)
        for (j = 1; j <= on; j++) if (!(oord[j] in done)) { print ""; print oname[oord[j]]; flush(oord[j]) }
    }'
}

# xp_fix_dupes XPMOUNT : in a local-source install, text-mode setup MOVES files out of
# $WIN_NT$.~LS (same partition) instead of copying them. Media whose TXTSETUP.SIF lists
# one source file for several destinations (common on customised ISOs, e.g. integrated
# IE8 or SATA drivers) then fail with "Setup cannot copy the file". Give every repeat
# entry its own copy of the file under a unique 8.3 name.
xp_fix_dupes() {
    local t=$1 sif ls map n=0 line key new dst src
    sif=$(ipath "$t" "\$WIN_NT\$.~BT/TXTSETUP.SIF") || return 0
    ls="$t/\$WIN_NT\$.~LS"
    map=/tmp/bfy-dupes.txt
    tr -d '\r' <"$sif" | awk -v MAP="$map" '
    function trim(x) { gsub(/^[ \t]+|[ \t]+$/, "", x); return x }
    BEGIN { FS = "\n" }
    { lines[NR] = $0 }
    /^\[/ { s = tolower(trim($0)) }
    s ~ /^\[sourcedisksnames(\.x86)?\]$/ && index($0, "=") {
        k = trim(substr($0, 1, index($0, "=") - 1)); split(substr($0, index($0, "=") + 1), v, ",")
        dpath[k] = tolower(trim(v[4]))
    }
    s ~ /^\[sourcedisksfiles(\.x86)?\]$/ && index($0, "=") && $0 !~ /^[ \t]*;/ {
        k = tolower(trim(substr($0, 1, index($0, "=") - 1)))
        cnt[k]++; if (cnt[k] > 1) dup[NR] = k
    }
    END {
        n = 0
        for (i = 1; i <= NR; i++) {
            if (!(i in dup)) { print lines[i]; continue }
            l = lines[i]; k = trim(substr(l, 1, index(l, "=") - 1))
            nv = split(substr(l, index(l, "=") + 1), v, ",")
            for (j = 1; j <= nv; j++) v[j] = trim(v[j])
            p = dpath[v[1]]
            if (p !~ /^\\i386/ || v[8] == "") { print l; continue }    # not from the local source / not copied
            ext = ""; if (match(k, /\.[^.]*$/)) ext = substr(k, RSTART)
            nk = sprintf("BFY%05d%s", ++n, toupper(ext))
            while (nv < 11) v[++nv] = ""
            if (v[11] == "") v[11] = k
            out = nk " = " v[1]; for (j = 2; j <= nv; j++) out = out "," v[j]
            print out
            print k "\t" nk "\t" substr(p, 6) > MAP
        }
    }' >/tmp/bfy-txtsetup.sif
    [ -s "$map" ] || { rm -f "$map"; return 0; }
    while IFS=$'\t' read -r key new dst; do
        # source may be stored plain or compressed (last char -> _)
        local dir; dir=$(ipath "$ls" "I386/$(tr '\\' '/' <<<"${dst#\\}")") || continue
        if src=$(ipath "$dir" "$key"); then cp "$src" "$dir/$new"
        elif src=$(ipath "$dir" "${key%?}_"); then cp "$src" "$dir/${new%?}_"
        else warn "duplicate TXTSETUP entry $key: source file not found"; continue; fi
        n=$((n + 1))
    done <"$map"
    crlf </tmp/bfy-txtsetup.sif >"$sif"
    [ -e "$t/TXTSETUP.SIF" ] && cp "$sif" "$t/TXTSETUP.SIF"
    info "fixed $n duplicate TXTSETUP.SIF file entries"
    log "duplicate TXTSETUP entries:"; cat "$map" >>"$BFY_LOG"; rm -f "$map"
}

xp_prepare() {
    local i=$1 m src t=/media/xp base="" oem=No key=${E_KEY[$1]}
    say "Preparing Windows XP setup files (${E_LABEL[$i]})"
    m=$(iso_mount "$i") || die "Cannot mount ${E_ISO[$i]}"
    src=$(ipath "$m" I386) || die "I386 folder not found"
    mkdir -p "$t"; mount -t vfat "$(pdev "${E_PART[$i]}")" "$t" || die "cannot mount XP partition"
    mkdir -p "$t/\$WIN_NT\$.~LS" "$t/\$WIN_NT\$.~BT"
    info "copying I386 local source..."
    cp -r "$src" "$t/\$WIN_NT\$.~LS/I386" || die "copy failed"
    # customised media (nLite etc.): keep $OEM$ (cmdlines.txt, $1, $$ ...) - WINNT.EXE
    # copies it to $WIN_NT$.~LS\$OEM$, where OemPreinstall=Yes makes setup use it
    local o; if o=$(ipath "$m" '$OEM$') || o=$(ipath "$src" '$OEM$'); then
        info "copying \$OEM\$ customisations..."
        cp -r "$o" "$t/\$WIN_NT\$.~LS/\$OEM\$" || die "copy failed"
        oem=Yes
    fi
    # drivers=DIR: $OEM$\$1 is copied to C:\ at the end of text mode, and GUI setup
    # searches OemPnPDriversPath (folders relative to C:\) for PnP drivers
    local pnp=""
    if [ -n "${E_DRIVERS[$i]}" ]; then
        info "copying drivers..."
        mkdir -p "$t/\$WIN_NT\$.~LS/\$OEM\$/\$1/Bootify"
        cp -r "$BFY_MEDIA/${E_DRIVERS[$i]}" "$t/\$WIN_NT\$.~LS/\$OEM\$/\$1/Bootify/drivers" || die "copy failed"
        oem=Yes
        pnp=$(cd "$t/\$WIN_NT\$.~LS/\$OEM\$/\$1" && find Bootify/drivers -type f -iname '*.inf' -exec dirname {} \; | sort -u | tr '/' '\\' | paste -sd';' -)
    fi
    # apps=DIR: installers + install-apps.cmd on the partition root (setup keeps them);
    # bootify-xp.cmd schedules install-apps.cmd to run at the first logon
    if [ -n "${E_APPS[$i]}" ]; then
        info "copying applications..."
        mkdir -p "$t/Bootify"
        cp -r "$BFY_MEDIA/${E_APPS[$i]}/apps" "$t/Bootify/apps" || die "copy failed"
        cp "$BFY_MEDIA/${E_APPS[$i]}/install-apps.cmd" "$t/Bootify/install-apps.cmd"
    fi
    # DriverPacks (and similar) media keep their tools in \OEM on the CD and find it
    # by scanning drive letters C: onwards for \OEM - put it on the XP partition root
    if o=$(ipath "$m" OEM) && [ -d "$o" ]; then
        info "copying \\OEM (DriverPacks)..."
        cp -r "$o" "$t/OEM" || die "copy failed"
    fi
    info "copying boot files..."
    cp -r "$src/." "$t/\$WIN_NT\$.~BT/" || die "copy failed"
    cp "$(ipath "$src" SETUPLDR.BIN)" "$t/setupldr.bin"
    cp "$(ipath "$src" NTDETECT.COM)" "$t/NTDETECT.COM"
    cp "$(ipath "$src" TXTSETUP.SIF)" "$t/TXTSETUP.SIF"
    local bf; bf=$(ipath "$src" BOOTFONT.BIN) && cp "$bf" "$t/BOOTFONT.BIN"
    # license channel (SETUPP.INI Pid suffix): a key=... must match it or setup stops to ask
    local pidf ch=""; pidf=$(ipath "$src" SETUPP.INI) &&
        case $(tr -d '\r' <"$pidf" | sed -n 's/^Pid=[0-9]*\([0-9A-Z]\{3\}\)$/\1/p') in
        270) ch="Volume License" ;; 335) ch="Retail" ;; OEM) ch="OEM" ;; esac
    [ -n "$ch" ] && info "media license channel: $ch${key:+ (the key=... you gave must be a $ch key)}"
    if base=$(ipath "$src" WINNT.SIF); then
        info "merging the ISO's own WINNT.SIF"
        [ -n "$key" ] || key=$(tr -d '\r' <"$base" | sed -n 's/^[[:space:]]*[Pp]roduct[Kk]ey[[:space:]]*=[[:space:]]*"\{0,1\}\([A-Za-z0-9-]*\)"\{0,1\}.*/\1/p' | head -n1)
        cp "$base" /tmp/bfy-base.sif
    else
        : >/tmp/bfy-base.sif
    fi
    rm -f "$t/\$WIN_NT\$.~BT/"[Ww][Ii][Nn][Nn][Tt].[Ss][Ii][Ff]
    if [ -n "$pnp" ]; then
        # keep the media's own driver paths (DriverPacks, nLite) and add ours
        local bp; bp=$(tr -d '\r' </tmp/bfy-base.sif | sed -n 's/^[[:space:]]*[Oo][Ee][Mm][Pp][Nn][Pp][Dd][Rr][Ii][Vv][Ee][Rr][Ss][Pp][Aa][Tt][Hh][[:space:]]*=[[:space:]]*"\{0,1\}\([^"]*\)"\{0,1\}.*/\1/p' | head -n1)
        [ -n "$bp" ] && pnp="$bp;$pnp"
        [ ${#pnp} -le 4096 ] || warn "OemPnPDriversPath is ${#pnp} characters; XP setup may ignore paths beyond 4096"
        info "driver folders: $(tr ';' '\n' <<<"$pnp" | wc -l)"
    fi
    xp_winnt_sif "$i" "$key" "$oem" "$pnp" >/tmp/bfy-ovl.sif
    sif_merge /tmp/bfy-base.sif /tmp/bfy-ovl.sif | crlf >"$t/\$WIN_NT\$.~BT/WINNT.SIF"
    xp_firstlogon_cmd | crlf >"$t/bootify-xp.cmd"
    xp_fix_dupes "$t"
    log "WINNT.SIF:"; cat "$t/\$WIN_NT\$.~BT/WINNT.SIF" >>"$BFY_LOG"
    sync; umount "$t"; iso_umount "$i"
}

# ---- Windows Vista/7/8/10/11 --------------------------------------------------
nt6_unattend() {
    local i=$1 arch lang build u p host tz key
    case ${E_ARCH[$i]} in x86_64|amd64) arch=amd64 ;; arm64) arch=arm64 ;; *) arch=x86 ;; esac
    lang=$(xml_escape "${E_LANG[$i]:-en-US}")
    build=${E_BUILD[$i]:-10240}
    u=$(xml_escape "$CFG_USERNAME"); p=$(xml_escape "$CFG_PASSWORD")
    host=$(hostname_for "$i"); tz=$(xml_escape "${CFG_WIN_TIMEZONE:-UTC}")
    key=$(xml_escape "${E_KEY[$i]}")
    local comp="processorArchitecture=\"$arch\" publicKeyToken=\"31bf3856ad364e35\" language=\"neutral\" versionScope=\"nonSxS\""
    cat <<EOF
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
  <settings pass="specialize">
    <component name="Microsoft-Windows-Shell-Setup" $comp>
      <ComputerName>$host</ComputerName>
      <TimeZone>$tz</TimeZone>
$( [ -n "$key" ] && echo "      <ProductKey>$key</ProductKey>" )
    </component>
$( if [ "$build" -ge 22000 ]; then cat <<EOX
    <component name="Microsoft-Windows-Deployment" $comp>
      <RunSynchronous>
        <RunSynchronousCommand wcm:action="add">
          <Order>1</Order>
          <Path>reg add HKLM\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\OOBE /v BypassNRO /t REG_DWORD /d 1 /f</Path>
        </RunSynchronousCommand>
      </RunSynchronous>
    </component>
EOX
fi )
  </settings>
  <settings pass="oobeSystem">
    <component name="Microsoft-Windows-International-Core" $comp>
      <InputLocale>$lang</InputLocale>
      <SystemLocale>$lang</SystemLocale>
      <UILanguage>$lang</UILanguage>
      <UserLocale>$lang</UserLocale>
    </component>
    <component name="Microsoft-Windows-Shell-Setup" $comp>
      <OOBE>
        <HideEULAPage>true</HideEULAPage>
        <HideWirelessSetupInOOBE>true</HideWirelessSetupInOOBE>
        <NetworkLocation>Work</NetworkLocation>
        <ProtectYourPC>3</ProtectYourPC>
$( if [ "$build" -ge 9200 ]; then
     echo "        <HideOnlineAccountScreens>true</HideOnlineAccountScreens>"
     echo "        <HideLocalAccountScreen>true</HideLocalAccountScreen>"
   elif [ -z "$key" ]; then
     echo "        <SkipMachineOOBE>true</SkipMachineOOBE>"
   fi )
      </OOBE>
      <UserAccounts>
        <LocalAccounts>
          <LocalAccount wcm:action="add">
            <Name>$u</Name>
            <DisplayName>$u</DisplayName>
            <Group>Administrators</Group>
            <Password><Value>$p</Value><PlainText>true</PlainText></Password>
          </LocalAccount>
        </LocalAccounts>
      </UserAccounts>
      <AutoLogon>
        <Enabled>true</Enabled>
        <Username>$u</Username>
        <Password><Value>$p</Value><PlainText>true</PlainText></Password>
        <LogonCount>1</LogonCount>
      </AutoLogon>
$( nt6_firstlogon "$i" "$build" )
    </component>
  </settings>
</unattend>
EOF
}

# nt6_firstlogon IDX BUILD : <FirstLogonCommands> (runs once, as the auto-logged-on user)
nt6_firstlogon() {
    local i=$1 build=$2 n=0
    { [ "$build" -ge 9200 ] || [ -n "${E_APPS[$i]}" ]; } || return 0
    echo "      <FirstLogonCommands>"
    if [ "$build" -ge 9200 ]; then
        n=$((n + 1)); cat <<EOX
        <SynchronousCommand wcm:action="add">
          <Order>$n</Order>
          <Description>Disable Fast Startup/hibernation (unsafe with multi-boot)</Description>
          <CommandLine>powercfg.exe /h off</CommandLine>
        </SynchronousCommand>
EOX
    fi
    if [ -n "${E_APPS[$i]}" ]; then
        n=$((n + 1)); cat <<EOX
        <SynchronousCommand wcm:action="add">
          <Order>$n</Order>
          <Description>Bootify: install applications</Description>
          <CommandLine>cmd.exe /c "%SystemDrive%\Bootify\install-apps.cmd"</CommandLine>
        </SynchronousCommand>
EOX
    fi
    echo "      </FirstLogonCommands>"
}

nt6_apply() {
    local i=$1 m wim dev t=/media/win
    say "Applying ${E_WIMNAME[$i]} to partition ${E_PART[$i]} (this takes a while)"
    m=$(iso_mount "$i") || die "Cannot mount ${E_ISO[$i]}"
    wim="$m/${E_WIMFILE[$i]}"
    dev=$(pdev "${E_PART[$i]}")
    runq mkntfs -Q -L "$(cut -c1-32 <<<"${E_NAME[$i]}")" -p "$(part_start "$dev")" "$dev" || die "mkntfs failed"
    local ref=()
    case ${wim,,} in *.swm) ref=(--ref="$(dirname "$wim")/*.swm") ;; esac
    log "+ wimapply $wim ${E_WIMIDX[$i]} $dev"
    wimapply "$wim" "${E_WIMIDX[$i]}" "$dev" "${ref[@]}" || die "wimapply failed for ${E_NAME[$i]}"
    mkdir -p "$t"
    ntfs-3g "$dev" "$t" || die "cannot mount $dev"
    local windir; windir=$(ipath "$t" Windows) || die "applied image has no \\Windows directory"
    mkdir -p "$windir/Panther"
    nt6_unattend "$i" | crlf >"$windir/Panther/unattend.xml"
    # extras: apps run at first logon (FirstLogonCommands); drivers are added to the
    # offline image by DISM in the WinPE pass, before Windows first starts
    if [ -n "${E_APPS[$i]}" ] || [ -n "${E_DRIVERS[$i]}" ]; then mkdir -p "$t/Bootify"; fi
    if [ -n "${E_APPS[$i]}" ]; then
        info "copying applications..."
        cp -r "$BFY_MEDIA/${E_APPS[$i]}/apps" "$t/Bootify/apps" || die "copy failed"
        cp "$BFY_MEDIA/${E_APPS[$i]}/install-apps.cmd" "$t/Bootify/install-apps.cmd"
    fi
    if [ -n "${E_DRIVERS[$i]}" ]; then
        info "copying drivers..."
        cp -r "$BFY_MEDIA/${E_DRIVERS[$i]}" "$t/Bootify/drivers" || die "copy failed"
    fi
    echo "${E_NAME[$i]}" >"$t/bootify-tag-${E_NAME[$i]}.txt"
    sync; umount "$t"; iso_umount "$i"
}

# ---- WinPE pass: bcdboot for all applied Windows --------------------------------
winpe_cmd() {
    local i xp_i=""
    for i in "${!E_NAME[@]}"; do [ "${E_TYPE[$i]}" = windows-xp ] && xp_i=$i; done
    echo '@echo off'
    echo 'setlocal EnableDelayedExpansion'
    echo 'set BFY=%~d0'
    echo 'set LOG=%BFY%\bootify-winpe.log'
    echo 'echo Bootify WinPE stage> "%LOG%"'
    if [ "$FW" = uefi ]; then
        echo 'set SYS='
        echo 'for %%L in (S T U V W R Q P O N M) do if not defined SYS if not exist %%L:\ set SYS=%%L:'
        echo 'mountvol !SYS! /s >> "%LOG%" 2>&1'
    else
        # BIOS: the CIDATA partition becomes the shared Windows system partition
        echo 'set SYS=%BFY%'
        echo 'if exist "%BFY%\boot\bcd" del /f /a "%BFY%\boot\bcd" >> "%LOG%" 2>&1'
    fi
    echo 'echo System partition: !SYS!>> "%LOG%"'
    for i in "${OS_ORDER_NT6[@]}"; do
        local n=${E_NAME[$i]}
        cat <<EOF
set T=
for %%D in (C D E F G H I J K L M N O P Q R S T U V W Y Z) do if exist %%D:\\bootify-tag-$n.txt set T=%%D:
if "!T!"=="" (
  echo [$n] target partition not found>> "%LOG%"
) else (
  echo [$n] bcdboot !T!\\Windows /s !SYS!>> "%LOG%"
  bcdboot !T!\\Windows /s !SYS! /p >> "%LOG%" 2>&1 || bcdboot !T!\\Windows /s !SYS! >> "%LOG%" 2>&1
  if exist !T!\\Bootify\\drivers (
    if exist %SystemRoot%\\System32\\dism.exe (
      echo [$n] dism /Add-Driver>> "%LOG%"
      dism /Image:!T!\\ /Add-Driver /Driver:!T!\\Bootify\\drivers /Recurse /ForceUnsigned >> "%LOG%" 2>&1
      >> "%LOG%" echo [$n] dism exit code !ERRORLEVEL!
    ) else (
      echo [$n] dism.exe not available in this WinPE - drivers not added>> "%LOG%"
    )
  )
  del /f !T!\\bootify-tag-$n.txt
)
EOF
    done
    if [ "$FW" = bios ] && [ -n "$xp_i" ]; then
        cat <<EOF
set XP=
for %%D in (C D E F G H I J K L M N O P Q R S T U V W Y Z) do if exist %%D:\\bootify-xp.done set XP=%%D:
if not "!XP!"=="" (
  bcdedit /store !SYS!\\boot\\bcd /create {ntldr} /d "${E_LABEL[$xp_i]}" >> "%LOG%" 2>&1
  bcdedit /store !SYS!\\boot\\bcd /set {ntldr} device partition=!XP! >> "%LOG%" 2>&1
  bcdedit /store !SYS!\\boot\\bcd /set {ntldr} path \\ntldr >> "%LOG%" 2>&1
  bcdedit /store !SYS!\\boot\\bcd /displayorder {ntldr} /addlast >> "%LOG%" 2>&1
)
EOF
    fi
    if [ "$FW" = uefi ]; then
        # keep the firmware boot order pointing at the Bootify media
        echo 'bcdedit /set {fwbootmgr} displayorder {bootmgr} /remove >> "%LOG%" 2>&1'
    fi
    echo 'echo done> "%BFY%\bootify-winpe.done"'
    echo 'wpeutil reboot'
}

winpe_prepare() {
    local i newest="" best=0 m c=$BFY_SMNT f
    OS_ORDER_NT6=()
    local order
    order=$(for i in "${!E_NAME[@]}"; do [ "${E_TYPE[$i]}" = windows-nt6 ] && echo "${E_BUILD[$i]} $i"; done | sort -n)
    while read -r _ i; do [ -n "$i" ] && OS_ORDER_NT6+=("$i"); done <<<"$order"
    for i in "${OS_ORDER_NT6[@]}"; do [ "${E_BUILD[$i]}" -ge "$best" ] && { best=${E_BUILD[$i]}; newest=$i; }; done
    [ -n "$newest" ] || die "no Windows image for the WinPE stage"
    if [ "$FW" = uefi ]; then
        for i in "${OS_ORDER_NT6[@]}"; do
            case ${E_ARCH[$i]} in x86_64|amd64) newest=$i ;; esac   # need a 64-bit WinPE on 64-bit UEFI
        done
    fi
    say "Preparing WinPE (from ${E_LABEL[$newest]}) to configure Windows boot"
    m=$(iso_mount "$newest") || die "Cannot mount ${E_ISO[$newest]}"
    for f in bootmgr bootmgr.efi boot efi sources; do rm -rf "${c:?}/$f"; done
    rm -f "$c/bootify-winpe.done"
    for f in bootmgr bootmgr.efi boot efi; do
        local s; s=$(ipath "$m" "$f") && cp -r "$s" "$c/$f"
    done
    mkdir -p "$c/sources"
    cp "$(ipath "$m" sources/boot.wim)" "$c/sources/boot.wim" || die "boot.wim missing"
    iso_umount "$newest"

    local bidx
    bidx=$(wiminfo "$c/sources/boot.wim" | awk -F': *' '/^Boot Index/ {print $2}')
    [ -n "$bidx" ] && [ "$bidx" != 0 ] || bidx=$(wiminfo "$c/sources/boot.wim" | awk -F': *' '/^Image Count/ {print $2}')
    printf '[LaunchApps]\n%%SYSTEMROOT%%\\System32\\wpeinit.exe\n%%SYSTEMROOT%%\\System32\\cmd.exe, "/c %%SYSTEMROOT%%\\System32\\bootify.cmd"\n' | crlf >/tmp/winpeshl.ini
    crlf >/tmp/bootify.cmd <<'EOF'
@echo off
for %%D in (C D E F G H I J K L M N O P Q R S T U V W Y Z) do if exist %%D:\bootify-winpe.cmd ( call %%D:\bootify-winpe.cmd & goto :end )
echo Bootify: bootify-winpe.cmd was not found on any drive.
cmd.exe /k
:end
EOF
    printf 'add /tmp/winpeshl.ini /Windows/System32/winpeshl.ini\nadd /tmp/bootify.cmd /Windows/System32/bootify.cmd\n' |
        runq wimupdate "$c/sources/boot.wim" "$bidx" || die "wimupdate boot.wim failed"
    winpe_cmd | crlf >"$c/bootify-winpe.cmd"
    sync
}

winpe_done() { [ -f "$BFY_SMNT/bootify-winpe.done" ]; }

# Text-mode setup MOVES files out of the local source ($WIN_NT$.~LS, same partition)
# instead of copying them. GUI setup then copies from the same source again, and on
# customised media (integrated IE8, hotfixes...) some of those files were already
# moved away ("...was not copied ... The operation was canceled by the user", broken
# components). So between the two phases - partition still FAT32, ntldr present -
# put every missing file back from the ISO.
xp_needs_refill() {
    local t=/media/xpchk r=1
    mkdir -p "$t"
    mount -t vfat -o ro "$(pdev "${E_PART[$1]}")" "$t" 2>/dev/null || return 1   # NTFS already: GUI setup ran
    ls "$t" | grep -qix ntldr && ! ls "$t" | grep -qix 'bootify-xp.refilled' && r=0
    umount "$t"; return $r
}

xp_refill() {
    local i=$1 m src t=/media/xp n
    say "Restoring the Windows XP local source for GUI setup"
    m=$(iso_mount "$i") || die "Cannot mount ${E_ISO[$i]}"
    src=$(ipath "$m" I386) || die "I386 folder not found"
    mkdir -p "$t"; mount -t vfat "$(pdev "${E_PART[$i]}")" "$t" || die "cannot mount XP partition"
    n=$(find "$t/\$WIN_NT\$.~LS/I386" -type f | wc -l)
    # FAT lookups are case-insensitive, so -n skips everything still there
    cp -rn "$src/." "$t/\$WIN_NT\$.~LS/I386/" || warn "some files could not be restored"
    local o; if [ -d "$t/\$WIN_NT\$.~LS/\$OEM\$" ] && { o=$(ipath "$m" '$OEM$') || o=$(ipath "$src" '$OEM$'); }; then
        cp -rn "$o/." "$t/\$WIN_NT\$.~LS/\$OEM\$/" 2>/dev/null
    fi
    info "restored $(( $(find "$t/\$WIN_NT\$.~LS/I386" -type f | wc -l) - n )) files moved away by text-mode setup"
    date -u +%FT%TZ >"$t/bootify-xp.refilled"
    sync; umount "$t"; iso_umount "$i"
}

xp_done() {
    local t=/media/xpchk r=1
    mkdir -p "$t"
    mount -o ro "$(pdev "${E_PART[$1]}")" "$t" 2>/dev/null || ntfs-3g -o ro "$(pdev "${E_PART[$1]}")" "$t" 2>/dev/null || return 1
    ls "$t" | grep -qix 'bootify-xp.done' && r=0
    umount "$t"; return $r
}
