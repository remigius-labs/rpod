#!/usr/bin/env bash
# Puts RPod on an iPod Classic from Linux or macOS. Plug the iPod in, then: ./install.sh
# Steps: find the iPod, back up its .rockbox, copy RPod, check every file, eject,
# and on a first install flash the Rockbox bootloader next to Apple's firmware (dual boot).
# Never formats the iPod or touches its music.
set -euo pipefail

repo_api=https://api.github.com/repos/remigius-labs/rpod/releases/latest
bootloader_url=https://download.rockbox.org/bootloader/ipod/bootloader-ipod6g.ipod
here=$(cd "$(dirname "$0")" && pwd)
os=$(uname -s)

usage() {
    cat <<'USAGE'
Usage: ./install.sh [options]
  (none)               install or update RPod; asks if the bootloader is needed
  --bootloader         only install the bootloader
  --remove-bootloader  only remove the bootloader (back to plain Apple firmware)
  --zip FILE           use a local release zip instead of downloading the latest
  --ipod FOLDER        where the iPod is mounted, if it is not found by itself
USAGE
}

say()  { printf '\n%s\n' "$*"; }
die()  { printf '\nStopped: %s\n' "$*" >&2; exit 1; }
need() { command -v "$1" >/dev/null || die "'$1' is missing. Install it and run this again."; }
yes_to() { local a; read -r -p "$1 [y/N] " a || a=; [[ $a == [yY]* ]]; }
sha256() { if command -v sha256sum >/dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }

