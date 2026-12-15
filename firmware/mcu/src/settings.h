// Node settings, persisted in NVS on the ESP32 (Preferences, namespace "gw",
// settings.cpp) and in a LittleFS file in internal flash on the nRF52
// (settings_nrf52.cpp).
#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <string>

#include "ghostwave/crypto.h"
#include "region.h"

namespace gw {
namespace mcu {

using Key32 = std::array<uint8_t, kKeySize>;

constexpr size_t kMaxStoredPeers = 32;

struct PeerKey {
  uint32_t id;
  Key32 pub;
};

struct Settings {
  uint32_t nodeId = 0;
  Key32 secret{};               // Ed25519 seed if edIdentity, else X25519 secret
  bool edIdentity = false;      // fresh boards: Ed25519, node ID from the key, sends IDENT
  std::string name;             // IDENT name, up to kIdentNameMax bytes; Ed25519 only
  bool havePsk = false;
  Key32 psk{};                  // channel key
  bool fixedPos = false;        // stored position (boards without GPS, or no fix yet)
  double lat = 0, lon = 0;
  int8_t outputDbm = 0;         // at the antenna port, before the board cap
  float freqMHz = 0;
  Region region = Region::Us915;
  bool responder = false;
  bool requireEnc = false;
  bool txOn = true;             // false on a fresh board until `tx on`; see txGateOpen
  bool bleOn = true;            // advertise the BLE client link (every board with GW_HAS_BLE)
  size_t peerCount = 0;
  std::array<PeerKey, kMaxStoredPeers> peers{};
};

// Loads everything; on first boot creates and saves an Ed25519 identity and the
// node ID derived from it. A board set up before Ed25519 keeps its X25519 key
// and its factory-derived node ID: replacing them would change its address.
// False if storage fails.
bool loadSettings(Settings& s);
// Whether loadSettings found none and created them: this is GhostWave's first boot here.
bool settingsWereFresh();

bool saveFixedPos(const Settings& s);
bool savePsk(const Settings& s);
bool saveRadio(const Settings& s);   // power, frequency and region
bool saveFlags(const Settings& s);
bool saveBle(const Settings& s);
// The Bluetooth pairing key. Empty, the default: a new random passkey for each
// pairing, shown on the board's screen and the serial console (LE Secure
// Connections). 6 digits: that fixed key, set with `ble pin` or from the app,
// for boards without a screen that must pair away from a computer (legacy
// pairing, weaker). Kept in its own file so that adding it did not change the
// settings format boards already have saved. Boards that saved no key used to
// pair with a public fixed key; they now pair with a random one.
void loadBlePin(char out[7]);       // the saved key, or "" (random per pairing)
bool saveBlePin(const char* pin);   // 6 digits, or "" to go back to random
bool blePinValid(const char* pin);  // exactly 6 digits
bool saveName(const Settings& s);
// Device settings from the app (protocol 1.11), stored apart from Settings so
// the format boards already saved stays as it is.
struct DeviceSettings {
  uint32_t screenOffS = 600;   // screen goes off this long after the last event; 0 = never
  bool leds = true;            // status LEDs
  bool buttonSos = true;       // holding the button starts an SOS (where the board allows it)
};
void loadDevice(DeviceSettings& d);   // defaults when none saved
bool saveDevice(const DeviceSettings& d);
// Copies the stored identity secret: Settings::secret is wiped after boot.
bool loadIdentitySeed(Key32& out);
// msg_id high-water mark for encrypted frames (DESIGN §9.1): the router saves
// it before using any msg_id below it, so a restart never reuses an AEAD nonce.
// 0 = none saved (a random start). Kept apart from Settings, like the BLE PIN.
uint32_t loadMsgIdLimit();
bool saveMsgIdLimit(uint32_t limit);
// Adds or replaces `id`'s key. False when kMaxStoredPeers are already held.
bool savePeer(Settings& s, uint32_t id, const Key32& pub);

// Hardware RNG (ESP32: with the RF-independent entropy source switched on;
// nRF52: the RNG peripheral, through the SoftDevice once it is running).
void secureRandom(uint8_t* out, size_t n);

// Fills s.secret with a new Ed25519 seed and s.nodeId with its node ID, retrying
// the rare key whose ID is reserved (DESIGN §3).
inline void newEdIdentity(Settings& s) {
  uint8_t pub[kKeySize];
  do {
    secureRandom(s.secret.data(), s.secret.size());
    ed25519Public(s.secret.data(), pub);
    s.nodeId = nodeIdOf(pub);
  } while (!nodeIdUsable(s.nodeId));
  s.edIdentity = true;
}

}  // namespace mcu
}  // namespace gw
