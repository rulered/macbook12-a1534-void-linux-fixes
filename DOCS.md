# MacBook9,1 / MacBook10,1 Void Linux repair: technical documentation

This document explains how and why `fix-macbook10-1.sh` repairs the internal speakers, FaceTimeHD camera, and lid-close sleep behavior on the 2016 and 2017 12-inch Intel MacBooks running Void Linux or NekoVoid.

## 1. Scope

### Supported hardware

| Model | Year | DMI product name | Notes |
| --- | --- | --- | --- |
| MacBook 12-inch, early 2016 | 2016 | `MacBook9,1` | A1534 |
| MacBook 12-inch, 2017 | 2017 | `MacBook10,1` | A1534 |

The script checks `/sys/class/dmi/id/product_name` and refuses other models.

### Supported software baseline

The work was developed on NekoVoid with kernel `7.3.6_1`, but the implementation targets standard Void Linux conventions:

- XBPS package manager
- runit + elogind, with fallback detection for systemd/systemd-logind
- dracut, with fallback detection for mkinitcpio
- GRUB, with detection for Limine and systemd-boot
- ext4 root, with btrfs-specific handling via `btrfs inspect-internal map-swapfile`

Unsupported without manual adaptation:

- encrypted root/swap hibernation,
- LVM/dm-crypt resume device mapping,
- unusual bootloaders,
- non-Void distributions.

## 2. Problems observed and root causes

### 2.1 Internal speakers produced no sound

Observed on the reference MacBook10,1:

- ALSA enumerated `CS4208 Analog`.
- PipeWire showed a sink.
- `speaker-test` ran without errors.
- No sound came from the speakers.
- `/proc/asound/card0/codec#0` showed converter `0x0a` powered down (`D3`).
- Kernel log showed the stock driver selecting no fixup for codec subsystem `106b:6600`.

Root cause: the Cirrus CS4208 speaker amplifiers are not initialized by the in-tree generic driver on these machines. The community driver `leifliddy/macbook12-audio-driver` replays the initialization sequence reverse-engineered from macOS and adds PR #62 to restore the amplifiers after system sleep.

Relevant references:

- <https://github.com/leifliddy/macbook12-audio-driver>
- <https://github.com/leifliddy/macbook12-audio-driver/pull/62>
- <https://github.com/leifliddy/macbook12-audio-driver/issues/40>

### 2.2 FaceTimeHD camera produced no image

Observed:

- PCI device present: `14e4:1570 Broadcom 720p FaceTime HD Camera`.
- No `facetimehd` module loaded.
- No `/dev/video0`.
- No firmware under `/lib/firmware/facetimehd`.

Root cause: the driver and Apple firmware/calibration files were missing. The two models also differ:

- MacBook10,1 requires direct `\_SB_.PCI0.RP10.CMRA.CMPE` power sequencing and a 640×480 crop path.
- MacBook9,1 does not need the CMRA call or hardcoded 480p crop. Upstream’s newer sensor-derived crop logic is correct for it.

Relevant references:

- <https://github.com/patjak/facetimehd>
- <https://github.com/patjak/facetimehd/issues/326>
- <https://github.com/neron82/macbook10-1-facetimehd-linux>
- <https://github.com/patjak/facetimehd/pull/320>
- <https://github.com/patjak/facetimehd/pull/327>
- <https://github.com/patjak/facetimehd/pull/330>
- <https://github.com/patjak/facetimehd/pull/338>

### 2.3 Lid close / suspend behavior

Deep S3 suspend on this machine family is unreliable because Apple firmware does not restore Linux state correctly. s2idle was tested on the reference MacBook10,1:

- the screen resumed,
- the pointer moved,
- keyboard and touchpad clicks did not work,
- SSH did not return.

This matches the known `applespi` / `intel-lpss` resume hang. macOS uses proprietary IOKit power management to reinitialize the SPI controller; Linux cannot call that path.

Therefore the script maps lid close, suspend key, and hibernate key to hibernate.

Relevant references:

- <https://github.com/juicecultus/macbook-sleep>
- <https://docs.voidlinux.org/config/services/index.html>
- <https://docs.voidlinux.org/config/kernel.html>

### 2.4 Keyboard backlight and F5/F6 keys did nothing

Observed:

- `/sys/class/leds/spi::kbd_backlight` existed with `max_brightness=255`.
- Writing `128` to `brightness` visibly lit the keyboard.
- `libinput debug-events` showed correct `KEY_KBDILLUMDOWN` (229) and `KEY_KBDILLUMUP` (230) events from `Apple SPI Keyboard`.

Root cause: the firmware/driver side was fine. Nothing in this Void + niri session translated those evdev key codes into writes to the sysfs LED. Desktop environments such as GNOME/KDE normally provide that mapping; this minimal stack does not.

### 2.5 Keyboard-backlight daemon

The installer adds a small Python daemon as a runit service. It:

