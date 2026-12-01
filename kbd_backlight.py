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
