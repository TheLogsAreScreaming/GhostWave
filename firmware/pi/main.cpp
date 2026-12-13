// ghostwaved: GhostWave node daemon for a Raspberry Pi with the Backcountry
// Signal HAT (E22P-915M30S / SX1262 + MAX-M10S GPS), or for any Linux/macOS
// host with the UDP virtual radio (pi/radio_udp.cpp).
//
// Usage: sudo ./ghostwaved [--id HEX] [--name NAME] [--freq MHz] [--power dBm]
//                          [--gps /dev/serial0] [--lat L --lon L]  (fixed position, no GPS)
//                          [--nmea FILE]      (NMEA from a file or FIFO, followed like tail -f)
//                          [--key FILE] [--psk FILE] [--peers FILE] [--legacy-x25519]
//                          [--require-enc] [--require-beacon-mac] [--responder]
//                          [--require-ack-mac]  (refuse receipts without a MAC, as
//                          older nodes send them: DESIGN §9.1.2)
//        ./ghostwaved --radio udp [--mcast 239.77.0.1:47700] [--vif ADDR] [--vtx-dbm 24]
//                     [--vgain 2] [--vfade 5] [--vlog] [--vseed N] ...   (virtual radio, no hardware;
//                     --vseed fixes its fading and capture draws, testing only)
//        [--beacon-min-s N] [--beacon-max-s N]   testing only: never beacon more
//                     often than every N s (default 60) / a stationary node
//                     beacons at least every N s (default 900). vmesh_lan.sh
//                     uses a short max.
//        [--client-tcp [HOST:]PORT]   app link (docs/CLIENT_PROTOCOL.md); off by
//                     default, HOST defaults to 127.0.0.1. Any other host lets
//                     every machine that can reach it drive this node, so such a
//                     link needs a PIN: made on first use, printed, and kept in
//                     <key file>.pin (mode 600).
//        [--client-pin PIN]  require this PIN (4-16 digits) on the client link,
//                     on loopback too. The link is encrypted: docs/CLIENT_PROTOCOL.md §7.
//        [--rng-seed N]  testing only: fix the router's random source (timing
//                     jitter), to replay a virtual-mesh run. Default: the OS.
// <key file>.msgid holds the msg_id high-water mark for encrypted frames
// (DESIGN §9.1); deleting it while keeping the key risks reusing a nonce.
// stdin commands:  send <hex-id> <text> | known <hex-id> <lat> <lon> | stats | pos
//                  keys | peer [<hex-id>] <hex-pubkey> | ident <hex-id>
//                  sos <text> | sosstop | sosack <hex-id>
//
// Identity (DESIGN §3, §4.5): --key holds an Ed25519 seed as "ed25519:<64 hex>".
// It is created with mode 600 if missing. Default /var/lib/ghostwave/identity.key.
// The node ID is nodeIdOf(public key), so --id is optional and must match it.
// --name (up to 9 bytes) goes out in our IDENT broadcasts. A name set from the
// app (SetName) is kept in <key file>.name and used when --name is not given.
// Group channels joined from the app are kept in <key file>.channels (mode 600).
//
// Older key files hold a bare X25519 secret (64 hex chars or 32 raw bytes). The
// daemon refuses them: move the file aside to make an Ed25519 identity, which
// gives a new node ID, or run with --legacy-x25519. That mode keeps the old key
// and --id, learns peers from IDENT, but cannot send one.
//
// Other key files (DESIGN §9.1):
//   --psk    optional channel key, 64 hex chars or 32 raw bytes. Generate: openssl rand -hex 32
//   --peers  optional "<hex-id> <hex-pubkey>" lines ('#' comments), as printed
//            by the `keys` command on the other node. A bare key is Ed25519 and
//            must hash to the ID; prefix "x25519:" for a legacy node's key.
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <sys/stat.h>
#include <termios.h>
#include <unistd.h>

#include <array>
#include <cctype>
#include <cerrno>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <iostream>
#include <map>
#include <memory>
#include <sstream>
#include <string>

#include "beacon_timing.h"
#include "channel_store.h"
#include "client_link.h"
#include "host_radio.h"
#include "ghostwave/crypto.h"
#include "ghostwave/router.h"

uint64_t nowMs() {
  using namespace std::chrono;
  return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}

