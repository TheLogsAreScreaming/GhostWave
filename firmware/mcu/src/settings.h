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
// pairing, shown on the board's screen and the serial console. 6 digits: that
// fixed key, set with `ble pin` or from the app, for boards without a screen
// that must pair away from a computer. Either way pairing is LE Secure
// Connections with MITM protection; no board does legacy pairing. Kept in its
// own file so that adding it did not change the settings format boards already
// have saved. Boards that saved no key used to pair with the public key 654321;
// they now pair with a random one, and a saved public key is rotated at boot.
void loadBlePin(char out[7]);       // the saved key, or "" (random per pairing)
bool saveBlePin(const char* pin);   // 6 digits, or "" to go back to random
bool blePinValid(const char* pin);  // exactly 6 digits
// Keys that are published: 654321 (the default until dev.19) and NimBLE's
// default 123456. Never accepted as a fixed key; rotated at boot if saved.
inline bool blePinPublic(const char* pin) {
  if (!pin) return false;
  const char* const kPublic[] = {"654321", "123456"};
  for (const char* k : kPublic) {
    int i = 0;
    while (i < 6 && pin[i] == k[i]) ++i;
    if (i == 6 && pin[6] == 0) return true;
  }
  return false;
}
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

// A new random fixed pairing key: 6 digits, uniform over 000000..999999
// (rejection sampling, so no modulo bias), never a public one.
inline void newBlePin(char out[7]) {
  uint32_t v;
  do {
    uint8_t b[4];
    secureRandom(b, sizeof b);
    v = (static_cast<uint32_t>(b[0]) << 24 | static_cast<uint32_t>(b[1]) << 16 | static_cast<uint32_t>(b[2]) << 8 |
         b[3]) & 0xFFFFFu;   // 20 bits: 0..1048575
    if (v < 1000000u) {
      for (int i = 5; i >= 0; --i, v /= 10) out[i] = static_cast<char>('0' + v % 10);
      out[6] = 0;
      if (!blePinPublic(out)) return;
    }
  } while (true);
}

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
