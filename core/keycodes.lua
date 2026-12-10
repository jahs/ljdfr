-- Linux key codes by name (include/uapi/linux/input-event-codes.h): the
-- keys themes may send. Pure data. The host enables exactly these on
-- its virtual keyboard, and the runtime refuses any other code.
return {
  KEY_ESC = 1, KEY_TAB = 15, KEY_ENTER = 28, KEY_SPACE = 57,
  KEY_LEFTCTRL = 29, KEY_LEFTSHIFT = 42, KEY_LEFTALT = 56, KEY_LEFTMETA = 125,
  KEY_RIGHTCTRL = 97, KEY_RIGHTSHIFT = 54, KEY_RIGHTALT = 100, KEY_RIGHTMETA = 126,
  KEY_F1 = 59, KEY_F2 = 60, KEY_F3 = 61, KEY_F4 = 62, KEY_F5 = 63,
  KEY_F6 = 64, KEY_F7 = 65, KEY_F8 = 66, KEY_F9 = 67, KEY_F10 = 68,
  KEY_F11 = 87, KEY_F12 = 88,
  KEY_MUTE = 113, KEY_VOLUMEDOWN = 114, KEY_VOLUMEUP = 115,
  KEY_NEXTSONG = 163, KEY_PLAYPAUSE = 164, KEY_PREVIOUSSONG = 165,
  KEY_BRIGHTNESSDOWN = 224, KEY_BRIGHTNESSUP = 225,
  KEY_KBDILLUMDOWN = 229, KEY_KBDILLUMUP = 230,
}