namespace {

#ifdef GHOSTWAVE_HAVE_E22P
constexpr const char* kDefaultRadio = "e22p";
#else
constexpr const char* kDefaultRadio = "udp";
#endif

struct Options {
  uint32_t id = 0;
  std::string name;
  std::string radio = kDefaultRadio;
  E22pOptions e22p;
  UdpOptions udp;
  std::string gpsDev = "/dev/serial0";
  std::string nmeaFile;
  double lat = 0, lon = 0;
  bool fixedPos = false;
  std::string keyFile = "/var/lib/ghostwave/identity.key";
  std::string pskFile, peersFile;
  bool requireEnc = false, requireBeaconMac = false, responder = false, legacyX25519 = false;
  bool requireAckMac = false;
  std::string clientTcp;   // empty = no client link
  std::string clientPin;   // empty = automatic: required unless on loopback
  uint32_t beaconMinS = 0, beaconMaxS = 0;   // 0 = Config defaults
  uint64_t rngSeed = 0;    // 0 = from the OS random source; set only to replay a test run
};

using Key32 = std::array<uint8_t, gw::kKeySize>;

uint32_t machineId() {
  std::ifstream f("/etc/machine-id");
  std::string s;
  std::getline(f, s);
  if (s.empty()) return 0x12345678;
  return gw::crc32c(reinterpret_cast<const uint8_t*>(s.data()), s.size());
}

// A file or FIFO of NMEA sentences instead of the GPS UART. Reads at EOF
// return 0, so lines appended later are still picked up.
int openNmeaFile(const std::string& path) {
  return open(path.c_str(), O_RDONLY | O_NONBLOCK);
}

int openGps(const std::string& dev) {
  int fd = open(dev.c_str(), O_RDONLY | O_NOCTTY | O_NONBLOCK);
  if (fd < 0) return -1;
  termios t{};
  tcgetattr(fd, &t);
  cfmakeraw(&t);
  cfsetispeed(&t, B9600);   // MAX-M10S factory default
  cfsetospeed(&t, B9600);
  tcsetattr(fd, TCSANOW, &t);
  return fd;
}

std::string toHex(const uint8_t* p, size_t n) {
  static const char* d = "0123456789abcdef";
  std::string s;
  for (size_t i = 0; i < n; ++i) {
    s += d[p[i] >> 4];
    s += d[p[i] & 15];
  }
  return s;
}

int hexNibble(char c) {
  if (c >= '0' && c <= '9') return c - '0';
  if (c >= 'a' && c <= 'f') return c - 'a' + 10;
  if (c >= 'A' && c <= 'F') return c - 'A' + 10;
  return -1;
}

bool fromHex(const std::string& s, uint8_t* out, size_t n) {
  if (s.size() != 2 * n) return false;
  for (size_t i = 0; i < n; ++i) {
    int hi = hexNibble(s[2 * i]), lo = hexNibble(s[2 * i + 1]);
    if (hi < 0 || lo < 0) return false;
    out[i] = static_cast<uint8_t>(hi << 4 | lo);
  }
  return true;
}

// Prefix of an Ed25519 identity file. A bare key is a legacy X25519 secret.
const char kSeedTag[] = "ed25519:";
const char kX25519Tag[] = "x25519:";

bool startsWith(const std::string& s, const char* prefix) {
  return s.compare(0, std::strlen(prefix), prefix) == 0;
}

bool parseId(const std::string& s, uint32_t& id) {
  if (s.empty() || s.size() > 8) return false;
  char* end = nullptr;
  id = static_cast<uint32_t>(std::strtoul(s.c_str(), &end, 16));
  return *end == '\0' && id != 0;
}

// Reads a 32-byte key. With an empty tag: exactly 32 raw bytes, or 64 hex
// chars plus optional whitespace. With a tag: the tag, then 64 hex chars. The
// file buffer is wiped before returning.
bool readKeyFile(const std::string& path, Key32& key, const char* tag = "") {
  int fd = open(path.c_str(), O_RDONLY);
  if (fd < 0) return false;
  char buf[160];
  ssize_t n = read(fd, buf, sizeof buf);
  close(fd);
  bool ok = false;
  if (n == static_cast<ssize_t>(gw::kKeySize) && !*tag) {
    std::memcpy(key.data(), buf, gw::kKeySize);
    ok = true;
  } else if (n > 0) {
    std::string hex;
    for (ssize_t i = 0; i < n; ++i)
      if (!std::isspace(static_cast<unsigned char>(buf[i]))) hex += buf[i];
    if (startsWith(hex, tag)) {
      hex.erase(0, std::strlen(tag));   // in place, so no unwiped copy
      ok = fromHex(hex, key.data(), key.size());
    }
    if (!hex.empty()) gw::wipe(&hex[0], hex.size());
  }
  gw::wipe(buf, sizeof buf);
  return ok;
}

bool randomBytes(uint8_t* out, size_t n) {
  int fd = open("/dev/urandom", O_RDONLY);
  if (fd < 0) return false;
  size_t got = 0;
  while (got < n) {
    ssize_t r = read(fd, out + got, n - got);
    if (r <= 0) break;
    got += static_cast<size_t>(r);
  }
  close(fd);
  return got == n;
}

// Makes an Ed25519 seed whose node ID is usable (DESIGN §3). About 1 in 65536
// keys is not, so a few tries are plenty.
bool newSeed(Key32& seed) {
  Key32 pub;
  for (int i = 0; i < 16; ++i) {
    if (!randomBytes(seed.data(), seed.size())) return false;
    gw::ed25519Public(seed.data(), pub.data());
    if (gw::nodeIdUsable(gw::nodeIdOf(pub.data()))) return true;
  }
  return false;
}

// Loads the identity key, creating an Ed25519 seed (mode 600, parent dir 700)
// if the file is missing. Sets `legacy` if the file holds a bare X25519 secret,
// which is an error unless `allowLegacy`.
bool loadIdentity(const std::string& path, bool allowLegacy, Key32& secret, bool& legacy) {
  legacy = false;
  struct stat st{};
  if (stat(path.c_str(), &st) == 0) {
    if (st.st_mode & (S_IRWXG | S_IRWXO))
      std::fprintf(stderr, "warning: %s is readable by others; chmod 600 it\n", path.c_str());
    if (readKeyFile(path, secret, kSeedTag)) {
      if (!allowLegacy) return true;
      gw::wipe(secret.data(), secret.size());
      std::fprintf(stderr, "%s holds an Ed25519 identity; drop --legacy-x25519\n", path.c_str());
      return false;
    }
    if (readKeyFile(path, secret)) {
      legacy = true;
      if (allowLegacy) return true;
      gw::wipe(secret.data(), secret.size());
      std::fprintf(stderr,
                   "%s holds a legacy X25519 key, from before Ed25519 identities (DESIGN §4.5).\n"
                   "Either move it aside so a new Ed25519 identity is made (new node ID; peers\n"
                   "must update their peers files), or run with --legacy-x25519 to keep it\n"
                   "(this node then cannot send IDENT).\n",
                   path.c_str());
      return false;
    }
    std::fprintf(stderr, "bad identity key in %s (want %s and 64 hex chars)\n", path.c_str(), kSeedTag);
    return false;
  }
  if (allowLegacy) {
    std::fprintf(stderr, "--legacy-x25519 needs an existing key file; %s is missing\n", path.c_str());
    return false;
  }
  size_t slash = path.rfind('/');
  if (slash != std::string::npos && slash > 0) mkdir(path.substr(0, slash).c_str(), 0700);
  if (!newSeed(secret)) {
    std::fprintf(stderr, "cannot read /dev/urandom\n");
    return false;
  }
  int fd = open(path.c_str(), O_WRONLY | O_CREAT | O_EXCL, 0600);
  if (fd < 0) {
    std::fprintf(stderr, "cannot create %s: %s\n", path.c_str(), std::strerror(errno));
    gw::wipe(secret.data(), secret.size());
    return false;
  }
  fchmod(fd, 0600);   // in case the umask was odd
  std::string hex = kSeedTag + toHex(secret.data(), secret.size()) + "\n";
  bool ok = write(fd, hex.data(), hex.size()) == static_cast<ssize_t>(hex.size());
  ok = (fsync(fd) == 0) && ok;
  close(fd);
  gw::wipe(&hex[0], hex.size());
  if (!ok) {
    std::fprintf(stderr, "cannot write %s\n", path.c_str());
    unlink(path.c_str());
    gw::wipe(secret.data(), secret.size());
    return false;
  }
  std::fprintf(stderr, "generated new Ed25519 identity %s\n", path.c_str());
  return true;
}

// Pins a peer key. `pubHex` is an Ed25519 key, which must hash to the ID, or
// "x25519:" and a legacy node's key. An empty `idHex` takes the ID from the
// Ed25519 key. Fills `err` on failure.
// Ed25519 keys of peers pinned this run (ListContacts reports them).
std::map<uint32_t, Key32> g_edKeys;

bool addPeer(gw::Router& r, const std::string& idHex, const std::string& pubHex, std::string& err,
             uint32_t* idOut = nullptr) {
  uint32_t id = 0;
  if (!idHex.empty() && !parseId(idHex, id)) {
    err = "bad id (want up to 8 hex digits)";
    return false;
  }
  uint8_t pub[gw::kKeySize], xPub[gw::kKeySize];
  bool x25519 = startsWith(pubHex, kX25519Tag);
  if (!fromHex(x25519 ? pubHex.substr(std::strlen(kX25519Tag)) : pubHex, pub, sizeof pub)) {
    err = "bad key (want 64 hex chars, or x25519: and 64 hex chars)";
    return false;
  }
  if (x25519) {
    if (!id) {
      err = "an x25519: key needs its node id";
      return false;
    }
    std::memcpy(xPub, pub, sizeof xPub);
  } else {
    uint32_t keyId = gw::nodeIdOf(pub);
    if (!id) id = keyId;
    if (id != keyId || !gw::nodeIdUsable(keyId)) {
      char b[96];
      std::snprintf(b, sizeof b, "Ed25519 key belongs to node %08x, not %08x (legacy key? prefix %s)",
                    keyId, id, kX25519Tag);
      err = b;
      return false;
    }
    gw::ed25519ToX25519(pub, xPub);
  }
  if (r.addPeerKey(id, xPub)) {
    if (x25519) g_edKeys.erase(id);
    else std::memcpy(g_edKeys[id].data(), pub, gw::kKeySize);
    if (idOut) *idOut = id;
    return true;
  }
  err = "key rejected (low-order key, or peer table full)";
  return false;
}

// One "[<hex-id>] <hex-pubkey>" per line; blank lines and '#' comments skipped.
// Returns the number of keys added, or -1 if the file cannot be opened.
int loadPeers(const std::string& path, gw::Router& r) {
  std::ifstream f(path);
  if (!f) return -1;
  std::string line;
  int n = 0, lineNo = 0;
  while (std::getline(f, line)) {
    ++lineNo;
    size_t hash = line.find('#');
    if (hash != std::string::npos) line.erase(hash);
    std::istringstream in(line);
    std::string id, pub, err;
    if (!(in >> id)) continue;
    if (!(in >> pub)) pub.swap(id);
    if (addPeer(r, id, pub, err)) ++n;
    else std::fprintf(stderr, "%s:%d: bad peer line: %s\n", path.c_str(), lineNo, err.c_str());
  }
  return n;
}

// Prints router events, and passes them to the client link if there is one.
class StdoutApp : public gw::AppPort {
 public:
  ClientLink* link = nullptr;
  const ChannelStore* channels = nullptr;

