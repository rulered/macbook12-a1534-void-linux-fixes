#!/usr/bin/env bash
# Intel 12-inch MacBook repair installer for NekoVoid / Void Linux.
#
# Supported models: MacBook9,1 (2016) and MacBook10,1 (2017), both A1534.
#
# Fixes:
#   - CS4208 internal speakers (leifliddy/macbook12-audio-driver, incl. PR #62)
#   - FaceTimeHD PCIe camera (patjak/facetimehd + model-specific fix + Apple firmware)
#   - Keyboard backlight hotkeys (F5/F6 -> spi::kbd_backlight via runit service)
#   - Lid-close hibernate with resume, module hooks, and RAM-aware image size
#
# Usage:
#   sudo ./fix-macbook10-1.sh --accept-apple-license
#   reboot

set -Eeuo pipefail
IFS=$'\n\t'

AUDIO_COMMIT="bd8bf06258669f027fa0c0a0f3a8e830d881aa59"
FACETIMEHD_101_COMMIT="805d8654f068c7c4078c550f1d8d9c629d63f157"
FACETIMEHD_MASTER_COMMIT="4159eef064e4170cbd94fd6c633cbd04bf589c4d"
NERON82_REPO="https://github.com/neron82/macbook10-1-facetimehd-linux.git"
CAMERA_PATCH="0001-macbook10-1-facetimehd-480p-fw155-support.patch"

FIRMWARE_URL="https://swcdn.apple.com/content/downloads/32/09/041-89042-A_XVZ2U8XKG2/06ub1qfep6wv3g8bb68smwt3ac25xyng83/BootCampESD.pkg"
FIRMWARE_PKG_SHA="6e1213a2a8abbc7815f342010f4e9c14aaaab27c2086d1d3fc1a5f1b41859bc9"
FIRMWARE_BIN_SHA="05c058f83da6b1085060fb755da342e88327b19f4efae92e7975b456c18ddab1"
FIRMWARE_SET_SHA="f87a1a88484628fbaa7c27204de817a36fc24931129405a2b2cc3fd5fddcc1c8"
S2ISP_STRING="S2ISP-01.55.00"

WORKDIR="/var/tmp/macbook12-fix"
LOG="/var/log/macbook12-fix.log"
BACKUP="/root/macbook12-fix-backup-$(date +%Y%m%d-%H%M%S)"
POSTBOOT_SVC="/etc/sv/macbook12-postboot"
KBD_SVC="/etc/sv/macbook-kbd-backlight"

ACCEPT_APPLE_LICENSE=1
SKIP_CAMERA=0
MODEL=""
ROOT_FSTYPE=""
BOOTLOADER=""
INITRAMFS=""
SESSION_MANAGER=""
RAM_MB=0
SWAP_MB=0
IMAGE_CAP_MB=0
IMAGE_CAP_BYTES=0

usage() {
  cat <<'EOF'
Usage: fix-macbook10-1.sh [options]

Repairs audio, camera, and lid-close hibernate on MacBook9,1 / MacBook10,1.

Options:
  --accept-apple-license   Deprecated/no-op; firmware extraction is enabled by default.
  --skip-camera            Skip camera driver and firmware entirely.
  -h, --help               Show this help.

After the script finishes, reboot the laptop.
EOF
}

while (($#)); do
  case "$1" in
    --accept-apple-license) ACCEPT_APPLE_LICENSE=1; log "Firmware extraction enabled by default" ;;
    --skip-camera) SKIP_CAMERA=1 ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'Unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

if (( EUID != 0 )); then
  exec sudo -E "$0" "$@"
fi

mkdir -p "$(dirname "$LOG")"
exec > >(tee -a "$LOG") 2>&1

log() { printf '[%s] %s\n' "$(date -Is)" "$*"; }
warn() { printf '[%s] WARNING: %s\n' "$(date -Is)" "$*" >&2; }
die() { printf '[%s] ERROR: %s\n' "$(date -Is)" "$*" >&2; exit 1; }

require_command() {
  command -v "$1" >/dev/null || die "Required command not found: $1"
}

log "Starting Intel MacBook12 repair"

