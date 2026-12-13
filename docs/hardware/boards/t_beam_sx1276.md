# LilyGO T-Beam (SX1276 version)

> **Untested on hardware.** This build compiles, and nobody has run it on this board.

Build env: `t_beam_sx1276` (`cd firmware/mcu && pio run -e t_beam_sx1276`). Pins come from meshtastic/firmware @ 771efca, `variants/esp32/tbeam and src/Power.cpp`.

Flash with `pio run -t upload`. The phone app connects over Bluetooth, as on the nRF boards. Each pairing uses a new random key, shown on the screen or printed on the USB serial console (`ble pin <6 digits>` sets a fixed key). Built, not yet tried on this board.

Fit the antenna first, then type `tx on`: a fresh board only receives until you do. The middle button: press it to turn the screen page, hold it 3 seconds to start an SOS, double-press to stop it. On T-Beam 1.1 the extra LED blinks every 5 seconds. GPS is not used yet: it needs the power chip switched on for it.

For T-Beams with an AXP192 or AXP2101 power chip. The SX1276 is limited to 17 dBm here. Whether it talks to SX1262 boards has not been tested. GPS is not used.

The battery level shows on the screen and in the app, read by the power chip.