1. finds the `Apple SPI Keyboard` event node from `/proc/bus/input/devices`,
2. reads raw evdev events,
3. maps down/up/toggle key codes to brightness changes,
4. writes to `/sys/class/leds/spi::kbd_backlight/brightness`,
5. saves and restores the last brightness under `/var/lib/macbook-kbd-backlight/`.

It has no dependency on a desktop environment or libinput bindings.

### 2.6 Missing regulatory database and HDA runtime power save

Post-repair scan findings:

- `cfg80211` logged `failed to load regulatory.db`; the `wireless-regdb` package was not installed.
- `/sys/module/snd_hda_intel/parameters/power_save` was `1`, which can stop the codec after idle and is a known trap on these machines.
- Bluetooth logged `BCM: firmware Patch file not found` for `brcm/BCM.hcd`. On BCM4350C0 this is cosmetic: the chip runs from internal ROM, and BlueZ showed a powered controller with normal profiles. Installing a generic `BCM.hcd` can break Bluetooth, so no patch file is installed.
- `iTCO_wdt` and DMAR messages are benign firmware quirks.

## 3. Design decisions

### 3.1 One script, explicit model detection

The script reads DMI product name and selects model-specific camera handling. The audio fix is common to both models; upstream explicitly lists both MacBook9,1 and MacBook10,1 as supported.

### 3.2 DKMS for all installed kernels

Building only for the running kernel is fragile. Void can have multiple installed kernels and the GRUB default can differ from `uname -r` after reboot.

The script therefore:

1. installs the DKMS source,
2. iterates over `/lib/modules/*/build`,
3. builds and installs a module for every kernel with headers.

Build failures for non-running kernels are warnings; failure for the running kernel is fatal.

### 3.3 RAM-aware hibernation sizing

The script reads `MemTotal` from `/proc/meminfo`:

```text
swapfile size = RAM + 512 MiB
image cap     = 2 GiB if RAM <= ~12 GiB
              = 4 GiB if RAM >  ~12 GiB
```

Examples:

| RAM | Swapfile | Image cap |
| --- | --- | --- |
| 8 GiB | ~8.5 GiB | 2 GiB |
| 16 GiB | ~16.5 GiB | 4 GiB |

The cap is applied through `/sys/power/image_size` and persisted in `/etc/rc.local`. It reduces hibernation write time while leaving enough swap space for the compressed image.

### 3.4 Bootloader and filesystem detection

Resume requires kernel parameters and a resume-aware initramfs.

Bootloader support:

- GRUB: edits `GRUB_CMDLINE_LINUX_DEFAULT` and regenerates `grub.cfg`.
- Limine: appends resume parameters to `cmdline=` entries.
- systemd-boot: appends resume parameters to `options` lines.

Filesystem support:

- ext4: `resume_offset` from `filefrag -v /swapfile`.
- btrfs: `resume_offset` from `btrfs inspect-internal map-swapfile -r /swapfile`.

Initramfs support:

- dracut: adds `resume` module and rebuilds installed initramfs images.
- mkinitcpio: adds the `resume` hook and rebuilds all presets.

### 3.5 Hibernate module hooks

Hibernate still exercises device freeze/thaw callbacks. On this hardware, problematic modules are unloaded before the image is written and reloaded after resume:

```text
applespi
spi_pxa2xx_platform
spi_pxa2xx_core
applesmc
brcmfmac_wcc
brcmfmac
brcmutil
hci_uart
facetimehd
```

The hooks are installed under the detected session manager:

- `/etc/elogind/system-sleep/90-macbook-hibernate`
- or `/etc/systemd/system-sleep/90-macbook-hibernate`

The audio driver is intentionally not unloaded: PR #62 restores the CS4208 amplifiers on S4 resume.

### 3.6 Keyboard backlight as a runit service

A runit service is used instead of a desktop autostart entry because Void’s minimal niri session has no GNOME/KDE-style keyboard illumination handler. The daemon is root-owned so it can write the sysfs LED, but it reads only input events and writes only the brightness file.

## 4. Script flow

1. Re-exec with `sudo`.
2. Validate Void Linux and DMI model.
3. Detect kernel, RAM, root filesystem, bootloader, initramfs generator, and session manager.
4. Install required packages.
5. Create a timestamped backup in `/root/macbook12-fix-backup-*`.
6. Install the CS4208 audio driver and WirePlumber soft-mixer config; disable HDA runtime power save and install `wireless-regdb`.
7. Install the model-specific FaceTimeHD driver and Apple firmware.
8. Install the keyboard-backlight hotkey daemon as a runit service.
9. Configure the swapfile, resume parameters, initramfs, sleep hooks, and lid action.
10. Install a one-time post-boot runit helper that saves ALSA state and writes verification output.
11. Print the reboot instruction.

## 5. Verification

After reboot:

```sh
cat /var/log/macbook12-fix.log
cat /var/log/macbook-hibernate.log
```

Audio:

