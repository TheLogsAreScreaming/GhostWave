// Firmware updates over the client link (docs/CLIENT_PROTOCOL.md §11): the
// board's side. Only the ESP32 boards have it. Their flash holds two firmware
// slots, an update is written to the one not running, and the boot loader
// goes back to the old firmware if the new one never confirms itself.
//
// The nRF52 boards have one slot and a boot loader that takes unsigned images
// from anyone in range (docs/hardware/BLE_FIRMWARE_UPDATE.md), so they update
// over USB only and updateSink() is null there.
#pragma once

#include <cstdint>

#include "ghostwave/firmware_update.h"

namespace gw {
namespace mcu {

// Where an update is written, or null on a board that can't take one.
gw::client::UpdateSink* updateSink();

// Call from loop(). A firmware started for the first time after an update is
// on trial: once it has run for a while with a working radio it is confirmed
// and kept. One whose radio does not start goes back to the old firmware at
// once; one that crashes first is rolled back by the boot loader.
void confirmFirmware(uint64_t nowMs, bool radioOk);

// True while this firmware is still on trial (for the `stats` line).
bool firmwareOnTrial();

}  // namespace mcu
}  // namespace gw
