# Changelog

Release notes list the merged PRs (scripts/release.py). This file records changes users must act on.

## Firmware 0.1.0-dev.21

Released for ESP32 boards only. The nRF52 boards stay on 0.1.0-dev.20 until this pairing change has run on
one of them; dev.20 already pairs securely there unless a fixed key is set with `ble pin`.

### Bluetooth pairing: LE Secure Connections only

- Every Bluetooth pairing is now LE Secure Connections with MITM protection, on ESP32 (NimBLE) and nRF52
  (SoftDevice) boards, with a random key per pairing (the default) or a fixed key set with `ble pin`.
  Legacy pairing, whose key can be cracked from a recording of the pairing, is refused. Before this, a
  fixed key forced legacy pairing.
- New console command `ble pin new`: makes a random fixed key, saves it and prints it. `ble pin` shows the
  current key. The public keys `654321` and `123456` are refused as fixed keys, by the console, by
  `Settings.ble_pin` and by the app.

### Migration

- A board whose saved fixed key is `654321` (the default until dev.19) or `123456` gets a new random fixed
  key at its first boot on this firmware. The serial console prints it (`BLE: the saved pairing key was a
  public one; replaced with NNNNNN`), `ble pin` shows it, and the screen shows it while pairing.
- Phones bonded by legacy pairing (every pairing on dev.19 and older, and fixed-key pairings on dev.20)
  are refused at their next connection, and the node deletes their bond. Remove the node from the phone's
  Bluetooth list and pair again. Phones paired with a random key on dev.20 keep working.
- Details: docs/CLIENT_PROTOCOL.md §7.