  void onMessage(uint32_t src, uint32_t msgId, const std::vector<uint8_t>& p) override {
    std::printf("MSG from %08x id %08x: %.*s\n", src, msgId, static_cast<int>(p.size()),
                reinterpret_cast<const char*>(p.data()));
    std::fflush(stdout);
    if (link) link->onMessage(src, msgId, p);
  }
  void onDelivered(uint32_t dst, uint32_t msgId, uint8_t proof) override {
    std::printf("DELIVERED to %08x id %08x%s\n", dst, msgId, gw::proofNote(proof, false));
    std::fflush(stdout);
    if (link) link->onDelivered(dst, msgId, proof);
  }
  void onLinkPing(uint32_t node, bool answered, int forwardDbm, int reverseDbm) override {
    if (link) link->onLinkPing(node, answered, forwardDbm, reverseDbm);
  }
  void onTrace(const gw::TraceResult& r) override {
    if (!r.answered) {
      std::printf("trace %08x: no answer (path unknown)\n", r.target);
    } else {
      auto list = [](const std::vector<gw::TraceHop>& v) {
        for (const auto& h : v) {
          std::printf(" -> %08x (%d dBm", h.node, h.rssiDbm);
          if (h.snrQdb != -128) std::printf(", SNR %.2f dB", h.snrQdb / 4.0);
          std::printf(")");
        }
      };
      std::printf("trace %08x: out", r.target);
      list(r.forward);
      std::printf("\n  back");
      list(r.back);
      std::printf("\n");
    }
    std::fflush(stdout);
    if (link) link->onTrace(r);
  }
  void onNeighbor(uint32_t id, const gw::Position& pos, bool isNew) override {
    if (link) link->onNeighbor(id, pos, isNew);
  }
  void onTelemetry(uint32_t id, const gw::Telemetry& t) override {
    if (link) link->onTelemetry(id, t);
  }
  void onSos(const gw::SosInfo& s) override {
    std::printf("SOS from %08x seq %u", s.src, s.seq);
    if (s.pos.valid) std::printf(" at %.6f %.6f", s.pos.lat, s.pos.lon);
    else std::printf(" no fix");
    if (s.accuracy != 0xFF) std::printf(" +-%um", s.accuracy * 4u);
    if (s.battery != 0xFF) std::printf(" batt %u%%", s.battery);
    std::printf(": %s\n", s.text.c_str());
    std::printf("  (ack with: sosack %08x)\n", s.src);
    std::fflush(stdout);
    if (link) link->onSos(s);
  }
  void onSosAck(uint32_t responder, uint16_t seq, uint8_t proof) override {
    std::printf("SOSACK from %08x for seq %u%s\n", responder, seq, gw::proofNote(proof, true));
    std::fflush(stdout);
    if (link) link->onSosAck(responder, seq, proof);
  }
  void onSosCancelled(uint32_t src, uint16_t seq, bool verified) override {
    std::printf("SOS CANCELLED by %08x seq %u%s\n", src, seq, verified ? " (signature checked, alert cleared)"
                                                                         : " (no key to check it: alert kept)");
    std::fflush(stdout);
    if (link) link->onSosCancelled(src, seq, verified);
  }
  void onPeerIdent(uint32_t id, const std::string& name, bool firstSeen) override {
    std::printf("IDENT %s %08x \"%s\"\n", firstSeen ? "new peer" : "renamed", id, printable(name).c_str());
    std::fflush(stdout);
    if (link) link->onPeerIdent(id, name, firstSeen);
  }
  void onChannelMessage(uint32_t chanId, uint32_t src, uint32_t msgId, const std::vector<uint8_t>& p) override {
    const ChannelEntry* e = channels ? channels->byId(chanId) : nullptr;
    std::printf("CHAN #%s from %08x id %08x: %.*s\n", e ? printable(e->name).c_str() : "?", src, msgId,
                static_cast<int>(p.size()), reinterpret_cast<const char*>(p.data()));
    std::fflush(stdout);
    if (link) link->onChannelMessage(chanId, src, msgId, p);
  }
  void onKeyChange(uint32_t id, const uint8_t newEdPub[32], const std::string& name) override {
    std::printf("WARNING: KEY CHANGE for %08x \"%s\": a signed IDENT carries a different key.\n"
                "  Node IDs are key hashes, so this is a forged ID collision or a mistake (DESIGN §9.2).\n"
                "  Still using the old key. To accept the new one: peer %08x %s\n",
                id, printable(name).c_str(), id, toHex(newEdPub, gw::kKeySize).c_str());
    std::fflush(stdout);
    if (link) link->onKeyChange(id, newEdPub, name);
  }

