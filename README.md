# Intel 12-inch MacBook repair script for Void / NekoVoid

`fix-macbook10-1.sh` is a single installer for the 2016 and 2017 12-inch Intel MacBooks:

- **MacBook9,1** — A1534, early 2016
- **MacBook10,1** — A1534, 2017

It repairs:

- internal speakers (CS4208),
- FaceTimeHD camera,
- keyboard backlight and its F5/F6 hotkeys,
- lid-close hibernate with working resume,
- RAM-aware swapfile and hibernation image sizing.

## Verified environment

The exact steps were developed and tested on NekoVoid with kernel `7.3.6_1`, but the script is written for Void Linux conventions rather than NekoVoid-specific packages:

- XBPS for packages
- runit + elogind, or systemd/systemd-logind if present
- dracut or mkinitcpio
- GRUB, Limine, or systemd-boot
- ext4 or btrfs root

It is **not** a universal “any Linux setup” script: it expects Void (`ID=void`) and one of the supported bootloaders/filesystems above. Encrypted swap/root, LVM/dm-crypt resume, and unusual bootloaders need manual adaptation.

## Usage

Copy the script to the target laptop and run:

```sh
chmod +x fix-macbook10-1.sh
sudo ./fix-macbook10-1.sh
sudo reboot
```

Firmware extraction is enabled by default. The script re-execs itself with `sudo`, so only one password prompt is needed.

If you do not want to extract Apple firmware:

```sh
sudo ./fix-macbook10-1.sh --skip-camera
```

### Options

| Option | Meaning |
| --- | --- |
| `--accept-apple-license` | Deprecated no-op; firmware extraction is default. |
| `--skip-camera` | Skips camera driver and firmware entirely. |
| `-h`, `--help` | Show help. |

## Automatic detection

The script detects and adapts to:

- DMI product name: accepts only `MacBook9,1` and `MacBook10,1`
- installed kernel headers: builds DKMS modules for every installed kernel with headers
- total RAM:
  - swapfile size = RAM + 512 MiB
  - image cap = 2 GiB for ~8 GiB models, 4 GiB for ~16 GiB models
- root filesystem:
  - ext4: uses `filefrag` for `resume_offset`
  - btrfs: uses `btrfs inspect-internal map-swapfile -r`
- bootloader:
  - GRUB: edits `GRUB_CMDLINE_LINUX_DEFAULT` and regenerates config
  - Limine: appends resume parameters to `cmdline=` entries
  - systemd-boot: appends resume parameters to `options` lines
- initramfs generator: dracut or mkinitcpio
- session manager: elogind or systemd-logind

## Model-specific camera handling

- **MacBook10,1:** uses `patjak/facetimehd` at commit `805d8654` plus the neron82 MacBook10,1 patch for direct `CMRA.CMPE` power sequencing and 640×480 crop. Verified output: 640×480 YUYV.
- **MacBook9,1:** uses `patjak/facetimehd` at pinned commit `4159eef064e4170cbd94fd6c633cbd04bf589c4d`, which contains sensor-derived crop/geometry and kernel 7.x fixes. The neron82 patch is **not** applied. Verified output: sensor-native 848×588 YUYV; let `v4l2-ctl --list-formats-ext` be the source of truth.

Both models blacklist the conflicting in-tree `bdc_pci` driver and use the verified Boot Camp `S2ISP-01.55.00` firmware plus `1675_01XX.dat` calibration file.

## What it changes

### Audio

- Installs `leifliddy/macbook12-audio-driver` at commit `bd8bf06`.
- Builds via DKMS for the running kernel and all installed kernels with headers.
- Adds a WirePlumber soft-mixer rule for the detected ALSA card.
- Disables HDA runtime power saving in modprobe.d and TLP so sound does not die after idle.
- Saves ALSA mixer state once after reboot via a one-time runit service.

### Wireless regulatory database

- Installs `wireless-regdb` so `regulatory.db` is available to `cfg80211`.

### Camera

- Installs the model-appropriate FaceTimeHD driver.
- Downloads Apple Boot Camp ESD from Apple’s CDN, verifies SHA-256, extracts `firmware.bin` and `1675_01XX.dat`, verifies both SHA-256 values, and installs them locally.
- Configures `facetimehd` to load at boot.

### Keyboard backlight

- Detects the `spi::kbd_backlight` LED device.
- Listens for `KEY_KBDILLUMDOWN` / `KEY_KBDILLUMUP` from the Apple SPI keyboard.
- Maps F5/F6 to brightness steps of 32/255.
- Supports toggle events and restores the last brightness after reboot.
- Runs as the `macbook-kbd-backlight` runit service.

### Hibernate

- Creates a RAM-sized swapfile plus 512 MiB.
- Adds resume parameters to the detected bootloader.
- Adds the dracut `resume` module or mkinitcpio `resume` hook.
- Caps the compressed image at 2 GiB (8 GiB models) or 4 GiB (16 GiB models).
- Unloads Apple SPI/Wi-Fi/camera modules before hibernate and reloads them after resume.
- Maps lid close, suspend key, and hibernate key to hibernate.

## Why hibernate instead of suspend

On these models, deep S3 suspend has Apple firmware resume problems, and s2idle resumes with the Apple SPI keyboard/touchpad controller dead. macOS uses proprietary IOKit power management that Linux cannot call. Hibernate is the reliable option.

## Legal note

The Apple firmware is downloaded from Apple’s public Boot Camp ESD package and used only on the local machine. Apple’s license may not expressly permit this use. Do not redistribute the extracted files.

## Backups and rollback

The script creates a timestamped backup under:

```text
/root/macbook12-fix-backup-YYYYmmdd-HHMMSS
```

To remove the DKMS modules:

```sh
sudo dkms remove -m macbook12-audio-driver -v 0.1 --all
sudo dkms remove -m facetimehd -v 0.7.0.1 --all
```

Restore configuration files from the backup directory, then regenerate the bootloader config and initramfs for your setup.

## Logs

- Installer and post-boot log: `/var/log/macbook12-fix.log`
- Hibernate hook log: `/var/log/macbook-hibernate.log`
- Keyboard backlight service log: `/var/log/macbook-kbd-backlight.log`
