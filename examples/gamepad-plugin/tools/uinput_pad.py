#!/usr/bin/env python3
"""One virtual gamepad for the gamepad-plugin example (labelle-assembler#953).

Creates a real kernel input device through /dev/uinput, presses and
releases the bottom face button, then removes the pad:

  t=0    create "Labelle CI Pad" (045e:028e, Xbox 360 ids)
  t=2    press BTN_SOUTH        -> right_face_down
  t=2.5  release it
  t=4    destroy the pad        -> disconnect

Start the game first: the run lasts 12 s of game time, so the whole
sequence lands inside it. Needs root (or a uinput udev rule) and
python3-evdev. The pad has BTN_GAMEPAD-class keys and ABS axes, so udev
tags it ID_INPUT_JOYSTICK=1, which the plugin's evdev source, GLFW and
labelle-core's evdev fallback all look for. Same capabilities as
labelle-gamepad's tools/uinput_feeder.py.
"""
import time

from evdev import AbsInfo, UInput, ecodes as e

STICK = AbsInfo(value=0, min=-32768, max=32767, fuzz=16, flat=128, resolution=0)
TRIGGER = AbsInfo(value=0, min=0, max=255, fuzz=0, flat=0, resolution=0)
HAT = AbsInfo(value=0, min=-1, max=1, fuzz=0, flat=0, resolution=0)

CAPS = {
    e.EV_KEY: [
        e.BTN_SOUTH, e.BTN_EAST, e.BTN_NORTH, e.BTN_WEST,
        e.BTN_TL, e.BTN_TR, e.BTN_SELECT, e.BTN_START,
        e.BTN_MODE, e.BTN_THUMBL, e.BTN_THUMBR,
    ],
    e.EV_ABS: [
        (e.ABS_X, STICK), (e.ABS_Y, STICK),
        (e.ABS_RX, STICK), (e.ABS_RY, STICK),
        (e.ABS_Z, TRIGGER), (e.ABS_RZ, TRIGGER),
        (e.ABS_HAT0X, HAT), (e.ABS_HAT0Y, HAT),
    ],
}


def main():
    ui = UInput(CAPS, name="Labelle CI Pad", vendor=0x045E, product=0x028E,
                version=0x0110, bustype=e.BUS_USB)
    print(f"feeder: created Labelle CI Pad at {ui.device.path}", flush=True)
    time.sleep(2)
    ui.write(e.EV_KEY, e.BTN_SOUTH, 1)
    ui.syn()
    print("feeder: BTN_SOUTH down", flush=True)
    time.sleep(0.5)
    ui.write(e.EV_KEY, e.BTN_SOUTH, 0)
    ui.syn()
    print("feeder: BTN_SOUTH up", flush=True)
    time.sleep(1.5)
    ui.close()
    print("feeder: pad destroyed", flush=True)


if __name__ == "__main__":
    main()