 private:
  // Names come off the air: keep control bytes out of the terminal.
  static std::string printable(const std::string& s) {
    std::string out;
    for (unsigned char c : s) out += (c >= 0x20 && c < 0x7F && c != '"') ? static_cast<char>(c) : '?';
    return out;
  }
};

// Our public key: Ed25519, or X25519 for a --legacy-x25519 node.
struct PubKey {
  Key32 key{};
  bool legacy = false;
};

void handleCommand(const std::string& line, gw::Router& r, HostRadio& radio,
                   const gw::Position& pos, const PubKey& pub) {
  std::istringstream in(line);
  std::string cmd;
  in >> cmd;
  if (cmd == "send") {
    std::string id, text;
    in >> id;
    std::getline(in, text);
    if (!text.empty() && text[0] == ' ') text.erase(0, 1);
    uint32_t dst = std::strtoul(id.c_str(), nullptr, 16);
    if (!r.canSealTo(dst)) {
      r.requestIdent(dst, nowMs());
      std::printf("no key for %08x yet, so nothing was sent (DMs are never sent unencrypted). Asked for its key: try again once \"IDENT\" shows it, or add it with peer.\n", dst);
      return;
    }
    uint32_t mid = r.send(dst, std::vector<uint8_t>(text.begin(), text.end()), nowMs());
    std::printf("queued id %08x -> %08x\n", mid, dst);
  } else if (cmd == "known") {
    std::string id;
    double la, lo;
    in >> id >> la >> lo;
    r.addKnownPosition(std::strtoul(id.c_str(), nullptr, 16), {la, lo, true}, nowMs());
    std::printf("ok\n");
  } else if (cmd == "stats") {
    auto& s = r.stats();
    std::printf("tx %u rx %u bad %u authfail %u delivered %u forwarded %u stored %u air %llums "
                "store %zu nb %zu sos held %zu sent %u heard %u ident tx %u rx %u bad %u keychg %u%s\n",
                s.tx, s.rx, s.rxBad, s.rxAuthFail, s.delivered, s.forwarded, s.stored,
                static_cast<unsigned long long>(s.airMs), r.storeSize(), r.neighborCount(nowMs()),
                r.sosCount(), s.sosTx, s.sosHeard, s.identTx, s.identRx, s.identBad, s.keyChanges,
                r.sosActive() ? " SOS-ACTIVE" : "");
    radio.printStats();
  } else if (cmd == "pos") {
    std::printf("%s %.6f %.6f\n", pos.valid ? "fix" : "nofix", pos.lat, pos.lon);
  } else if (cmd == "keys") {
    // same format as a --peers line, so it can be pasted on the other node
    std::printf("%08x %s%s\n", r.id(), pub.legacy ? kX25519Tag : "",
                toHex(pub.key.data(), pub.key.size()).c_str());
  } else if (cmd == "peer") {
    std::string id, hex, err;
    in >> id >> hex;
    if (hex.empty()) hex.swap(id);
    if (hex.empty()) std::printf("usage: peer [<hex-id>] <hex-pubkey>\n");
    else if (addPeer(r, id, hex, err)) std::printf("ok\n");
    else std::printf("bad peer: %s\n", err.c_str());
  } else if (cmd == "ident") {
    std::string id;
    in >> id;
    uint32_t dst;
    if (!parseId(id, dst)) std::printf("usage: ident <hex-id>\n");
    else if (r.requestIdent(dst, nowMs())) std::printf("asked %08x for its IDENT\n", dst);
    else std::printf("cannot ask: no Ed25519 identity (--legacy-x25519)\n");
  } else if (cmd == "sos") {
    std::string text;
    std::getline(in, text);
    if (!text.empty() && text[0] == ' ') text.erase(0, 1);
    if (r.startSos(text, 0xFF, 0xFF, nowMs()))
      std::printf("SOS on%s, repeating until sosstop\n", text.size() > gw::kSosTextMax ? " (text cut to 60 bytes)" : "");
    else
      std::printf("SOS rate limited, try again in a minute\n");
  } else if (cmd == "sosstop") {
    r.stopSos(nowMs());
    std::printf("SOS off\n");
  } else if (cmd == "sosack") {
    std::string id;
    in >> id;
    uint32_t src;
    if (!parseId(id, src)) std::printf("usage: sosack <hex-id>\n");
    else if (r.ackSos(src, nowMs())) std::printf("acked SOS from %08x\n", src);
    else std::printf("no SOS held from %08x\n", src);
  } else if (!cmd.empty()) {
    std::printf("commands: send <hex-id> <text> | known <hex-id> <lat> <lon> | stats | pos\n"
                "          keys | peer [<hex-id>] <hex-pubkey> | ident <hex-id>\n"
                "          sos <text> | sosstop | sosack <hex-id>\n");
  }
  std::fflush(stdout);
}

}  // namespace