mode=install; zip=; ipod=
while [ $# -gt 0 ]; do
    case $1 in
        --bootloader) mode=bl-install ;;
        --remove-bootloader) mode=bl-remove ;;
        --zip)  [ $# -gt 1 ] || die "--zip needs a file";    zip=$2;  shift ;;
        --ipod) [ $# -gt 1 ] || die "--ipod needs a folder"; ipod=${2%/}; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
    shift
done
[ "$os" = Linux ] || [ "$os" = Darwin ] || die "this script runs on Linux and macOS only. See README.md for other systems."

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# ---- the iPod's drive ----

find_ipod() {
    local m found=()
    if [ "$os" = Darwin ]; then
        for m in /Volumes/*; do [ -d "$m/iPod_Control" ] && found+=("$m"); done
    else
        while IFS= read -r m; do
            m=$(printf '%b' "$m")
            [ -d "$m/iPod_Control" ] && found+=("$m")
        done < <(findmnt -rno TARGET)
    fi
    [ ${#found[@]} -gt 0 ] || die "no iPod found. Plug it in, wait until its drive shows up, and try again (or use --ipod FOLDER)."
    [ ${#found[@]} -eq 1 ] || die "more than one iPod found: ${found[*]}. Pick one with --ipod FOLDER."
    ipod=${found[0]}
}

is_fat32() {
    if [ "$os" = Darwin ]; then
        diskutil info "$ipod" | grep -q 'FAT32'
    else
        [ "$(findmnt -no FSTYPE --target "$ipod")" = vfat ]
    fi
}

# True when the USB id says iPod Classic in disk mode (05ac:1261).
is_classic() {
    if [ "$os" = Darwin ]; then
        ioreg -p IOUSB -l | grep -q '"idProduct" = 4705$'
    else
        local d
        d=$(readlink -f "/sys/class/block/$(basename "$(readlink -f "$(findmnt -no SOURCE --target "$ipod")")")")
        while [ -n "$d" ] && [ "$d" != / ]; do
            [ -f "$d/idProduct" ] && { [ "$(cat "$d/idVendor"):$(cat "$d/idProduct")" = 05ac:1261 ]; return; }
            d=$(dirname "$d")
        done
        return 1
    fi
}

get_release() {
    if [ -n "$zip" ]; then
        [ -f "$zip" ] || die "$zip does not exist."
    else
        say "Downloading the latest RPod release..."
        local json url want
        json=$(curl -fsSL "$repo_api") || die "could not reach GitHub."
        # grep -o keeps this independent of how the JSON is laid out
        url=$(grep -o 'https://[^"]*/rpod-ipod6g-[^"]*\.zip' <<<"$json" | head -n1) || true
        want=$(grep -o 'sha256:[0-9a-f]\{64\}' <<<"$json" | head -n1 | cut -d: -f2) || true
        [ -n "$url" ] && [ -n "$want" ] || die "the latest release has no rpod-ipod6g zip with a checksum."
        zip=$tmp/rpod.zip
        curl -fL --progress-bar -o "$zip" "$url" || die "the download failed."
        [ "$(sha256 "$zip")" = "$want" ] || die "the download is damaged (checksum mismatch). Try again."
    fi
    mkdir "$tmp/new"
    unzip -q "$zip" -d "$tmp/new" || die "$zip is not a working zip."
    rm -rf "$tmp/new/.rockbox/.claude"
    grep -qx 'Target: ipod6g' "$tmp/new/.rockbox/rockbox-info.txt" 2>/dev/null \
        && [ -s "$tmp/new/.rockbox/rockbox.ipod" ] || die "$zip is not an RPod release for the iPod Classic."
}

backup() {
    [ -e "$ipod/.rockbox" ] || return 0
    local dir="$HOME/rpod-backups" file
    file=$dir/rockbox-$(date +%Y%m%d-%H%M%S).tar.gz
    mkdir -p "$dir"
    say "Backing up the iPod's current .rockbox folder to $file..."
    tar -czf "$file" -C "$ipod" .rockbox || die "the backup failed. Nothing on the iPod was changed."
}

copy_and_check() {
    local f
    say "Copying RPod..."
    # -X / COPYFILE_DISABLE: no ._ files on the FAT drive from macOS
    if [ "$os" = Darwin ]; then
        COPYFILE_DISABLE=1 cp -RX "$tmp/new/.rockbox" "$ipod/"
    else
        cp -r "$tmp/new/.rockbox" "$ipod/"
    fi || die "the copy failed. Do not unplug yet: eject the iPod first, then try again."
    sync
    say "Checking every file..."
    while IFS= read -r f; do
        cmp -s "$tmp/new/$f" "$ipod/$f" || die "$f did not copy correctly. Eject the iPod, plug it in again and retry."
    done < <(cd "$tmp/new" && find .rockbox -type f)
}

eject_ipod() {
    say "Ejecting..."
    sync
    if [ "$os" = Darwin ]; then
        diskutil eject "$ipod" >/dev/null
    else
        local dev; dev=$(findmnt -no SOURCE --target "$ipod")
        if command -v udisksctl >/dev/null; then udisksctl unmount -b "$dev" >/dev/null; else sudo umount "$ipod"; fi
    fi || die "RPod is copied, but the iPod could not be ejected. Close anything using it and eject it yourself before unplugging."
}

install_rpod() {
    need unzip; need curl
    [ -n "$ipod" ] || find_ipod
    [ -d "$ipod" ] || die "$ipod is not a folder."
    # --target would otherwise resolve a plain folder to the computer's own disk
    if [ "$os" = Linux ]; then mountpoint -q "$ipod" || die "$ipod is not a mounted drive."; fi
    say "iPod: $ipod"
    is_fat32 || die "this iPod is not FAT32. Rockbox cannot read iPods set up on a Mac (HFS+).
Restore it with iTunes on Windows to make it FAT32. That erases it, so save your music first."
    [ -w "$ipod" ] || die "the iPod's drive is read-only. It may need a disk check."
    is_classic || yes_to "Could not confirm this is an iPod Classic (6th/7th gen). RPod works on nothing else. Is it one?" \
        || die "RPod is only for the iPod Classic."
    [ "$(df -Pk "$ipod" | awk 'NR==2{print $4}')" -gt 102400 ] || die "the iPod needs 100 MB of free space."
    get_release
    yes_to "Install RPod on $ipod?" || die "nothing was changed."
    backup
    copy_and_check
    eject_ipod
    say "RPod is on the iPod."
}

# ---- the bootloader, over USB in DFU mode ----

build_flasher() {
    local src=$here/rockbox/utils/mks5lboot libs
    [ -f "$src/main.c" ] || die "the bootloader step needs the full repository: git clone --depth 1 https://github.com/remigius-labs/rpod"
    need cc
    if [ "$os" = Darwin ]; then
        libs="-framework IOKit -framework CoreFoundation"
    else
        libs="-DUSE_LIBUSBAPI -lusb-1.0"
    fi
    # shellcheck disable=SC2086
    cc -w -DVERSION='"rpod"' -o "$tmp/mks5lboot" "$src"/{main,dualboot,mkdfu,ipoddfu}.c $libs 2>"$tmp/cc.log" || {
        cat "$tmp/cc.log" >&2
        die "could not build the flashing tool. It needs a C compiler and, on Linux, the libusb 1.0 headers
(Debian/Ubuntu: libusb-1.0-0-dev, Fedora: libusb1-devel, Arch: libusb)."
    }
}

flash() {   # flash install|remove
    say "Preparing the bootloader..."
    build_flasher
    if [ "$1" = install ]; then
        curl -fsSL -o "$tmp/bootloader.ipod" "$bootloader_url" || die "could not download the bootloader from rockbox.org."
        # also checks the bootloader's model and checksum
        "$tmp/mks5lboot" --mkdfu-inst "$tmp/bootloader.ipod" "$tmp/image.dfu" >"$tmp/dfu.log" 2>&1
    else
        "$tmp/mks5lboot" --mkdfu-uninst ipod6g "$tmp/image.dfu" >"$tmp/dfu.log" 2>&1
    fi || { cat "$tmp/dfu.log" >&2; die "could not prepare the bootloader. The iPod was not touched."; }

    local run=("$tmp/mks5lboot") i
    if [ "$os" = Linux ] && [ "$(id -u)" != 0 ]; then
        say "Talking to the iPod in this mode needs root, so sudo may ask for your password."
        sudo -v || die "no root access. The iPod's bootloader was not touched."
        run=(sudo "$tmp/mks5lboot")
    fi
    cat <<'STEPS'

Now put the iPod in DFU mode:
  1. Quit iTunes / close the iPod's Finder window. Keep the cable plugged in.
  2. Hold SELECT + MENU together for about 12 seconds. The Apple logo shows up
     partway: keep holding until the screen goes black and stays black.
  3. Let go. This script notices by itself.

Waiting for the iPod (2 minutes)...
STEPS
    for ((i = 0; i < 120; i++)); do
        if "${run[@]}" --dfuscan >/dev/null 2>&1; then
            say "Found it. Do not unplug the iPod."
            "${run[@]}" --dfusend "$tmp/image.dfu" || die "sending failed. Hold SELECT + MENU to restart the iPod, then try again."
            say "Sent. Listen to the iPod: one beep, then a low-high double beep and a restart, means it worked.
A single low beep means it failed: run ./install.sh --bootloader to try again.
Three low beeps mean the iPod needs a restore in iTunes."
            return
        fi
        sleep 1
    done
    die "the iPod never showed up in DFU mode. Nothing was changed. Hold SELECT + MENU to restart it, then run: ./install.sh --bootloader"
}

case $mode in
    bl-install) flash install ;;
    bl-remove)  flash remove ;;
    install)
        install_rpod
        if yes_to "Does this iPod still need the Rockbox bootloader? (yes if it has only ever run Apple's software)"; then
            flash install
            say "The iPod now starts RPod. Hold MENU while it starts to get Apple's software instead."
        else
            say "Done. Restart the iPod by holding SELECT + MENU to load RPod."
        fi ;;
esac