grep -q '^ID=void' /etc/os-release || die "This script expects Void Linux."
product="$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)"
case "$product" in
  MacBook9,1)  MODEL="MacBook9,1";  log "Detected model: MacBook9,1 (2016)" ;;
  MacBook10,1) MODEL="MacBook10,1"; log "Detected model: MacBook10,1 (2017)" ;;
  *) die "Unsupported model '$product'. This script supports MacBook9,1 and MacBook10,1." ;;
esac

kernel="$(uname -r)"
[[ -d "/lib/modules/$kernel/build" ]] || die "Missing kernel headers for running kernel $kernel."
log "Running kernel: $kernel"

RAM_MB="$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)"
SWAP_MB=$(( RAM_MB + 512 ))
if (( RAM_MB > 12000 )); then
  IMAGE_CAP_MB=4096
else
  IMAGE_CAP_MB=2048
fi
IMAGE_CAP_BYTES=$(( IMAGE_CAP_MB * 1024 * 1024 ))
log "RAM: ${RAM_MB} MiB; swapfile target: ${SWAP_MB} MiB; image cap: ${IMAGE_CAP_MB} MiB"

installed_kernels() {
  local d k
  for d in /lib/modules/*/build; do
    [[ -d "$d" ]] || continue
    k="$(basename "$(dirname "$d")")"
    printf '%s\n' "$k"
  done
}

build_all_dkms() {
  local module="$1" version="$2" k current_ok=1
  for k in $(installed_kernels); do
    log "Building DKMS $module/$version for $k"
    if dkms build -m "$module" -v "$version" -k "$k" && \
       dkms install -m "$module" -v "$version" -k "$k" --force; then
      log "Installed $module/$version for $k"
      [[ "$k" == "$kernel" ]] && current_ok=0
    else
      warn "Failed to build/install $module/$version for $k"
    fi
  done
  return "$current_ok"
}

detect_environment() {
  ROOT_FSTYPE="$(findmnt -no FSTYPE -T /)"
  log "Root filesystem: $ROOT_FSTYPE"

  if [[ -f /etc/default/grub ]] && command -v grub-mkconfig >/dev/null; then
    BOOTLOADER="grub"
  elif [[ -f /boot/efi/EFI/limine/limine.conf || -f /boot/limine.conf ]]; then
    BOOTLOADER="limine"
  elif [[ -n "$(find /boot/efi/loader/entries -maxdepth 1 -name '*.conf' -print -quit 2>/dev/null || true)" ]]; then
    BOOTLOADER="systemd-boot"
  else
    die "Unsupported bootloader. Expected GRUB, Limine, or systemd-boot."
  fi
  log "Bootloader: $BOOTLOADER"

  if command -v dracut >/dev/null; then
    INITRAMFS="dracut"
  elif command -v mkinitcpio >/dev/null && [[ -f /etc/mkinitcpio.conf ]]; then
    INITRAMFS="mkinitcpio"
  else
    warn "No supported initramfs generator detected; hibernate resume may not work."
  fi
  log "Initramfs: ${INITRAMFS:-none}"

  if [[ -d /etc/elogind ]] && command -v loginctl >/dev/null; then
    SESSION_MANAGER="elogind"
  elif [[ -d /etc/systemd/logind.conf.d ]] && command -v systemctl >/dev/null; then
    SESSION_MANAGER="systemd"
  else
    warn "No supported login/session manager detected; lid action may not work."
  fi
  log "Session manager: ${SESSION_MANAGER:-none}"
}

install_packages() {
  log "Installing packages"
  local pkgs=(bash curl dkms gcc make git xz patch zstd bsdtar 7zip e2fsprogs v4l-utils wireless-regdb)
  xbps-install -y -S "${pkgs[@]}"
  xbps-install -y -S unrar || xbps-install -y -S unar || true
  [[ "$ROOT_FSTYPE" == "btrfs" ]] && xbps-install -y -S btrfs-progs || true
  require_command bsdtar
  require_command 7z
  command -v unrar >/dev/null || command -v unar >/dev/null || die "unrar or unar is required."
}

make_backup() {
  log "Creating backup directory: $BACKUP"
  install -d -m 0700 "$BACKUP"
  local f
  for f in /etc/fstab /etc/default/grub /boot/grub/grub.cfg \
           "/boot/initramfs-$kernel.img" /etc/rc.local \
           /etc/elogind/logind.conf /etc/elogind/sleep.conf \
           /etc/systemd/logind.conf /etc/systemd/sleep.conf \
           /etc/mkinitcpio.conf; do
    [[ -e "$f" ]] && cp -a "$f" "$BACKUP/" 2>/dev/null || true
  done
  [[ -d /etc/wireplumber ]] && cp -a /etc/wireplumber "$BACKUP/wireplumber" 2>/dev/null || true
  [[ -d /etc/dracut.conf.d ]] && cp -a /etc/dracut.conf.d "$BACKUP/dracut.conf.d" 2>/dev/null || true
  [[ -d /usr/lib/firmware/facetimehd ]] && cp -a /usr/lib/firmware/facetimehd "$BACKUP/facetimehd-firmware" 2>/dev/null || true
}

install_audio() {
  log "Installing CS4208 audio driver"
  local src="$WORKDIR/macbook12-audio-driver"
  rm -rf "$src"
  git clone https://github.com/leifliddy/macbook12-audio-driver.git "$src"
  git -C "$src" checkout --detach "$AUDIO_COMMIT"
  (cd "$src" && ./install.cirrus.driver.sh -i)
  build_all_dkms macbook12-audio-driver 0.1 || die "Audio driver failed to build for running kernel."

  local card_name
  card_name="$(pactl list cards short 2>/dev/null | awk '/alsa_card/ {print $2; exit}' || true)"
  card_name="${card_name:-alsa_card.pci-0000_00_1f.3}"
  install -d -m 0755 /etc/wireplumber/wireplumber.conf.d
  cat > /etc/wireplumber/wireplumber.conf.d/51-macbook-cs4208-softvol.conf <<EOF
monitor.alsa.rules = [
  {
    matches = [ { device.name = "$card_name" } ]
    actions = { update-props = { api.alsa.soft-mixer = true } }
  }
]
EOF
  log "WirePlumber soft-mixer configured for $card_name"
}

tune_audio_and_regulatory() {
  log "Disabling HDA runtime power save and installing regulatory database"
  printf 'options snd_hda_intel power_save=0\n' > /etc/modprobe.d/macbook12-audio-power.conf
  install -d -m 0755 /etc/tlp.d
  printf 'SOUND_POWER_SAVE_ON_AC=0\nSOUND_POWER_SAVE_ON_BAT=0\n' > /etc/tlp.d/50-macbook12.conf
  echo 0 > /sys/module/snd_hda_intel/parameters/power_save 2>/dev/null || true
}

apply_kernel7_compat() {
  local src="$1" v4l2="$1/fthd_v4l2.c"
  [[ -f "$v4l2" ]] || return 0
  grep -q '#include <linux/string.h>' "$v4l2" || sed -i '1i #include <linux/string.h>' "$v4l2"
  sed -i 's/strncpy(fmt->description, desc, sizeof(fmt->description))/strscpy(fmt->description, desc, sizeof(fmt->description))/' "$v4l2"
}

extract_apple_firmware() {
  log "Downloading and extracting Apple Boot Camp camera firmware"
  local fwdir="$WORKDIR/firmware" pkg payload exe found
  install -d -m 0755 "$fwdir/extract"
  pkg="$fwdir/BootCampESD.pkg"
  if [[ -f "$pkg" ]] && ! printf '%s  %s\n' "$FIRMWARE_PKG_SHA" "$pkg" | sha256sum -c - >/dev/null 2>&1; then
    warn "Discarding corrupt partial firmware package"
    rm -f "$pkg"
  fi
  if [[ ! -f "$pkg" ]]; then
    curl --fail --location --retry 3 --silent --show-error --output "$pkg" "$FIRMWARE_URL"
  fi
  printf '%s  %s\n' "$FIRMWARE_PKG_SHA" "$pkg" | sha256sum -c -

  (
    cd "$fwdir/extract"
    rm -rf Payload Payload~ Library dmg AppleCamera.sys firmware.bin 1675_01XX.dat
    7z x -y "$pkg" >/dev/null
    payload="$(find . -maxdepth 1 -type f -name 'Payload*' | head -n1)"
    [[ -n "$payload" ]] || { echo "Could not find PKG payload" >&2; exit 1; }
    bsdtar -xf "$payload" './Library/Application Support/BootCamp/WindowsSupport.dmg'
    7z x -y -odmg './Library/Application Support/BootCamp/WindowsSupport.dmg' >/dev/null
    exe="dmg/BootCamp/Drivers/Apple/AppleCamera64.exe"
    if command -v unrar >/dev/null; then
      unrar e -o+ "$exe" AppleCamera.sys >/dev/null
    else
      unar -f -o . "$exe" >/dev/null
      found="$(find . -name AppleCamera.sys -type f | head -n1)"
      [[ -n "$found" ]] || { echo "AppleCamera.sys not found" >&2; exit 1; }
      [[ "$found" == "./AppleCamera.sys" ]] || mv "$found" ./AppleCamera.sys
    fi
    [[ "$(stat -c %s AppleCamera.sys)" == "2006512" ]] || { echo "Unexpected AppleCamera.sys size" >&2; exit 1; }
    dd bs=1 skip=86832 count=1417220 if=AppleCamera.sys of=firmware.bin status=none
    dd bs=1 skip=1586352 count=18048 if=AppleCamera.sys of=1675_01XX.dat status=none
    printf '%s  firmware.bin\n' "$FIRMWARE_BIN_SHA" | sha256sum -c -
    printf '%s  1675_01XX.dat\n' "$FIRMWARE_SET_SHA" | sha256sum -c -
    strings firmware.bin | grep -q "$S2ISP_STRING"
    install -d -m 0755 /usr/lib/firmware/facetimehd
    install -m 0644 firmware.bin 1675_01XX.dat /usr/lib/firmware/facetimehd/
  )
  log "Camera firmware installed and verified"
}

dkms_camera_install() {
  local src="$1" compat="${2:-yes}" version
  version="$(awk -F'"' '/^PACKAGE_VERSION=/{print $2; exit}' "$src/dkms.conf")"
  version="${version:-0.7.0.1}"
  [[ "$compat" == "yes" ]] && apply_kernel7_compat "$src"
  dkms remove -m facetimehd -v "$version" --all >/dev/null 2>&1 || true
  rm -rf "/usr/src/facetimehd-$version"
  install -d -m 0755 "/usr/src/facetimehd-$version"
  cp -a "$src"/. "/usr/src/facetimehd-$version/"
  dkms add -m facetimehd -v "$version"
  build_all_dkms facetimehd "$version" || die "Camera driver failed to build for running kernel."
  printf 'facetimehd\n' > /etc/modules-load.d/facetimehd.conf
  depmod -a
  modprobe facetimehd 2>/dev/null || true
}

install_camera_101() {
  log "Installing MacBook10,1 FaceTimeHD driver"
  local src="$WORKDIR/facetimehd" patchsrc="$WORKDIR/macbook10-1-facetimehd-linux"
  rm -rf "$src" "$patchsrc"
  git clone https://github.com/patjak/facetimehd.git "$src"
  git -C "$src" checkout --detach "$FACETIMEHD_101_COMMIT"
  git clone "$NERON82_REPO" "$patchsrc"
  git -C "$src" apply --check "$patchsrc/patches/$CAMERA_PATCH"
  git -C "$src" apply "$patchsrc/patches/$CAMERA_PATCH"
  dkms_camera_install "$src"
}

install_camera_91() {
  log "Installing MacBook9,1 FaceTimeHD driver"
  local src="$WORKDIR/facetimehd"
  rm -rf "$src"
  git clone https://github.com/patjak/facetimehd.git "$src"
  # This pin contains the sensor-derived crop, y1 fix, and kernel 7.x
  # compatibility fixes needed by MacBook9,1. Do NOT apply the 10,1 patch.
  git -C "$src" checkout --detach "$FACETIMEHD_MASTER_COMMIT"
  log "Using patjak/facetimehd: $(git -C "$src" rev-parse HEAD)"
  dkms_camera_install "$src" no
}

install_camera() {
  (( SKIP_CAMERA )) && { log "Skipping camera by request"; return 0; }
  log "Firmware extraction enabled by default (local use only)"
  printf 'blacklist bdc_pci\n' > /etc/modprobe.d/blacklist-bdc_pci.conf
  depmod -a 2>/dev/null || true
  case "$MODEL" in
    MacBook9,1)  install_camera_91 ;;
    MacBook10,1) install_camera_101 ;;
  esac
  extract_apple_firmware
}

swap_resume_offset() {
  case "$ROOT_FSTYPE" in
    ext4)
      filefrag -v /swapfile | awk '$1=="0:" {gsub(/\.\.$/, "", $4); print $4; exit}'
      ;;
    btrfs)
      require_command btrfs
      btrfs inspect-internal map-swapfile -r /swapfile
      ;;
    *) die "Unsupported filesystem for hibernation: $ROOT_FSTYPE" ;;
  esac
}

create_swapfile() {
  if ! grep -q '^/swapfile ' /etc/fstab 2>/dev/null; then
    printf '/swapfile none swap sw 0 0\n' >> /etc/fstab
  fi
  if [[ -e /swapfile ]]; then
    local current_mb=$(( $(stat -c %s /swapfile) / 1048576 ))
    if (( current_mb < RAM_MB )); then
      warn "Existing /swapfile is ${current_mb} MiB, recreating at ${SWAP_MB} MiB"
      swapoff /swapfile 2>/dev/null || true
      chattr -C /swapfile 2>/dev/null || true
      rm -f /swapfile
    fi
  fi
  if [[ ! -e /swapfile ]]; then
    case "$ROOT_FSTYPE" in
      ext4)
        fallocate -l "${SWAP_MB}M" /swapfile
        chmod 600 /swapfile
        mkswap /swapfile
        ;;
      btrfs)
        if btrfs filesystem mkswapfile --size "${SWAP_MB}M" /swapfile 2>/dev/null; then
          :
        else
          truncate -s 0 /swapfile
          chattr +C /swapfile
          fallocate -l "${SWAP_MB}M" /swapfile
          chmod 600 /swapfile
          mkswap /swapfile
        fi
        ;;
      *) die "Unsupported filesystem for hibernation: $ROOT_FSTYPE" ;;
    esac
  fi
  swapon /swapfile 2>/dev/null || true
}

set_resume_cmdline() {
  local uuid="$1" offset="$2"
  case "$BOOTLOADER" in
    grub)
      python3 - "$uuid" "$offset" <<'PY'
import pathlib, re, sys
uuid, offset = sys.argv[1], sys.argv[2]
path = pathlib.Path("/etc/default/grub")
text = path.read_text()
replacement = f"resume=UUID={uuid} resume_offset={offset}"
def repl(match):
    value = match.group(2)
    value = re.sub(r"\bresume(?:_offset)?=\S+", "", value)
    value = " ".join((value + " " + replacement).split())
    return f'{match.group(1)}"{value}"'
new = re.sub(r'^(GRUB_CMDLINE_LINUX_DEFAULT=)"([^"]*)"', repl, text, flags=re.M)
if new == text and replacement not in text:
    raise SystemExit("Failed to update GRUB_CMDLINE_LINUX_DEFAULT")
path.write_text(new)
PY
      if command -v update-grub >/dev/null; then
        update-grub >/dev/null
      else
        grub-mkconfig -o /boot/grub/grub.cfg >/dev/null
      fi
      ;;
    limine)
      local conf
      conf="$(find /boot/efi/EFI/limine /boot -maxdepth 2 -name limine.conf -type f -print -quit 2>/dev/null || true)"
      [[ -n "$conf" ]] || die "limine.conf not found"
      python3 - "$conf" "$uuid" "$offset" <<'PY'
import pathlib, re, sys
path = pathlib.Path(sys.argv[1]); uuid, offset = sys.argv[2], sys.argv[3]
extra = f"resume=UUID={uuid} resume_offset={offset}"
text = path.read_text()
def repl(match):
    value = match.group(2)
    value = re.sub(r"\bresume(?:_offset)?=\S+", "", value)
    return match.group(1) + " ".join((value + " " + extra).split())
new, n = re.subn(r'^(\s*cmdline=)(.*)$', repl, text, flags=re.M)
if not n:
    raise SystemExit("No cmdline= entries found in limine.conf")
path.write_text(new)
PY
      ;;
    systemd-boot)
      python3 - "$uuid" "$offset" <<'PY'
import pathlib, re, sys
uuid, offset = sys.argv[1], sys.argv[2]
extra = f"resume=UUID={uuid} resume_offset={offset}"
paths = sorted(pathlib.Path("/boot/efi/loader/entries").glob("*.conf"))
if not paths:
    raise SystemExit("No systemd-boot entries found")
for path in paths:
    text = path.read_text()
    def repl(match):
        value = match.group(2)
        value = re.sub(r"\bresume(?:_offset)?=\S+", "", value)
        return match.group(1) + " ".join((value + " " + extra).split())
    path.write_text(re.sub(r'^(\s*options\s+)(.*)$', repl, text, flags=re.M))
PY
      ;;
  esac
}

configure_initramfs() {
  case "$INITRAMFS" in
    dracut)
      printf 'add_dracutmodules+=" resume "\n' > /etc/dracut.conf.d/90-hibernate.conf
      local k
      for k in $(installed_kernels); do
        if [[ -f "/boot/initramfs-$k.img" ]]; then
          dracut --force --kver "$k" "/boot/initramfs-$k.img" || warn "dracut failed for $k"
        fi
      done
      ;;
    mkinitcpio)
      grep -q '\bresume\b' /etc/mkinitcpio.conf 2>/dev/null || \
        sed -i 's/^\(HOOKS="[^"]*\)\([^"]*\)\("\)/\1 resume\2\3/' /etc/mkinitcpio.conf
      mkinitcpio -P || warn "mkinitcpio failed"
      ;;
    *) warn "No initramfs generator configured; resume may fail" ;;
  esac
}

configure_sleep_hooks() {
  local sleep_conf logind_conf reload_cmd
  case "$SESSION_MANAGER" in
    elogind)
      sleep_conf="/etc/elogind/sleep.conf.d/90-macbook-hibernate.conf"
      logind_conf="/etc/elogind/logind.conf.d/90-macbook-hibernate.conf"
      reload_cmd="loginctl reload"
      mkdir -p "$(dirname "$sleep_conf")" "$(dirname "$logind_conf")" /etc/elogind/system-sleep
      ;;
    systemd)
      sleep_conf="/etc/systemd/sleep.conf.d/90-macbook-hibernate.conf"
      logind_conf="/etc/systemd/logind.conf.d/90-macbook-hibernate.conf"
      reload_cmd="systemctl restart systemd-logind"
      mkdir -p "$(dirname "$sleep_conf")" "$(dirname "$logind_conf")" /etc/systemd/system-sleep
      ;;
    *)
      warn "No session manager; skipping sleep configuration"
      return 0
      ;;
  esac

  cat > "$sleep_conf" <<'EOF'
[Sleep]
HibernateMode=platform
EOF

  cat > "$logind_conf" <<'EOF'
[Login]
HandleLidSwitch=hibernate
HandleLidSwitchExternalPower=hibernate
HandleSuspendKey=hibernate
HandleHibernateKey=hibernate
HandleLidSwitchDocked=ignore
HoldoffTimeoutSec=3
EOF

  local hook
  if [[ "$SESSION_MANAGER" == "elogind" ]]; then
    hook="/etc/elogind/system-sleep/90-macbook-hibernate"
  else
    hook="/etc/systemd/system-sleep/90-macbook-hibernate"
  fi
  cat > "$hook" <<EOF
#!/bin/sh
exec >>/var/log/macbook-hibernate.log 2>&1
exec 2>&1
date -Is
printf 'hook \$1 \$2\\n' "\$1" "\$2"
case "\$1/\$2" in
  pre/hibernate|pre/suspend)
    echo platform > /sys/power/disk
    echo $IMAGE_CAP_BYTES > /sys/power/image_size
    for m in applespi spi_pxa2xx_platform spi_pxa2xx_core applesmc \\
             brcmfmac_wcc brcmfmac brcmutil hci_uart facetimehd; do
      grep -q "^\$m " /proc/modules || continue
      printf 'unloading %s\\n' "\$m"
      modprobe -r "\$m" || printf 'failed to unload %s\\n' "\$m"
    done
    sync
    ;;
  post/hibernate|post/suspend)
    sleep 2
    for m in spi_pxa2xx_core spi_pxa2xx_platform applespi applesmc \\
             brcmfmac hci_uart facetimehd; do
      printf 'loading %s\\n' "\$m"
      modprobe "\$m" || printf 'failed to load %s\\n' "\$m"
    done
    ;;
esac
EOF
  chmod 0755 "$hook"

  sed -i '/macbook12-fix: power/d' /etc/rc.local 2>/dev/null || true
  printf 'echo platform > /sys/power/disk # macbook12-fix: power\n' >> /etc/rc.local
  printf 'echo %s > /sys/power/image_size # macbook12-fix: power\n' "$IMAGE_CAP_BYTES" >> /etc/rc.local
  echo platform > /sys/power/disk
  echo "$IMAGE_CAP_BYTES" > /sys/power/image_size
  eval "$reload_cmd" 2>/dev/null || warn "Failed to reload session manager"
}

install_keyboard_backlight() {
  log "Installing keyboard backlight hotkey service"
  install -d -m 0755 /usr/lib/macbook-kbd-backlight "$KBD_SVC" /var/lib/macbook-kbd-backlight
  cat > /usr/lib/macbook-kbd-backlight/kbd_backlight.py <<'PY'
#!/usr/bin/env python3
"""Map Apple SPI keyboard illumination keys to the Linux kbd_backlight LED."""

import os
import re
import struct
import sys
import time

LED_PATH = "/sys/class/leds/spi::kbd_backlight/brightness"
STATE_DIR = "/var/lib/macbook-kbd-backlight"
STATE_PATH = os.path.join(STATE_DIR, "brightness")
PREV_PATH = os.path.join(STATE_DIR, "previous")
STEP = 32
MAX_BRIGHTNESS = 255

EV_KEY = 1
KEY_KBDILLUMTOGGLE = 228
KEY_KBDILLUMDOWN = 229
KEY_KBDILLUMUP = 230

EVENT_SIZE = struct.calcsize("qqHHI")


def log(message):
    print(f"kbd-backlight: {message}", flush=True)


def find_keyboard_event():
    block = []
    try:
        with open("/proc/bus/input/devices", encoding="utf-8", errors="replace") as handle:
            for line in handle:
                if line.strip():
                    block.append(line)
                    continue
                text = "".join(block)
                block = []
                if "Apple SPI Keyboard" not in text:
                    continue
                events = re.findall(r"event\d+", text)
                if events:
                    return f"/dev/input/{events[0]}"
    except OSError as exc:
        log(f"cannot read /proc/bus/input/devices: {exc}")
    return None


def read_brightness():
    try:
        with open(LED_PATH, encoding="ascii") as handle:
            return int(handle.read().strip())
    except (OSError, ValueError):
        return 0


def write_brightness(value):
    value = max(0, min(MAX_BRIGHTNESS, int(value)))
    with open(LED_PATH, "w", encoding="ascii") as handle:
        handle.write(f"{value}\n")
    return value


def save_state(value):
    os.makedirs(STATE_DIR, exist_ok=True)
    with open(STATE_PATH, "w", encoding="ascii") as handle:
        handle.write(f"{value}\n")


def restore_state():
    os.makedirs(STATE_DIR, exist_ok=True)
    try:
        with open(STATE_PATH, encoding="ascii") as handle:
            value = int(handle.read().strip())
        write_brightness(value)
        log(f"restored brightness {value}")
    except (OSError, ValueError):
        write_brightness(128)
        log("no saved brightness; defaulting to 128")


def handle_key(code):
    current = read_brightness()
    if code == KEY_KBDILLUMDOWN:
        value = write_brightness(current - STEP)
    elif code == KEY_KBDILLUMUP:
        value = write_brightness(current + STEP)
    elif code == KEY_KBDILLUMTOGGLE:
        if current > 0:
            with open(PREV_PATH, "w", encoding="ascii") as handle:
                handle.write(f"{current}\n")
            value = write_brightness(0)
        else:
            try:
                with open(PREV_PATH, encoding="ascii") as handle:
                    previous = int(handle.read().strip())
            except (OSError, ValueError):
                previous = 128
            value = write_brightness(previous)
    else:
        return
    save_state(value)
    log(f"key {code}: brightness {current} -> {value}")


def main():
    if not os.path.exists(LED_PATH):
        log(f"waiting for {LED_PATH}")
        while not os.path.exists(LED_PATH):
            time.sleep(1)
    restore_state()

    while True:
        event_path = find_keyboard_event()
        if not event_path:
            log("Apple SPI Keyboard event device not found; retrying")
            time.sleep(2)
            continue
        log(f"listening on {event_path}")
        try:
            with open(event_path, "rb", buffering=0) as handle:
                while True:
                    data = handle.read(EVENT_SIZE)
                    if len(data) != EVENT_SIZE:
                        break
                    _sec, _usec, event_type, code, value = struct.unpack("qqHHI", data)
                    if event_type != EV_KEY or value == 0:
                        continue
                    if code in (KEY_KBDILLUMTOGGLE, KEY_KBDILLUMDOWN, KEY_KBDILLUMUP):
                        handle_key(code)
        except OSError as exc:
            log(f"event device error: {exc}; retrying")
            time.sleep(2)


if __name__ == "__main__":
    try:
        main()
    except KeyboardInterrupt:
        sys.exit(0)
PY

  cat > "$KBD_SVC/run" <<'EOF'
#!/bin/sh
exec >>/var/log/macbook-kbd-backlight.log 2>&1
exec 2>&1
exec /usr/bin/python3 /usr/lib/macbook-kbd-backlight/kbd_backlight.py
EOF
  chmod 0755 /usr/lib/macbook-kbd-backlight/kbd_backlight.py "$KBD_SVC/run"
  ln -sfn "$KBD_SVC" "/var/service/$(basename "$KBD_SVC")"
  sv up "$(basename "$KBD_SVC")" >/dev/null 2>&1 || true
}

configure_hibernate() {
  log "Configuring hibernate with ${SWAP_MB} MiB swapfile"
  create_swapfile
  local uuid offset
  uuid="$(findmnt -no UUID -T /swapfile)"
  offset="$(swap_resume_offset)"
  [[ -n "$uuid" && -n "$offset" ]] || die "Could not determine resume device/offset."
  log "Resume target: UUID=$uuid offset=$offset"
  set_resume_cmdline "$uuid" "$offset"
  configure_initramfs
  configure_sleep_hooks
}

install_postboot_helper() {
  log "Installing one-time post-boot helper"
  install -d -m 0755 "$POSTBOOT_SVC"
  rm -f "$POSTBOOT_SVC/done"
  cat > "$POSTBOOT_SVC/run" <<'EOF'
#!/bin/sh
exec >>/var/log/macbook12-fix.log 2>&1
exec 2>&1
[ -f /etc/sv/macbook12-postboot/done ] && exit 0
printf '%s post-boot helper started\n' "$(date -Is)"
i=0
while [ "$i" -lt 30 ]; do
  [ -d /sys/module/snd_hda_codec_cs420x ] && break
  sleep 1
  i=$((i + 1))
done
amixer -c0 sset Master 80% unmute >/dev/null 2>&1 || true
alsactl store >/dev/null 2>&1 || true
modprobe facetimehd >/dev/null 2>&1 || true
printf '%s post-boot helper complete\n' "$(date -Is)"
printf 'audio module: ' >>/var/log/macbook12-fix.log
modinfo -F filename snd_hda_codec_cs420x >>/var/log/macbook12-fix.log 2>&1 || true
printf 'camera device: ' >>/var/log/macbook12-fix.log
ls -l /dev/video0 >>/var/log/macbook12-fix.log 2>&1 || true
touch /etc/sv/macbook12-postboot/done
rm -f /var/service/macbook12-postboot
sed -i '/macbook12-postboot/d' /etc/rc.local 2>/dev/null || true
EOF
  chmod 0755 "$POSTBOOT_SVC/run"
  grep -q 'macbook12-postboot' /etc/rc.local 2>/dev/null || \
    printf 'ln -sfn /etc/sv/macbook12-postboot /var/service/macbook12-postboot\n' >> /etc/rc.local
}

detect_environment
install_packages
make_backup
install -d -m 0755 "$WORKDIR"
install_audio
tune_audio_and_regulatory
install_camera
install_keyboard_backlight
configure_hibernate
install_postboot_helper

log "INSTALL COMPLETE"
log "Detected model: $MODEL"
log "Backup saved in $BACKUP"
log "Reboot now with: sudo reboot"
log "After reboot, check: /var/log/macbook12-fix.log"