static bool validPin(const std::string& pin) {
  if (pin.size() < 4 || pin.size() > 16) return false;
  for (char c : pin)
    if (c < '0' || c > '9') return false;
  return true;
}

// The client-link PIN in <key file>.pin, created (6 digits, mode 600) if missing.
static bool loadOrCreatePin(const std::string& path, std::string& pin) {
  std::ifstream f(path);
  if (f) {
    std::getline(f, pin);
    while (!pin.empty() && (pin.back() == '\r' || pin.back() == ' ')) pin.pop_back();
    if (!validPin(pin)) {
      std::fprintf(stderr, "bad PIN in %s (want 4 to 16 digits)\n", path.c_str());
      return false;
    }
    return true;
  }
  uint32_t v;
  do {   // rejection sampling: every PIN equally likely
    uint8_t b[4];
    if (!randomBytes(b, sizeof b)) {
      std::fprintf(stderr, "cannot read /dev/urandom\n");
      return false;
    }
    v = b[0] | (b[1] << 8) | (b[2] << 16) | (static_cast<uint32_t>(b[3]) << 24);
  } while (v >= 4294000000u);
  char digits[7];
  std::snprintf(digits, sizeof digits, "%06u", static_cast<unsigned>(v % 1000000));
  pin = digits;
  int fd = open(path.c_str(), O_WRONLY | O_CREAT | O_EXCL, 0600);
  if (fd < 0) {
    std::fprintf(stderr, "cannot create %s\n", path.c_str());
    return false;
  }
  fchmod(fd, 0600);
  std::string body = pin + "\n";
  bool ok = write(fd, body.data(), body.size()) == static_cast<ssize_t>(body.size());
  close(fd);
  if (!ok) std::fprintf(stderr, "cannot write %s\n", path.c_str());
  return ok;
}

// <key file>.name: the node name set from the app. Written atomically, mode 600.
static std::string nameFileOf(const std::string& keyFile) { return keyFile + ".name"; }

static bool readNameFile(const std::string& path, std::string& name) {
  std::ifstream f(path);
  if (!f) return false;
  std::getline(f, name);
  while (!name.empty() && (name.back() == '\r' || name.back() == ' ')) name.pop_back();
  return true;
}

static bool writeNameFile(const std::string& path, const std::string& name) {
  std::string tmp = path + ".tmp";
  int fd = open(tmp.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0600);
  if (fd < 0) return false;
  std::string body = name + "\n";
  bool ok = write(fd, body.data(), body.size()) == static_cast<ssize_t>(body.size());
  ok = fsync(fd) == 0 && ok;
  close(fd);
  if (!ok || rename(tmp.c_str(), path.c_str()) != 0) {
    unlink(tmp.c_str());
    return false;
  }
  return true;
}

// <key file>.msgid: the msg_id high-water mark (DESIGN §9.1), decimal. Sealed
// DATA frames take msg_ids below it, so the AEAD nonce src || msg_id never
// repeats across restarts. Written atomically (fsync, rename) before use.
static std::string msgIdFileOf(const std::string& keyFile) { return keyFile + ".msgid"; }

static uint32_t readMsgIdFile(const std::string& path) {
  std::ifstream f(path);
  unsigned long long v = 0;
  if (!(f >> v) || v == 0 || v > 0xFFFFFFFFull) return 0;
  return static_cast<uint32_t>(v);
}

