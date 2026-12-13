# Heltec V4

> **Untested on hardware.** This build compiles, and nobody has run it on this board.

Build env: `heltec_v4` (`cd firmware/mcu && pio run -e heltec_v4`). Pins come from meshtastic/firmware @ 771efca, `variants/esp32s3/heltec_v4 and src/mesh/LoRaFEMInterface.cpp`.

From `firmware/mcu`, flash with `pio run -e heltec_v4 -t upload`. If several serial devices are attached, select this board explicitly with `--upload-port PORT`. Close any serial monitor before uploading. The phone app connects over Bluetooth, as on the nRF boards. Each pairing uses a new random key, shown on the screen or printed on the USB serial console (`ble pin <6 digits>` sets a fixed key). Built, not yet tried on this board.

Fit the antenna first, then type `tx on`: a fresh board only receives until you do. The PRG button turns the screen page (or wakes a dark screen). It does not start an SOS: it shares a line with the USB serial chip, so an open serial terminal can hold it down. Start an SOS from the app or with `sos`. GPS is not used yet.

This board has an amplifier after the radio chip. `power` sets the level at the antenna port using Meshtastic's gain tables, which nobody has measured for GhostWave. Output stays capped at 22 dBm.

## After an interrupted upload

Reconnect this board over USB, select its serial port again, then rerun the same `heltec_v4` upload command. If the port does not appear, use the manufacturer's download-mode procedure for the exact PCB revision. After upload, open `pio device monitor --port PORT --baud 115200` and run `status` to check the running firmware before a radio test.

The battery level shows on the screen and in the app (read through the board's voltage divider; percentages are approximate).