```sh
modinfo -F filename snd_hda_codec_cs420x
wpctl status
speaker-test -c2 -t wav -l1
amixer -c0
cat /sys/module/snd_hda_intel/parameters/power_save
iw reg get | head
```

Expected driver path is under `/lib/modules/<kernel>/.../extra/` or `updates/dkms/`. Expected `power_save` is `0`.

Camera:

```sh
ls -l /dev/video0
v4l2-ctl --list-devices
v4l2-ctl -d /dev/video0 --list-formats-ext
v4l2-ctl -d /dev/video0 --stream-mmap=3 --stream-count=30 --stream-to=/dev/null
sudo dmesg | grep -Ei 'facetimehd|S2ISP|CH_INFO|sensor ids|set file|CROP|wake'
```

Expected firmware string:

```text
S2ISP-01.55.00
```

Expected sensor:

```text
sensor ids 0005/9774
```

Keyboard backlight:

```sh
sv status macbook-kbd-backlight
cat /sys/class/leds/spi::kbd_backlight/brightness
cat /var/lib/macbook-kbd-backlight/brightness
cat /var/log/macbook-kbd-backlight.log
```

Press F5/F6 and confirm the brightness value changes by 32 per press.

Hibernate:

```sh
cat /sys/power/state
cat /sys/power/disk
cat /sys/power/image_size
cat /sys/power/resume
cat /sys/power/resume_offset
cat /proc/swaps
loginctl show-session --property=CanHibernate
```

Test manually with:

```sh
sudo sync
sudo loginctl hibernate
```

Wake with the power button. If the session returns and `uptime` did not reset, resume worked. After that, close and open the lid to test the real trigger.

## 6. Troubleshooting

### Speakers still silent

- Confirm the DKMS module is loaded, not the in-tree module:
  `modinfo -F filename snd_hda_codec_cs420x`.
- Check that the WirePlumber rule references the correct `device.name`.
- Run `amixer -c0 sset Master 100% unmute` and `sudo alsactl store`.
- Avoid runtime codec power save if audio dies seconds after idle:
  `/sys/module/snd_hda_intel/parameters/power_save`.

### Camera not detected

- Check `/var/log/macbook12-fix.log` for firmware SHA failures.
- Check `dmesg` for `No wake signal`.
- If that appears, stop reloading modules and cold reboot; the ISP can remain wedged.
- For MacBook9,1, verify `blacklist bdc_pci` is active.
- For MacBook10,1, verify the neron82 patch was applied to the pinned 805d8654 tree.

### Keyboard backlight keys do nothing

- Verify the service is running: `sudo sv status macbook-kbd-backlight`.
- Check `/var/log/macbook-kbd-backlight.log` for a `listening on /dev/input/eventN` line.
- Confirm the keys are seen with `libinput debug-events --device /dev/input/eventN`.
- Confirm `/sys/class/leds/spi::kbd_backlight/brightness` can be written manually.
- If `bdc_pci` claims the keyboard device, verify the blacklist is active and reboot.

### Hibernate does not resume

- Check `/var/log/macbook-hibernate.log` for pre/post hooks.
- Check `/sys/power/resume` and `/sys/power/resume_offset`.
- Verify the bootloader command line contains `resume=` and `resume_offset=`.
- Verify the initramfs contains the resume module:
  - dracut: `sudo lsinitrd /boot/initramfs-<kernel>.img | grep resume`
- With GRUB, temporarily append `noresume` to boot normally if resume hangs at boot.

### Lid close does nothing

- Verify `/etc/elogind/logind.conf.d/90-macbook-hibernate.conf` or the systemd equivalent.
- Check `loginctl` capability output for the active session.
- Applications can inhibit sleep; check `elogind-inhibit --list` or `systemd-inhibit --list`.

## 7. Rollback

The script creates a timestamped backup directory. To remove only the DKMS modules:

```sh
sudo dkms remove -m macbook12-audio-driver -v 0.1 --all
sudo dkms remove -m facetimehd -v 0.7.0.1 --all
```

FaceTimeHD master on MacBook9,1 may install as version `0.7.0.2`; check `dkms status` before removing.

To restore configuration:

1. Copy files from the backup directory back to their original paths.
2. Remove `/swapfile` from `/etc/fstab` and disable swap if no longer wanted.
3. Remove `/etc/dracut.conf.d/90-hibernate.conf` or the mkinitcpio resume hook.
4. Remove the sleep and logind drop-ins.
5. Disable and remove the keyboard-backlight service:
   ```sh
   sudo rm /var/service/macbook-kbd-backlight
   sudo rm -rf /etc/sv/macbook-kbd-backlight /usr/lib/macbook-kbd-backlight
   ```
6. Regenerate bootloader config and initramfs.
7. Reboot.

## 8. Legal note

The installer downloads Apple’s public Boot Camp ESD package and extracts camera firmware locally. Apple’s Boot Camp license may not expressly permit this use. Do not redistribute the extracted firmware files. The repository contains no Apple firmware blobs.