static bool writeMsgIdFile(const std::string& path, uint32_t limit) {
  std::string tmp = path + ".tmp";
  int fd = open(tmp.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0600);
  if (fd < 0) return false;
  std::string body = std::to_string(limit) + "\n";
  bool ok = write(fd, body.data(), body.size()) == static_cast<ssize_t>(body.size());
  ok = fsync(fd) == 0 && ok;
  close(fd);
  if (!ok || rename(tmp.c_str(), path.c_str()) != 0) {
    unlink(tmp.c_str());
    return false;
  }
  return true;
}

static bool validNodeName(const std::string& name) {
  if (name.size() > gw::kIdentNameMax) return false;
  for (unsigned char c : name)
    if (c < 0x20 || c == 0x7F) return false;
  return true;
}

int main(int argc, char** argv) {
  Options o;
  for (int i = 1; i < argc; ++i) {
    std::string a = argv[i];
    auto next = [&]() -> const char* { return i + 1 < argc ? argv[++i] : ""; };
    if (a == "--id") {
      if (!parseId(next(), o.id)) { std::fprintf(stderr, "bad --id (want up to 8 hex digits)\n"); return 2; }
    }
    else if (a == "--name") o.name = next();
    else if (a == "--radio") o.radio = next();
    else if (a == "--freq") o.e22p.freqMHz = std::atof(next());
    else if (a == "--power") o.e22p.powerDbm = static_cast<int8_t>(std::atoi(next()));
    else if (a == "--gps") o.gpsDev = next();
    else if (a == "--nmea") o.nmeaFile = next();
    else if (a == "--mcast") {
      std::string g = next();
      size_t colon = g.rfind(':');
      if (colon != std::string::npos) {
        o.udp.port = std::atoi(g.c_str() + colon + 1);
        g.erase(colon);
      }
      o.udp.group = g;
    }
    else if (a == "--vif") o.udp.iface = next();
    else if (a == "--vtx-dbm") o.udp.txDbm = static_cast<float>(std::atof(next()));
    else if (a == "--vgain") o.udp.rxGainDb = static_cast<float>(std::atof(next()));
    else if (a == "--vfade") o.udp.fadeSigmaDb = std::atof(next());
    else if (a == "--vlog") o.udp.log = true;
    else if (a == "--vseed") o.udp.chanSeed = std::strtoull(next(), nullptr, 0);
    else if (a == "--lat") { o.lat = std::atof(next()); o.fixedPos = true; }
    else if (a == "--lon") { o.lon = std::atof(next()); o.fixedPos = true; }
    else if (a == "--key") o.keyFile = next();
    else if (a == "--psk") o.pskFile = next();
    else if (a == "--peers") o.peersFile = next();
    else if (a == "--require-enc") o.requireEnc = true;
    else if (a == "--require-beacon-mac") o.requireBeaconMac = true;
    else if (a == "--responder") o.responder = true;
    else if (a == "--require-ack-mac") o.requireAckMac = true;
    else if (a == "--legacy-x25519") o.legacyX25519 = true;
    else if (a == "--rng-seed") o.rngSeed = std::strtoull(next(), nullptr, 0);
    else if (a == "--beacon-min-s" || a == "--beacon-max-s") {
      const char* v = next();
      if (!gw::parseBeaconSeconds(v, a == "--beacon-min-s" ? o.beaconMinS : o.beaconMaxS)) {
        std::fprintf(stderr, "%s needs whole seconds, 1 to %u (got '%s')\n", a.c_str(), gw::kBeaconOverrideMaxS, v);
        return 2;
      }
    }
    else if (a == "--client-pin") {
      o.clientPin = next();
      if (!validPin(o.clientPin)) { std::fprintf(stderr, "--client-pin wants 4 to 16 digits\n"); return 2; }
    }
    else if (a == "--client-tcp") {
      o.clientTcp = next();
      if (o.clientTcp.empty()) { std::fprintf(stderr, "--client-tcp needs [HOST:]PORT\n"); return 2; }
    }
    else { std::fprintf(stderr, "unknown option %s\n", a.c_str()); return 2; }
  }
  {
    gw::Config probe;   // check the beacon overrides before touching keys or radio
    if (std::string err = gw::applyBeaconTiming(o.beaconMinS, o.beaconMaxS, probe); !err.empty()) {
      std::fprintf(stderr, "%s\n", err.c_str());
      return 2;
    }
  }
  bool nameFromFile = false;
  if (o.name.empty() && !o.legacyX25519) {
    std::string saved;
    if (readNameFile(nameFileOf(o.keyFile), saved) && validNodeName(saved)) {
      o.name = saved;
      nameFromFile = true;
    }
  }
  if (o.name.size() > gw::kIdentNameMax) {
    std::fprintf(stderr, "--name is %zu bytes; at most %zu fit in an IDENT\n", o.name.size(), gw::kIdentNameMax);
    return 2;
  }
  if (o.legacyX25519 && !o.name.empty()) {
    std::fprintf(stderr, "--name needs an Ed25519 identity; a --legacy-x25519 node sends no IDENT\n");
    return 2;
  }
#ifdef GHOSTWAVE_HAVE_E22P
  bool radioOk = o.radio == "e22p" || o.radio == "udp";
#else
  bool radioOk = o.radio == "udp";
#endif
  if (!radioOk) {
    std::fprintf(stderr, "unknown or unbuilt radio '%s' (this build: %s)\n", o.radio.c_str(),
#ifdef GHOSTWAVE_HAVE_E22P
                 "e22p, udp");
#else
                 "udp; build with -DGHOSTWAVE_BUILD_PI=ON for e22p");
#endif
    return 2;
  }

  // Keys first: no point bringing the radio up if they are unusable. The
  // Router does not touch the radio until onReceive / tick.
  Key32 secret{}, psk{};
  PubKey pub;
  if (!loadIdentity(o.keyFile, o.legacyX25519, secret, pub.legacy)) return 1;
  if (pub.legacy) {
    gw::x25519Public(secret.data(), pub.key.data());
    if (!o.id) o.id = machineId();
  } else {
    gw::ed25519Public(secret.data(), pub.key.data());
    uint32_t keyId = gw::nodeIdOf(pub.key.data());
    if (!gw::nodeIdUsable(keyId)) {
      std::fprintf(stderr, "the key in %s gives unusable node ID %08x; move it aside to make a new one\n",
                   o.keyFile.c_str(), keyId);
      return 1;
    }
    if (o.id && o.id != keyId) {
      std::fprintf(stderr, "--id %08x does not match the identity key in %s, which is node %08x\n",
                   o.id, o.keyFile.c_str(), keyId);
      return 1;
    }
    o.id = keyId;
  }
  bool havePsk = false;
  if (o.requireBeaconMac && o.pskFile.empty()) {
    std::fprintf(stderr, "--require-beacon-mac needs --psk: the MAC is under the channel key\n");
    return 1;
  }
  if (!o.pskFile.empty()) {
    if (!readKeyFile(o.pskFile, psk)) {
      std::fprintf(stderr, "bad channel key in %s (want 64 hex chars or 32 raw bytes)\n", o.pskFile.c_str());
      return 1;
    }
    havePsk = true;
  }

  gw::Config cfg;
  cfg.nodeId = o.id;
  gw::applyBeaconTiming(o.beaconMinS, o.beaconMaxS, cfg);   // validated above
  if (o.beaconMinS || o.beaconMaxS) {
    std::printf("beacon timing (testing): min %u s, max %u s\n", cfg.beaconMinMs / 1000, cfg.beaconMaxMs / 1000);
  }
  cfg.requireEncryption = o.requireEnc;
  cfg.requireBeaconMac = o.requireBeaconMac;
  cfg.responder = o.responder;
  cfg.requireAckMac = o.requireAckMac;
  // Timing jitter and the random msg_ids of unencrypted frames. Fixed only on
  // request (--rng-seed), to replay a virtual-mesh run.
  if (o.rngSeed) {
    cfg.rngSeed = o.rngSeed;
  } else if (!randomBytes(reinterpret_cast<uint8_t*>(&cfg.rngSeed), sizeof cfg.rngSeed)) {
    std::fprintf(stderr, "no random source for the router\n");
    return 1;
  }
  {
    const std::string path = msgIdFileOf(o.keyFile);
    cfg.msgIdStart = readMsgIdFile(path);   // 0 (none yet): a random start
    cfg.saveMsgIdLimit = [path](uint32_t limit) {
      if (writeMsgIdFile(path, limit)) return true;
      std::fprintf(stderr, "cannot save %s: not sending encrypted messages\n", path.c_str());
      return false;
    };
  }
  std::unique_ptr<HostRadio> radio;
#ifdef GHOSTWAVE_HAVE_E22P
  if (o.radio == "e22p") radio = makeE22pRadio(o.e22p, cfg.phy);
#endif
  if (o.radio == "udp") radio = makeUdpRadio(o.udp, cfg.phy, o.id);
  if (!radio) {
    gw::wipe(secret.data(), secret.size());
    gw::wipe(psk.data(), psk.size());
    return 1;
  }
  StdoutApp app;
  gw::Router router(cfg, *radio, app);
  {
    // Beacons carry our uptime (DESIGN §4.4); a Pi has no battery reading.
    gw::Telemetry tel;
    tel.uptimeS = 0;
    router.setOwnTelemetry(tel, nowMs());
  }
  if (pub.legacy) {
    router.setIdentityKey(secret.data());
  } else if (!router.setSigningKey(secret.data(), o.name)) {
    std::fprintf(stderr, "setSigningKey failed\n");   // ID and name were checked above
    gw::wipe(secret.data(), secret.size());
    gw::wipe(psk.data(), psk.size());
    return 1;
  }
  gw::wipe(secret.data(), secret.size());
  if (havePsk) router.setChannelKey(psk.data());
  ChannelStore channels(router, o.keyFile + ".channels");
  {
    std::string err;
    if (!channels.load(err)) {
      std::fprintf(stderr, "%s\n", err.c_str());
      return 1;
    }
  }
  app.channels = &channels;
  gw::wipe(psk.data(), psk.size());
  int peers = 0;
  if (!o.peersFile.empty()) {
    peers = loadPeers(o.peersFile, router);
    if (peers < 0) {
      std::fprintf(stderr, "cannot open peers file %s\n", o.peersFile.c_str());
      return 1;
    }
  }

  gw::Position pos;
  if (o.fixedPos) {
    pos = {o.lat, o.lon, true};
    router.setPosition(pos, nowMs());
    radio->setPosition(pos);
  }
  const std::string& gpsSrc = o.nmeaFile.empty() ? o.gpsDev : o.nmeaFile;
  int gps = o.fixedPos ? -1 : o.nmeaFile.empty() ? openGps(o.gpsDev) : openNmeaFile(o.nmeaFile);
  if (!o.fixedPos && gps < 0) std::fprintf(stderr, "warning: cannot open %s, no position\n", gpsSrc.c_str());

  if (o.radio == "udp")
    std::printf("ghostwaved node %08x on virtual radio %s:%d, %.0f dBm EIRP\n", o.id,
                o.udp.group.c_str(), o.udp.port, o.udp.txDbm);
  else
    std::printf("ghostwaved node %08x on %.3f MHz, %d dBm drive\n", o.id, o.e22p.freqMHz,
                o.e22p.powerDbm);
  if (pub.legacy)
    std::printf("key x25519:%s (legacy, no IDENT)", toHex(pub.key.data(), pub.key.size()).c_str());
  else
    std::printf("key ed25519 %s, name \"%s\"%s", toHex(pub.key.data(), pub.key.size()).c_str(), o.name.c_str(),
                nameFromFile ? " (set from the app)" : "");
  if (!channels.list().empty()) std::printf(", %zu group channel%s", channels.list().size(), channels.list().size() == 1 ? "" : "s");
  std::printf(", channel key %s, %d peer key%s%s%s\n", havePsk ? "on" : "off", peers, peers == 1 ? "" : "s",
              o.requireEnc ? ", plaintext DATA refused" : "", o.responder ? ", SOS responder" : "");
  std::fflush(stdout);

  std::unique_ptr<ClientLink> link;
  if (!o.clientTcp.empty()) {
    signal(SIGPIPE, SIG_IGN);   // a client vanishing mid-write must not kill the node
    ClientNodeIdentity self;
    self.id = o.id;
    self.name = o.name;
    self.legacy = pub.legacy;
    if (pub.legacy) {
      self.xPub = pub.key;
    } else {
      self.edPub = pub.key;
      gw::ed25519ToX25519(pub.key.data(), self.xPub.data());
    }
    ClientLink::Hooks hooks;
    hooks.addPeer = [&router](uint32_t id, const gw::client::Bytes& ed, const gw::client::Bytes& x,
                              std::string& err) -> uint32_t {
      std::string idHex, pubHex;
      if (id) {
        char b[9];
        std::snprintf(b, sizeof b, "%08x", id);
        idHex = b;
      }
      if (ed.size() == gw::kKeySize && x.empty()) {
        pubHex = toHex(ed.data(), ed.size());
      } else if (x.size() == gw::kKeySize && ed.empty()) {
        pubHex = kX25519Tag + toHex(x.data(), x.size());
      } else {
        err = "want one 32-byte key: ed25519_pub, or x25519_pub for a legacy node";
        return 0;
      }
      uint32_t got = 0;
      return addPeer(router, idHex, pubHex, err, &got) ? got : 0;
    };
    hooks.setOwnPosition = [&](const gw::Position& p) {
      pos = p;
      router.setPosition(pos, nowMs());
      radio->setPosition(pos);
    };
    hooks.edKeys = &g_edKeys;
    hooks.channels = &channels;
    hooks.setName = [&](const std::string& name, std::string& err) -> gw::client::ErrorCode {
      if (pub.legacy) {
        err = "a --legacy-x25519 node has no IDENT, so no name";
        return gw::client::ErrorCode::NoIdentity;
      }
      if (!validNodeName(name)) {
        err = "name must be at most " + std::to_string(gw::kIdentNameMax) + " bytes, no control characters";
        return gw::client::ErrorCode::BadArgument;
      }
      // re-sign IDENT with the new name; the seed is read again rather than kept in memory
      Key32 seed{};
      bool legacy = false;
      bool ok = loadIdentity(o.keyFile, false, seed, legacy) && !legacy && router.setSigningKey(seed.data(), name);
      gw::wipe(seed.data(), seed.size());
      if (!ok) {
        err = "could not re-sign the identity";
        return gw::client::ErrorCode::SendFailed;
      }
      if (!writeNameFile(nameFileOf(o.keyFile), name))
        std::fprintf(stderr, "warning: could not save the name to %s\n", nameFileOf(o.keyFile).c_str());
      o.name = name;
      router.announceIdent(nowMs());
      std::printf("renamed to \"%s\" (from the app)\n", name.c_str());
      std::fflush(stdout);
      return gw::client::ErrorCode::None;
    };
    link.reset(new ClientLink(router, self, pos, hooks, nowMs()));
    std::string err;
    if (!link->listen(o.clientTcp, err)) {
      std::fprintf(stderr, "--client-tcp: %s\n", err.c_str());
      return 1;
    }
    bool loopback = link->address().rfind("127.", 0) == 0 || link->address().rfind("[::1]", 0) == 0;
    std::string clientPin = o.clientPin;
    if (clientPin.empty() && !loopback && !loadOrCreatePin(o.keyFile + ".pin", clientPin)) return 1;
    if (!clientPin.empty()) {
      link->requirePin(clientPin, [](uint8_t* out, size_t n) {
        if (!randomBytes(out, n)) {   // a predictable challenge would defeat the check
          std::fprintf(stderr, "cannot read /dev/urandom\n");
          std::exit(1);
        }
      });
    }
    app.link = link.get();
    std::printf("client link on tcp %s%s\n", link->address().c_str(),
                loopback ? "" : " (reachable from the network: PIN required, traffic encrypted)");
    if (!clientPin.empty()) std::printf("client PIN: %s\n", clientPin.c_str());
    std::fflush(stdout);
  }

  std::string gpsLine, cmdLine;
  uint8_t buf[256];
  for (;;) {
    uint64_t now = nowMs();
    if (link) link->poll(now);
    float rssi = 0, snr = NAN;
    if (size_t len = radio->receive(buf, sizeof buf, rssi, snr)) router.onReceive(buf, len, rssi, snr, now);
    if (gps >= 0) {
      char c[128];
      ssize_t n = read(gps, c, sizeof c);
      for (ssize_t i = 0; i < n; ++i) {
        if (c[i] == '\n') {
          gw::Position p;
          if (gw::parseNmea(gpsLine, p)) {
            pos = p;
            router.setPosition(pos, now);
            radio->setPosition(pos);
          }
          gpsLine.clear();
        } else if (gpsLine.size() < 120) {
          gpsLine += c[i];
        }
      }
    }
    pollfd pf{STDIN_FILENO, POLLIN, 0};
    if (poll(&pf, 1, 0) > 0) {
      char c[256];
      ssize_t n = read(STDIN_FILENO, c, sizeof c);
      for (ssize_t i = 0; i < n; ++i) {
        if (c[i] == '\n') {
          handleCommand(cmdLine, router, *radio, pos, pub);
          cmdLine.clear();
        } else {
          cmdLine += c[i];
        }
      }
    }
    router.tick(now);
    usleep(2000);
  }
}
