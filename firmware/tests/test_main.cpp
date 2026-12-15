// Host tests for the GhostWave core. No framework: each CHECK prints and counts.
#include <algorithm>
#include <array>
#include <cmath>
#include <climits>
#include <cstdio>
#include <cstring>
#include <functional>
#include <memory>
#include <string>
#include <vector>

#include <sys/stat.h>
#include <unistd.h>

#include "monocypher-ed25519.h"
#include "monocypher.h"
#include "ghostwave/crypto.h"
#include "ghostwave/packet.h"
#include "ghostwave/diagnostics.h"
#include "ghostwave/router.h"
#include "ghostwave/util.h"
#include "beacon_timing.h"
#include "channel_store.h"
#include "vchannel.h"

using namespace gw;

static int g_fail = 0, g_pass = 0;
#define CHECK(cond)                                                     \
  do {                                                                  \
    if (cond) {                                                         \
      ++g_pass;                                                         \
    } else {                                                            \
      ++g_fail;                                                         \
      std::printf("  FAIL %s:%d  %s\n", __FILE__, __LINE__, #cond);     \
    }                                                                   \
  } while (0)

// ---------------------------------------------------------------- packets --

static Packet fullPacket() {
  Packet p;
  p.type = PType::Data;
  p.prio = kPrioHigh;
  p.mode = Mode::Geo;
  p.wide = true;
  p.hopsLeft = 12;
  p.src = 0xA1B2C3D4;
  p.dst = 0x01020304;
  p.msgId = 0xDEADBEEF;
  p.prevHop = 0x1234;
  p.nextHop = 0;
  p.hasFwdPos = true;
  p.fwdPos = {46.5, -114.25, true};
  p.hasDstPos = true;
  p.dstPos = {46.6, -114.1, true};
  p.dstAge = ageEncode(300);
  p.hasSrcPos = true;
  p.srcPos = {46.4, -114.3, true};
  p.srcAge = 0;
  p.payload = {'h', 'e', 'l', 'l', 'o'};
  return p;
}

static void testPacket() {
  std::printf("packet\n");
  Packet p = fullPacket();
  uint8_t buf[kMaxFrame];
  size_t n = encode(p, buf, sizeof buf);
  CHECK(n == 19 + 6 + 7 + 7 + 5 + 4);
  CHECK(n == encodedSize(p));
  Packet q;
  CHECK(decode(buf, n, q));
  CHECK(q.type == PType::Data && q.prio == kPrioHigh && q.mode == Mode::Geo && q.wide);
  CHECK(q.hopsLeft == 12 && q.src == p.src && q.dst == p.dst && q.msgId == p.msgId);
  CHECK(q.prevHop == 0x1234 && q.payload == p.payload);
  CHECK(std::fabs(q.fwdPos.lat - 46.5) < 2e-5 && std::fabs(q.dstPos.lon + 114.1) < 3e-5);
  CHECK(q.dstAge == p.dstAge && q.srcAge == 0);

  // mutable fields may change hop by hop without breaking the MIC
  buf[2] = static_cast<uint8_t>((3 << 4) | 1);   // hops
  buf[15] = 0x99;                                // prev_hop
  buf[19] ^= 0x55;                               // fwd_pos
  CHECK(decode(buf, n, q));
  CHECK(q.hopsLeft == 3);
  // immutable fields may not
  buf[n - 5] ^= 0x01;                            // payload byte
  CHECK(!decode(buf, n, q));

  // spray copies live in the hops low nibble
  Packet s;
  s.mode = Mode::Spray;
  s.copiesLog2 = 3;
  n = encode(s, buf, sizeof buf);
  CHECK(decode(buf, n, q) && q.copiesLog2 == 3 && q.mode == Mode::Spray);

  // too big for a frame
  Packet big;
  big.payload.assign(200, 0);
  CHECK(encode(big, buf, sizeof buf) == 0);
  CHECK(!decode(buf, 10, q));
}

static void fillKey(uint8_t* k, uint8_t seed) {
  for (int i = 0; i < 32; ++i) k[i] = static_cast<uint8_t>(seed + 7 * i);
}

static void testAead() {
  std::printf("aead + key agreement\n");
  // RFC 8439 §2.8.2: Monocypher's IETF mode is plain ChaCha20-Poly1305 (libsodium-compatible)
  {
    const char* text =
        "Ladies and Gentlemen of the class of '99: If I could offer you only one tip for the "
        "future, sunscreen would be it.";
    size_t n = std::strlen(text);
    uint8_t key[32], nonce[12] = {0x07, 0, 0, 0, 0x40, 0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47};
    uint8_t ad[12] = {0x50, 0x51, 0x52, 0x53, 0xc0, 0xc1, 0xc2, 0xc3, 0xc4, 0xc5, 0xc6, 0xc7};
    for (int i = 0; i < 32; ++i) key[i] = static_cast<uint8_t>(0x80 + i);
    std::vector<uint8_t> ct(n);
    uint8_t mac[16];
    crypto_aead_ctx ctx;
    crypto_aead_init_ietf(&ctx, key, nonce);
    crypto_aead_write(&ctx, ct.data(), mac, ad, sizeof ad, reinterpret_cast<const uint8_t*>(text), n);
    const uint8_t ct0[8] = {0xd3, 0x1a, 0x8d, 0x34, 0x64, 0x8e, 0x60, 0xdb};
    const uint8_t tag[16] = {0x1a, 0xe1, 0x0b, 0x59, 0x4f, 0x09, 0xe2, 0x6a,
                             0x7e, 0x90, 0x2e, 0xcb, 0xd0, 0x60, 0x06, 0x91};
    CHECK(std::memcmp(ct.data(), ct0, 8) == 0);
    CHECK(std::memcmp(mac, tag, 16) == 0);
  }

  uint8_t key[32];
  fillKey(key, 3);
  Packet p = fullPacket();
  std::vector<uint8_t> plain = p.payload;
  CHECK(aeadSeal(p, key));
  CHECK(p.encrypted && p.payload != plain && !aeadSeal(p, key));
  uint8_t buf[kMaxFrame];
  size_t n = encode(p, buf, sizeof buf);
  CHECK(n == 19 + 6 + 7 + 7 + 5 + 16 && n == encodedSize(p));
  CHECK(buf[1] & 0x02);                          // encrypted flag is bit 1
  Packet q;
  CHECK(decode(buf, n, q) && q.encrypted && q.payload == p.payload);   // relays parse it
  std::vector<uint8_t> out;
  CHECK(aeadOpen(q, key, out) && out == plain);

  // mutable fields change hop by hop; the tag still verifies
  uint8_t m[kMaxFrame];
  std::memcpy(m, buf, n);
  m[2] = static_cast<uint8_t>((2 << 4) | 0);     // hops_left, wide bit
  m[15] = 0x77;                                  // prev_hop
  m[17] = 0x42;                                  // next_hop
  m[19] ^= 0x5A;                                 // fwd_pos
  m[25] ^= 0x33;                                 // dst_pos
  m[31] = 3;                                     // dst age
  CHECK(decode(m, n, q) && aeadOpen(q, key, out) && out == plain);
  // a custodian re-encodes it as UNICAST without fwd/dst position: still fine
  q.mode = Mode::Unicast;
  q.copiesLog2 = 2;
  q.hasFwdPos = false;
  q.hasDstPos = false;
  size_t n2 = encode(q, m, sizeof m);
  Packet r;
  CHECK(n2 == n - 13 && decode(m, n2, r) && aeadOpen(r, key, out) && out == plain);

  // tampering with anything end-to-end is rejected
  auto tampered = [&](size_t off, uint8_t mask) {
    uint8_t t[kMaxFrame];
    std::memcpy(t, buf, n);
    t[off] ^= mask;
    Packet x;
    std::vector<uint8_t> o;
    return decode(t, n, x) && !aeadOpen(x, key, o) && o.empty();
  };
  CHECK(tampered(n - 17, 0x01));                 // ciphertext
  CHECK(tampered(n - 1, 0x80));                  // tag
  CHECK(tampered(0, 0x01));                      // type
  CHECK(tampered(1, 0x40));                      // priority
  CHECK(tampered(3, 0x01));                      // src (also the nonce)
  CHECK(tampered(7, 0x01));                      // dst
  CHECK(tampered(11, 0x01));                     // msg_id (also the nonce)
  CHECK(tampered(32, 0x01));                     // src_pos
  CHECK(tampered(38, 0x01));                     // src age
  uint8_t other[32];
  fillKey(other, 4);
  CHECK(decode(buf, n, q) && !aeadOpen(q, other, out));
  // flipping the encrypted flag off makes it a (bad-MIC) plaintext frame
  uint8_t t[kMaxFrame];
  std::memcpy(t, buf, n);
  t[1] &= ~0x02;
  CHECK(!decode(t, n, q));

  // does not fit once the 16-byte tag is added
  Packet big = fullPacket();
  big.payload.assign(kMaxFrame - (19 + 6 + 7 + 7 + 4), 0);
  CHECK(encodedSize(big) == kMaxFrame && !aeadSeal(big, key) && !big.encrypted);

  // X25519 DM key: both ends derive the same key, a third party does not
  uint8_t sa[32], sb[32], sc[32], pa[32], pb[32], pc[32], ka[32], kb[32], kc[32];
  fillKey(sa, 11);
  fillKey(sb, 99);
  fillKey(sc, 50);
  x25519Public(sa, pa);
  x25519Public(sb, pb);
  x25519Public(sc, pc);
  CHECK(dmKey(sa, pb, ka) && dmKey(sb, pa, kb) && std::memcmp(ka, kb, 32) == 0);
  CHECK(dmKey(sc, pb, kc) && std::memcmp(ka, kc, 32) != 0);
  uint8_t zero[32] = {0};
  CHECK(!dmKey(sa, zero, kc));                   // low-order point
}

static void testPosAge() {
  std::printf("position + age\n");
  double worst = 0;
  for (double lat = -89; lat <= 89; lat += 7.3)
    for (double lon = -179; lon <= 179; lon += 11.1) {
      uint8_t b[6];
      Position p{lat, lon, true};
      packPos(p, b);
      worst = std::max(worst, distanceM(p, unpackPos(b)));
    }
  CHECK(worst < 3.0);
  CHECK(ageDecode(ageEncode(0)) == 0);
  CHECK(ageDecode(ageEncode(59 * 60)) == 59 * 60);
  CHECK(ageDecode(ageEncode(5 * 3600)) == 5 * 3600);
  CHECK(ageDecode(ageEncode(3 * 86400)) == 3 * 86400);
  CHECK(ageDecode(ageEncode(61 * 3600)) == 3 * 86400);
  CHECK(ageEncode(1000u * 86400u) == 254);
  CHECK(ageDecode(0xFF) == UINT32_MAX);
  uint32_t prev = 0;
  bool mono = true;
  for (uint32_t s = 0; s < 200u * 86400u; s += 977) {
    uint32_t d = ageDecode(ageEncode(s));
    if (d < prev) mono = false;
    prev = d;
  }
  CHECK(mono);
}

static void testUtil() {
  std::printf("airtime + geo + nmea\n");
  Phy phy;
  CHECK(airtimeMs(phy, 85) == 526);   // matches sim/ghostsim.py airtime(85)
  CHECK(airtimeMs(phy, 64) == 423);
  Position a{46.0, -114.0, true}, b{46.0 + 0.0089932, -114.0, true};
  CHECK(std::fabs(distanceM(a, b) - 1000) < 1.0);
  Position g;
  CHECK(parseNmea("$GPGGA,123519,4807.038,N,01131.000,E,1,08,0.9,545.4,M,46.9,M,,*47\r\n", g));
  CHECK(std::fabs(g.lat - 48.1173) < 1e-4 && std::fabs(g.lon - 11.516667) < 1e-4);
  CHECK(parseNmea("$GPRMC,123519,A,4807.038,S,01131.000,W,022.4,084.4,230394,003.1,W*65", g));
  CHECK(g.lat < 0 && g.lon < 0);
  CHECK(!parseNmea("$GPGGA,123519,4807.038,N,01131.000,E,1,08,0.9,545.4,M,46.9,M,,*48", g));
  CHECK(!parseNmea("$GPGGA,123519,,,,,0,00,,,M,,M,,*66", g));
}

// --------------------------------------------------- multi-node simulation --

struct Medium;

struct TestRadio : RadioPort {
  Medium* m;
  int idx;
  bool busy = false;
  unsigned failSos = 0;
  bool channelBusy() override { return busy; }
  bool transmit(const uint8_t* buf, size_t len) override;
};

struct TestApp : AppPort {
  const Router* router = nullptr;   // set by Medium::add: callbacks note rxSignal()
  std::vector<int> msgDbm, deliveredDbm, neighborDbm;   // INT_MIN: no signal reported
  std::vector<int> msgRelays;                            // INT_MIN: none reported
  struct Ping { uint32_t node; bool answered; int fwd, rev; };
  std::vector<Ping> pings;
  void onLinkPing(uint32_t node, bool answered, int fwd, int rev) override { pings.push_back({node, answered, fwd, rev}); }
  std::vector<TraceResult> traces;
  void onTrace(const TraceResult& r) override { traces.push_back(r); }
  std::vector<std::pair<uint32_t, Telemetry>> telemetry;
  void onTelemetry(uint32_t id, const Telemetry& t) override { telemetry.push_back({id, t}); }
  int sig() const {
    int d = 0;
    return router && router->rxSignal(d) ? d : INT_MIN;
  }
  std::vector<std::pair<uint32_t, std::vector<uint8_t>>> got;
  std::vector<uint32_t> delivered;
  std::vector<SosInfo> sos;
  std::vector<std::pair<uint32_t, uint16_t>> sosAcks;
  std::vector<std::pair<uint32_t, std::string>> idents;   // first-seen peers
  std::vector<std::pair<uint32_t, std::array<uint8_t, 32>>> keyChanges;
  std::vector<std::pair<uint32_t, bool>> neighbors;   // (id, isNew) per beacon
  struct ChanMsg { uint32_t chan, src, msgId; std::vector<uint8_t> text; };
  std::vector<ChanMsg> chanMsgs;
  void onChannelMessage(uint32_t chan, uint32_t src, uint32_t mid, const std::vector<uint8_t>& p) override {
    chanMsgs.push_back({chan, src, mid, p});
  }
  void onNeighbor(uint32_t id, const Position&, bool isNew) override {
    neighbors.push_back({id, isNew});
    neighborDbm.push_back(sig());
  }
  void onMessage(uint32_t src, uint32_t, const std::vector<uint8_t>& p) override {
    got.push_back({src, p});
    msgDbm.push_back(sig());
    int n = 0;
    msgRelays.push_back(router && router->rxRelays(n) ? n : INT_MIN);
  }
  std::vector<uint8_t> deliveredProof, sosAckProof;
  void onDelivered(uint32_t, uint32_t mid, uint8_t proof) override {
    delivered.push_back(mid);
    deliveredProof.push_back(proof);
    deliveredDbm.push_back(sig());
  }
  void onSos(const SosInfo& s) override { sos.push_back(s); }
  void onSosAck(uint32_t who, uint16_t seq, uint8_t proof) override {
    sosAcks.push_back({who, seq});
    sosAckProof.push_back(proof);
  }
  struct Cancel { uint32_t src; uint16_t seq; bool verified; };
  std::vector<Cancel> cancels;
  void onSosCancelled(uint32_t src, uint16_t seq, bool verified) override { cancels.push_back({src, seq, verified}); }
  void onPeerIdent(uint32_t id, const std::string& name, bool first) override {
    if (first) idents.push_back({id, name});
  }
  void onKeyChange(uint32_t id, const uint8_t pub[32], const std::string&) override {
    std::array<uint8_t, 32> k;
    std::memcpy(k.data(), pub, 32);
    keyChanges.push_back({id, k});
  }
};

struct SimNode {
  TestRadio radio;
  TestApp app;
  std::unique_ptr<Router> router;
  Position pos;
};

struct Medium {
  std::vector<std::unique_ptr<SimNode>> nodes;
  double rangeM = 2500;
  uint32_t identIntervalMs = 60 * 60 * 1000;
  uint32_t beaconMinS = 0, beaconMaxS = 0;   // ghostwaved --beacon-*-s overrides; 0 = defaults
  bool requireBeaconMac = false;
  bool allowPlaintextDm = true;   // most routing tests send without keys; see testNoPlaintextDm
  uint16_t chanRelayLimit = Config{}.chanRelayPerSourcePerMin;
  bool snr = false;   // receivers also get an SNR (rssi over a -117 dBm floor)
  std::function<void(Config&)> tweak;   // per-node config changes, before the router is made
  uint64_t now = 0;
  uint32_t txCount = 0;
  std::vector<uint8_t> txTypes;
  std::vector<std::vector<uint8_t>> frames;
  std::vector<uint64_t> frameAt;   // when each of `frames` went out
  // returns true to lose a frame for every receiver (a collision at all of them)
  std::function<bool(int from, const uint8_t* buf, size_t len)> drop;
  // rewrites a frame in flight (after drop): emulates an older node's frames
  std::function<void(int from, std::vector<uint8_t>& frame)> mangle;

  SimNode& add(uint32_t id, double kmNorth, double kmEast = 0, bool responder = false) {
    auto n = std::make_unique<SimNode>();
    n->radio.m = this;
    n->radio.idx = static_cast<int>(nodes.size());
    Config c;
    c.nodeId = id;
    c.responder = responder;
    c.rngSeed = id * 7919ull + 1;
    c.identIntervalMs = identIntervalMs;
    c.requireBeaconMac = requireBeaconMac;
    c.allowPlaintextDm = allowPlaintextDm;
    c.chanRelayPerSourcePerMin = chanRelayLimit;
    applyBeaconTiming(beaconMinS, beaconMaxS, c);
    if (tweak) tweak(c);
    n->router = std::make_unique<Router>(c, n->radio, n->app);
    n->app.router = n->router.get();
    n->pos = {45.0 + kmNorth * 0.0089932, -110.0 + kmEast * 0.0127, true};
    n->router->setPosition(n->pos, now);
    nodes.push_back(std::move(n));
    return *nodes.back();
  }
  void move(SimNode& n, double kmNorth, double kmEast = 0) {
    n.pos = {45.0 + kmNorth * 0.0089932, -110.0 + kmEast * 0.0127, true};
    n.router->setPosition(n.pos, now);
  }
  void run(uint64_t ms, uint64_t step = 10) {
    for (uint64_t end = now + ms; now < end; now += step)
      for (auto& n : nodes) n->router->tick(now);
  }
  void deliver(int from, const uint8_t* buf, size_t len) {
    ++txCount;
    txTypes.push_back(buf[0] & 0x1F);
    frames.emplace_back(buf, buf + len);
    frameAt.push_back(now);
    if (drop && drop(from, buf, len)) return;
    std::vector<uint8_t> f(buf, buf + len);
    if (mangle) mangle(from, f);
    for (auto& n : nodes) {
      if (n->radio.idx == from) continue;
      double d = distanceM(nodes[from]->pos, n->pos);
      if (d > rangeM) continue;
      float rssi = static_cast<float>(-129 + 20 * (1 - d / rangeM));
      if (snr) n->router->onReceive(f.data(), f.size(), rssi, rssi + 117.f, now);
      else n->router->onReceive(f.data(), f.size(), rssi, now);
    }
  }
  uint32_t count(PType t) const {
    uint32_t c = 0;
    for (auto x : txTypes) c += x == static_cast<uint8_t>(t);
    return c;
  }
};

bool TestRadio::transmit(const uint8_t* buf, size_t len) {
  Packet p;
  if (failSos && decode(buf, len, p) && p.type == PType::Sos) {
    --failSos;
    return false;
  }
  m->deliver(idx, buf, len);
  return true;
}

// ghostwaved --beacon-min-s / --beacon-max-s (pi/beacon_timing.h): parsing,
// validation, defaults unchanged, and the effect on a stationary node.
static void testBeaconTimingFlags() {
  std::printf("beacon timing flags\n");
  uint32_t v = 0;
  CHECK(parseBeaconSeconds("60", v) && v == 60);
  CHECK(parseBeaconSeconds("86400", v) && v == 86400);
  for (const char* bad : {"", "0", "-5", "+5", "1.5", "60s", "86401", "abc", " 60"}) CHECK(!parseBeaconSeconds(bad, v));
  CHECK(!parseBeaconSeconds(nullptr, v));

  Config def;
  Config c;
  CHECK(applyBeaconTiming(0, 0, c).empty());
  CHECK(c.beaconMinMs == def.beaconMinMs && c.beaconMaxMs == def.beaconMaxMs);   // no flags: unchanged
  CHECK(applyBeaconTiming(0, 60, c).empty());
  CHECK(c.beaconMaxMs == 60000 && c.beaconMinMs == def.beaconMinMs);
  Config d;
  CHECK(applyBeaconTiming(10, 30, d).empty() && d.beaconMinMs == 10000 && d.beaconMaxMs == 30000);
  Config e;
  CHECK(!applyBeaconTiming(120, 60, e).empty());                      // min above max
  CHECK(e.beaconMinMs == def.beaconMinMs && e.beaconMaxMs == def.beaconMaxMs);   // untouched on error
  Config f;
  CHECK(!applyBeaconTiming(0, 30, f).empty());                        // default min (60 s) above 30 s

  // two stationary nodes whose startup beacons and every recovery retry are
  // lost: with the defaults they stay strangers for 15 minutes; with
  // --beacon-max-s 60 they meet within ~1 min of the channel clearing
  for (uint32_t maxS : {0u, 60u}) {
    Medium m;
    m.beaconMaxS = maxS;
    m.identIntervalMs = 0;
    SimNode& a = m.add(0xA1, 0);
    SimNode& b = m.add(0xB1, 1);
    m.drop = [&](int, const uint8_t*, size_t) { return m.now < 200000; };   // past the last retry
    m.run(200000);
    m.drop = nullptr;
    m.run(3 * 60 * 1000);
    bool met = !a.app.neighbors.empty() && !b.app.neighbors.empty();
    CHECK(met == (maxS == 60));
  }
}

// Group channels (DESIGN §9.3): channel IDs, join limits, payload cap, delivery
// to members only, relaying by non-members, the hop radius, flood suppression.
// Beacon velocity (DESIGN §4.4): measured from fixes, decoded by neighbors.
static void testBeaconVelocity() {
  std::printf("beacon velocity\n");
  Medium m;
  m.identIntervalMs = 0;
  auto& a = m.add(0xA1, 0);
  auto& b = m.add(0xB1, 1);
  m.run(5000);
  Velocity v;
  CHECK(!b.router->neighborVelocity(0x99, v));
  CHECK(b.router->neighborVelocity(0xA1, v) && v.speedMps == 0);   // stationary

  // walking north-east at 2 m/s each axis (about 2.8 m/s, heading 45 degrees)
  for (int i = 1; i <= 70; ++i) {
    m.move(a, 0.002 * i, 0.002 * i);
    m.run(1000, 50);
  }
  uint64_t t0 = m.now;
  uint32_t before = m.count(PType::Beacon);
  while (m.count(PType::Beacon) == before && m.now - t0 < 90000) {
    double step = 0.002 * (70 + (m.now - t0) / 1000.0);
    m.move(a, step, step);
    m.run(1000, 50);
  }
  CHECK(m.count(PType::Beacon) > before);
  CHECK(b.router->neighborVelocity(0xA1, v));
  CHECK(std::fabs(v.speedMps - 2.83) < 0.3);
  CHECK(std::fabs(v.headingDeg - 45) < 5);

  // stopped: no fresh measurement, so the next beacon must not read as moving
  m.run(16 * 60 * 1000, 50);
  CHECK(b.router->neighborVelocity(0xA1, v) && v.speedMps == 0);

  // a fast teleport clamps to the 9-bit field rather than wrapping
  Medium f;
  f.identIntervalMs = 0;
  auto& c = f.add(0xC1, 0);
  auto& d = f.add(0xD1, 1);
  f.run(61000, 50);
  f.move(c, 0.5);
  f.run(25000, 50);
  f.move(c, 2);                          // 1.5 km in 25 s: 60 m/s, over the 51.1 m/s field
  f.run(40000, 50);
  CHECK(d.router->neighborVelocity(0xC1, v));
  CHECK(std::fabs(v.speedMps - 51.1) < 0.01);
}

// The vmesh.sh scenario in one process: A and D are partitioned, B carries A's
// SOS and DM across. The carrier's one beacon exchange at its destination is
// lost; it must recover in well under a beacon period (DESIGN §6.2).
// A node with no position (no GPS, nothing set) must still be heard: before,
// it never beaconed, so a neighbor with a position never learned it and held
// every message for it (bench, 2026-11-14: a Heltec V3 with no position).
static void testBeaconWithoutPosition() {
  std::printf("beacon: a node with no position is still a neighbor\n");
  Medium m;
  auto& a = m.add(0xA0000011, 0);
  auto& b = m.add(0xB0000012, 1.0);
  b.router->setPosition(Position{}, m.now);   // B knows nowhere
  m.run(5000);
  CHECK(a.router->neighborCount(m.now) == 1);   // A heard B's position-less beacon
  CHECK(b.router->neighborCount(m.now) == 1);
  bool sawBareBeacon = false;
  for (auto& f : m.frames) {
    Packet p;
    if (decode(f.data(), f.size(), p) && p.type == PType::Beacon && p.src == b.router->id())
      sawBareBeacon = sawBareBeacon || !p.hasFwdPos;
  }
  CHECK(sawBareBeacon);
  uint32_t ab = a.router->send(b.router->id(), {'h', 'i'}, m.now);
  CHECK(ab != 0);
  CHECK(!a.router->lastSendHeld());   // B was just heard: straight to it
  // a node nobody has heard and nobody knows a position for: it waits in the
  // store, and the app is told so (SendQueued.held, protocol 1.14)
  CHECK(a.router->send(0xC0000013, {'?'}, m.now) != 0);
  CHECK(a.router->lastSendHeld());
  uint32_t ba = b.router->send(a.router->id(), {'y', 'o'}, m.now);
  CHECK(ba != 0);
  m.run(20000);
  CHECK(b.app.got.size() == 1);
  CHECK(a.app.got.size() == 1);
  CHECK(std::find(a.app.delivered.begin(), a.app.delivered.end(), ab) != a.app.delivered.end());
  CHECK(std::find(b.app.delivered.begin(), b.app.delivered.end(), ba) != b.app.delivered.end());

  // B gets a fix: its next beacon carries it, without waiting for beaconMaxMs.
  size_t before = m.frames.size();
  m.run(70000);
  m.move(b, 1.0);
  m.run(35000);
  bool sawPos = false;
  for (size_t i = before; i < m.frames.size(); ++i) {
    Packet p;
    if (decode(m.frames[i].data(), m.frames[i].size(), p) && p.type == PType::Beacon && p.src == b.router->id())
      sawPos = sawPos || p.hasFwdPos;
  }
  CHECK(sawPos);
}

static void testCancelStored() {
  std::printf("store: a held DM can be taken back until its copies leave\n");
  Medium m;
  auto& a = m.add(0xA0000021, 0);
  auto& b = m.add(0xB0000022, 1.0);
  a.router->setPosition(Position{}, m.now);   // A knows nowhere: DMs to unknown nodes wait
  m.run(5000);
  CHECK(a.router->neighborCount(m.now) == 1);
  auto dataFrames = [&](uint32_t mid) {
    size_t n = 0;
    for (auto& f : m.frames) {
      Packet p;
      n += decode(f.data(), f.size(), p) && p.type == PType::Data && p.src == a.router->id() && p.msgId == mid;
    }
    return n;
  };

  // taken back before anything went on the air: no copy ever leaves
  const size_t stored0 = a.router->storeSize();
  const uint32_t m1 = a.router->send(0xC0000023, {'1'}, m.now);
  CHECK(m1 != 0 && a.router->lastSendHeld() && a.router->storeSize() == stored0 + 1);
  bool out = true;
  CHECK(a.router->cancelStored(m1, out) && !out);
  CHECK(a.router->storeSize() == stored0);
  m.run(20000);
  CHECK(dataFrames(m1) == 0);
  CHECK(b.router->storeSize() == 0);
  CHECK(!a.router->cancelStored(m1, out));   // gone already

  // B was handed copies first: still taken back here, and the app is told
  const uint32_t m2 = a.router->send(0xC0000024, {'2'}, m.now);
  CHECK(m2 != 0 && a.router->lastSendHeld());
  m.run(20000);
  CHECK(dataFrames(m2) >= 1 && b.router->storeSize() == 1);
  out = false;
  CHECK(a.router->cancelStored(m2, out) && out);
  CHECK(a.router->storeSize() == stored0);

  // not ours, or never sent
  CHECK(!a.router->cancelStored(0x12345678, out));
}

static void testBeaconRecoveryAfterMove() {
  std::printf("beacon recovery: lost exchange after a move\n");
  Medium m;
  auto& a = m.add(0xA0000001, 0);
  auto& b = m.add(0xB0000002, 1.5);
  auto& c = m.add(0xC0000003, 9);
  auto& d = m.add(0xD0000004, 10.5);
  m.run(2000);
  a.router->addKnownPosition(d.router->id(), d.pos, m.now);
  a.router->startSos("carry me", 80, 1, m.now);
  m.run(20000);
  CHECK(b.router->hasSos(a.router->id()));
  CHECK(!c.router->hasSos(a.router->id()));
  m.run(70000);   // past beaconMinMs, so the next move beacons at once

  // every beacon C or D sends right after the carrier arrives is lost
  bool dropping = true;
  uint32_t lost = 0;
  m.drop = [&](int from, const uint8_t* buf, size_t) {
    if (!dropping || (from != 2 && from != 3) || (buf[0] & 0x1F) != static_cast<uint8_t>(PType::Beacon)) return false;
    ++lost;
    return true;
  };
  m.move(b, 8);
  uint64_t arrived = m.now;
  m.run(32000);   // one beaconTick: the carrier's beacon and the lost answers
  CHECK(lost >= 1);
  dropping = false;
  while (m.now < arrived + 200000 && !c.router->hasSos(a.router->id())) m.run(1000);
  CHECK(c.router->hasSos(a.router->id()));
  CHECK(m.now < arrived + 200000);   // well under beaconMaxMs (15 min)
}

// Per-originator relay budget (Config::chanRelayPerSourcePerMin): a relay
// passes on at most N channel frames per sender per minute, still delivers
// every one to its own app, and starts again in the next minute.
static void testChannelRelayLimit() {
  std::printf("channel relay limit\n");
  std::array<uint8_t, 32> k{};
  for (int i = 0; i < 32; ++i) k[i] = static_cast<uint8_t>(i + 7);
  Medium m;
  m.identIntervalMs = 0;
  m.chanRelayLimit = 3;
  // A - B - C in a line, 2 km apart: C hears A only through B.
  SimNode& a = m.add(0xA1, 0.0);
  SimNode& b = m.add(0xB1, 2.0);
  SimNode& c = m.add(0xC1, 4.0);
  uint32_t id = 0;
  for (SimNode* x : {&a, &b, &c}) id = x->router->addGroupChannel(k.data());
  m.run(3000);
  for (int i = 0; i < 8; ++i) {
    CHECK(a.router->sendChannel(id, {'m', static_cast<uint8_t>('0' + i)}, m.now) != 0);
    m.run(1500);
  }
  m.run(20000);
  CHECK(b.app.chanMsgs.size() == 8);   // the relay itself still gets them all
  CHECK(c.app.chanMsgs.size() == 3);   // only what B passed on
  CHECK(b.router->stats().relayLimited == 5);
  // a new minute: B relays again
  m.run(60000);
  CHECK(a.router->sendChannel(id, {'n', 'x'}, m.now) != 0);
  m.run(20000);
  CHECK(c.app.chanMsgs.size() == 4);

  // 0 turns the limit off
  Medium m2;
  m2.identIntervalMs = 0;
  m2.chanRelayLimit = 0;
  SimNode& a2 = m2.add(0xA2, 0.0);
  SimNode& b2 = m2.add(0xB2, 2.0);
  SimNode& c2 = m2.add(0xC2, 4.0);
  for (SimNode* x : {&a2, &b2, &c2}) id = x->router->addGroupChannel(k.data());
  m2.run(3000);
  for (int i = 0; i < 8; ++i) {
    CHECK(a2.router->sendChannel(id, {'m', static_cast<uint8_t>('0' + i)}, m2.now) != 0);
    m2.run(1500);
  }
  m2.run(20000);
  CHECK(c2.app.chanMsgs.size() == 8);
  CHECK(b2.router->stats().relayLimited == 0);
}

static void testGroupChannels() {
  std::printf("group channels\n");
  uint8_t k1[32], k2[32];
  for (int i = 0; i < 32; ++i) k1[i] = static_cast<uint8_t>(i + 1), k2[i] = static_cast<uint8_t>(200 - i);
  CHECK(groupChannelId(k1) == groupChannelId(k1));
  CHECK(groupChannelId(k1) != groupChannelId(k2));
  CHECK(groupChannelId(k1) != 0);

  {
    Medium m;
    SimNode& a = m.add(0xA1, 0);
    uint32_t id1 = a.router->addGroupChannel(k1);
    CHECK(id1 == groupChannelId(k1));
    CHECK(a.router->addGroupChannel(k1) == id1);   // same key: same channel
    CHECK(a.router->hasGroupChannel(id1));
    uint8_t k[32] = {};
    for (size_t i = 1; i < kMaxGroupChannels; ++i) {
      k[0] = static_cast<uint8_t>(i);
      CHECK(a.router->addGroupChannel(k) != 0);
    }
    k[0] = 99;
    CHECK(a.router->addGroupChannel(k) == 0);   // full
    CHECK(a.router->removeGroupChannel(id1));
    CHECK(!a.router->hasGroupChannel(id1));
    CHECK(!a.router->removeGroupChannel(id1));
    CHECK(a.router->addGroupChannel(k) != 0);   // room again
    // payload cap (with a position in the frame, the largest case)
    uint32_t id = a.router->addGroupChannel(k2) ? groupChannelId(k2) : 0;
    CHECK(id == 0);   // still full (8)
    a.router->removeGroupChannel(groupChannelId(k));
    id = a.router->addGroupChannel(k2);
    CHECK(id != 0);
    CHECK(a.router->sendChannel(id, std::vector<uint8_t>(Router::kChannelPayloadMax, 'x'), m.now) != 0);
    CHECK(a.router->sendChannel(id, std::vector<uint8_t>(Router::kChannelPayloadMax + 1, 'x'), m.now) == 0);
    CHECK(a.router->sendChannel(0x12345678, {'h', 'i'}, m.now) == 0);   // not joined
    m.run(5000);
    for (auto& f : m.frames) CHECK(f.size() <= kMaxFrame);
  }

  {
    // A B C D E F in a line, 2 km apart (range 2.5 km): neighbors only.
    // C holds no key but relays; X sits next to B on another channel.
    Medium m;
    m.identIntervalMs = 0;
    std::vector<SimNode*> n;
    for (int i = 0; i < 6; ++i) n.push_back(&m.add(0xC0 + i, 2.0 * i));
    SimNode& x = m.add(0xEE, 2.0, 0.5);
    uint32_t id = 0;
    for (int i : {0, 1, 3, 4, 5}) id = n[i]->router->addGroupChannel(k1);
    x.router->addGroupChannel(k2);
    m.run(3000);
    std::vector<uint8_t> text = {'m', 'e', 'e', 't', ' ', '@', '5'};
    uint32_t mid = n[0]->router->sendChannel(id, text, m.now);
    CHECK(mid != 0);
    m.run(20000);
    // hops: A sends (3 left), B relays (2), C (1), D (0): E hears D, F is out of reach
    CHECK(n[0]->app.chanMsgs.empty());   // not delivered to ourselves
    CHECK(n[1]->app.chanMsgs.size() == 1);
    CHECK(n[2]->app.chanMsgs.empty());   // relay without the key
    CHECK(n[3]->app.chanMsgs.size() == 1);
    CHECK(n[4]->app.chanMsgs.size() == 1);
    CHECK(n[5]->app.chanMsgs.empty());   // beyond channelHops
    CHECK(x.app.chanMsgs.empty());       // other channel
    if (n[4]->app.chanMsgs.size() == 1) {
      auto& got = n[4]->app.chanMsgs[0];
      CHECK(got.chan == id && got.src == 0xC0 && got.msgId == mid && got.text == text);
    }
    bool clear = true;
    for (auto& f : m.frames)
      if (std::search(f.begin(), f.end(), text.begin(), text.end()) != f.end()) clear = false;
    CHECK(clear);   // never on the air in clear
  }

  {
    // dense cluster: everyone hears everyone; duplicate suppression keeps the
    // flood small (the sender plus a few relays, not one per node)
    Medium m;
    m.identIntervalMs = 0;
    std::vector<SimNode*> n;
    for (int i = 0; i < 8; ++i) n.push_back(&m.add(0xD0 + i, 0.1 * i));
    uint32_t id = 0;
    for (auto* x : n) id = x->router->addGroupChannel(k1);
    m.run(3000);
    uint32_t before = m.count(PType::Data);
    n[0]->router->sendChannel(id, {'h', 'i'}, m.now);
    m.run(20000);
    uint32_t sent = m.count(PType::Data) - before;
    size_t got = 0;
    for (auto* x : n) got += x->app.chanMsgs.size();
    CHECK(got == 7);
    CHECK(sent <= 4);   // relays were heard: no re-sends either
    std::printf("  dense cluster: %u channel frames for 8 nodes\n", sent);
  }

  {
    // A - B, the first copy lost at B (a collision): A hears no relay, so it
    // re-sends, and B gets the message once
    Medium m;
    m.identIntervalMs = 0;
    SimNode& a = m.add(0xE1, 0);
    SimNode& b = m.add(0xE2, 1.5);
    uint32_t id = a.router->addGroupChannel(k1);
    b.router->addGroupChannel(k1);
    m.run(3000);
    int dropped = 0;
    m.drop = [&](int from, const uint8_t* buf, size_t) {
      bool chan = from == 0 && (buf[0] & 0x1F) == static_cast<uint8_t>(PType::Data);
      return chan && dropped++ == 0;
    };
    uint32_t before = m.count(PType::Data);
    a.router->sendChannel(id, {'o', 'k', '?'}, m.now);
    m.run(30000);
    CHECK(dropped >= 1);
    CHECK(b.app.chanMsgs.size() == 1);
    uint32_t sent = m.count(PType::Data) - before;
    CHECK(sent >= 3 && sent <= 4);   // original, one re-send, B's relay (and at most one more)
    std::printf("  lost first copy: %u channel frames, delivered %zu\n", sent, b.app.chanMsgs.size());
  }

  {
    // nobody around to hear it: no pointless re-sends
    Medium m;
    m.identIntervalMs = 0;
    SimNode& a = m.add(0xF1, 0);
    uint32_t id = a.router->addGroupChannel(k1);
    m.run(3000);
    uint32_t before = m.count(PType::Data);
    a.router->sendChannel(id, {'h', 'i'}, m.now);
    m.run(30000);
    CHECK(m.count(PType::Data) - before == 1);
  }
}

// ghostwaved's channel list (pi/channel_store.h): validation, duplicates,
// the limit, and persistence (mode 600) across a restart.
static void testChannelStore() {
  std::printf("channel store\n");
  char tmpl[] = "/tmp/gwchanXXXXXX";
  int fd = mkstemp(tmpl);
  CHECK(fd >= 0);
  close(fd);
  unlink(tmpl);   // start with no file
  std::string path = tmpl;
  uint8_t k1[32], k2[32];
  for (int i = 0; i < 32; ++i) k1[i] = static_cast<uint8_t>(i), k2[i] = static_cast<uint8_t>(255 - i);
  using R = ChannelStore::Result;
  {
    Medium m;
    SimNode& a = m.add(0xA7, 0);
    ChannelStore st(*a.router, path);
    std::string err;
    CHECK(st.load(err));   // missing file: empty
    CHECK(st.add("crew", k1, 32) == R::Ok);
    CHECK(st.add("crew", k1, 32) == R::Unchanged);
    CHECK(st.add("crew", k2, 32) == R::NameTaken);
    CHECK(st.add("other", k1, 32) == R::KeyTaken);
    CHECK(st.add("", k2, 32) == R::BadName);
    CHECK(st.add(std::string(17, 'x'), k2, 32) == R::BadName);
    CHECK(st.add("tab\there", k2, 32) == R::BadName);
    CHECK(st.add("short", k2, 31) == R::BadKey);
    CHECK(st.add("two", k2, 32) == R::Ok);
    CHECK(st.byName("crew") && st.byName("crew")->id == groupChannelId(k1));
    CHECK(a.router->hasGroupChannel(groupChannelId(k1)) && a.router->hasGroupChannel(groupChannelId(k2)));
    struct stat sb {};
    CHECK(stat(path.c_str(), &sb) == 0 && (sb.st_mode & 077) == 0);
    uint8_t k[32] = {};
    for (int i = 0; i < 6; ++i) {
      k[0] = static_cast<uint8_t>(10 + i);
      CHECK(st.add("c" + std::to_string(i), k, 32) == R::Ok);
    }
    k[0] = 99;
    CHECK(st.add("ninth", k, 32) == R::Full);
    CHECK(st.remove("c5") == R::Ok);
    CHECK(st.remove("c5") == R::NotFound);
    CHECK(!a.router->hasGroupChannel(groupChannelId(k)));
  }
  {
    // a restart: the file brings the same channels back into a new router
    Medium m;
    SimNode& a = m.add(0xA7, 0);
    ChannelStore st(*a.router, path);
    std::string err;
    CHECK(st.load(err));
    CHECK(st.list().size() == 7);
    CHECK(st.byName("two") && a.router->hasGroupChannel(groupChannelId(k2)));
    CHECK(!st.byName("c5"));
  }
  {
    FILE* f = std::fopen(path.c_str(), "w");
    std::fputs("not a channel line\n", f);
    std::fclose(f);
    Medium m;
    SimNode& a = m.add(0xA7, 0);
    ChannelStore st(*a.router, path);
    std::string err;
    CHECK(!st.load(err) && !err.empty());
  }
  unlink(path.c_str());
}

static void testLine() {
  std::printf("router: 5-node line, GEO forwarding\n");
  Medium m;
  for (int i = 0; i < 5; ++i) m.add(100 + i, 2.0 * i);
  m.run(5000);                      // initial beacons
  uint32_t before = m.count(PType::Data);
  auto& a = *m.nodes[0];
  auto& e = *m.nodes[4];
  a.router->addKnownPosition(104, e.pos, m.now);   // from the contact card
  uint32_t mid = a.router->send(104, {'h', 'i'}, m.now);
  m.run(30000);
  CHECK(e.app.got.size() == 1);
  CHECK(!e.app.got.empty() && e.app.got[0].first == 100);
  CHECK(e.app.msgRelays.size() == 1 && e.app.msgRelays[0] == 3);   // 1.17: 4 hops, 3 relays
  CHECK(a.app.delivered.size() == 1 && a.app.delivered[0] == mid);
  uint32_t dataTx = m.count(PType::Data) - before;
  std::printf("  data frames on air: %u (4 hops)\n", dataTx);
  CHECK(dataTx >= 4 && dataTx <= 6);
}

static void testDtnCarry() {
  std::printf("router: void -> store -> deliver when destination comes into range\n");
  Medium m;
  auto& a = m.add(200, 0);
  auto& b = m.add(201, 2);
  auto& d = m.add(202, 9);          // out of everyone's range
  m.run(5000);
  a.router->addKnownPosition(202, d.pos, m.now);
  a.router->send(202, {'s', 'o', 's'}, m.now);
  m.run(60000);
  CHECK(d.app.got.empty());
  CHECK(b.router->storeSize() == 1);  // B is the closest: it carries
  m.move(d, 3.5);                     // D hikes toward B; its next beacon triggers delivery
  m.run(120000);
  CHECK(d.app.got.size() == 1);
  CHECK(b.router->storeSize() == 0);
  CHECK(a.app.delivered.size() == 1);
}

static void testSpray() {
  std::printf("router: unknown destination -> spray -> deliver on encounter\n");
  Medium m;
  auto& a = m.add(300, 0);
  auto& b = m.add(301, 1.5);
  auto& c = m.add(302, 20);         // far away, position unknown to anyone
  m.run(5000);
  a.router->send(302, {'y', 'o'}, m.now);
  m.run(30000);
  CHECK(b.router->storeSize() == 1);  // B got half the copies
  CHECK(c.app.got.empty());
  m.move(c, 3.0);                     // C wanders near B
  m.run(120000);
  CHECK(c.app.got.size() == 1);
}

static void testDtnBloomOffers() {
  std::printf("router: DTN offers skip a neighbor whose Bloom filter holds the message\n");
  {
    // spray: B gets its copies from A, and must not hand half back to A
    Medium m;
    auto& a = m.add(320, 0);
    auto& b = m.add(321, 1.5);
    m.add(322, 40);
    m.run(5000);
    uint32_t before = m.count(PType::Data);
    a.router->send(322, {'y', 'o'}, m.now);
    m.run(45 * 60 * 1000);
    CHECK(a.router->storeSize() == 1 && b.router->storeSize() == 1);
    uint32_t data = m.count(PType::Data) - before;
    std::printf("  data frames, 2 holders over 45 min: %u\n", data);
    CHECK(data == 1);
    CHECK(a.router->stats().dtnOffersSkipped + b.router->stats().dtnOffersSkipped >= 1);
    // a neighbor that lacks it still gets a copy
    auto& d = m.add(323, 0.5, 0.5);
    m.run(45 * 60 * 1000);
    CHECK(d.router->storeSize() == 1);
  }
  {
    // a nearly full store: its filter says little, so it is ignored
    Medium m;
    auto& a = m.add(340, 0);
    auto& b = m.add(341, 60);
    m.add(342, 200);
    m.run(5000);
    for (int i = 0; i < 40; ++i) b.router->send(342, {'b', static_cast<uint8_t>(i)}, m.now);
    for (int i = 0; i < 8; ++i) a.router->send(342, {'a', static_cast<uint8_t>(i)}, m.now);
    m.run(1000);
    CHECK(a.router->storeSize() == 8 && b.router->storeSize() == 40);
    uint32_t skipped = a.router->stats().dtnOffersSkipped;
    m.move(b, 1.5);
    m.run(45 * 60 * 1000);
    CHECK(b.router->storeSize() == 48);          // all 8, false positives or not
    CHECK(a.router->stats().dtnOffersSkipped == skipped);
  }
}

static void testDuplicateSuppression() {
  std::printf("router: dense cluster, one forward per hop\n");
  Medium m;
  m.rangeM = 3000;
  m.add(400, 0);
  for (int i = 0; i < 8; ++i) m.add(410 + i, 1.5 + 0.1 * i, -0.4 + 0.1 * i);
  m.add(499, 4.0);
  m.run(5000);
  uint32_t before = m.count(PType::Data);
  m.nodes[0]->router->addKnownPosition(499, m.nodes.back()->pos, m.now);
  m.nodes[0]->router->send(499, {'x'}, m.now);
  m.run(30000);
  CHECK(m.nodes.back()->app.got.size() == 1);
  uint32_t dataTx = m.count(PType::Data) - before;
  std::printf("  data frames on air: %u (2 hops, 8 candidates)\n", dataTx);
  CHECK(dataTx <= 3);
}

static bool onAir(const Medium& m, const std::string& s) {
  for (auto& f : m.frames)
    if (std::search(f.begin(), f.end(), s.begin(), s.end()) != f.end()) return true;
  return false;
}

// Protocol 1.7: while a frame is being handled the router reports how it was
// heard, so the client link can attach it to messages, receipts and beacons.
// Outside a receive it reports nothing; lastHeard keeps the latest reading.
static void testRxSignal() {
  std::printf("router: rxSignal during callbacks, lastHeard after\n");
  Medium m;
  auto& a = m.add(700, 0);
  auto& b = m.add(701, 1.0);   // 1 km: the medium gives -129 + 20 * (1 - 1000/2500) = -117 dBm
  int d = 0;
  uint64_t at = 0;
  CHECK(!a.router->lastHeard(d, at));
  m.run(5000);
  CHECK(!b.app.neighborDbm.empty() && b.app.neighborDbm[0] == -117);
  CHECK(a.router->send(701, {'h', 'i'}, m.now) != 0);
  m.run(30000);
  CHECK(b.app.msgDbm.size() == 1 && b.app.msgDbm[0] == -117);
  CHECK(b.app.msgRelays.size() == 1 && b.app.msgRelays[0] == 0);   // 1.17: heard from the sender
  CHECK(a.app.deliveredDbm.size() == 1 && a.app.deliveredDbm[0] == -117);
  CHECK(!a.router->rxSignal(d));   // not inside a receive now
  CHECK(!a.router->rxRelays(d));
  CHECK(a.router->lastHeard(d, at) && d == -117 && at <= m.now);
  // whole dBm, rounded; wild readings clamped
  Router& r = *a.router;
  std::vector<uint8_t> junk = {0xFF};
  r.onReceive(junk.data(), junk.size(), -97.6f, m.now);   // undecodable: not a "heard" frame
  CHECK(r.lastHeard(d, at) && d == -117);
}

// Link ping: one hop, both directions measured; refused for non-neighbors,
// while one is out, and too soon after the last; unanswered after the timeout.
static void testLinkPing() {
  std::printf("router: link ping both ways, limits, timeout\n");
  Medium m;
  auto& a = m.add(800, 0);
  auto& b = m.add(801, 1.0);   // -117 dBm both ways in this medium
  using PR = Router::PingResult;
  CHECK(a.router->linkPing(801, m.now) == PR::NotNeighbor);   // no beacon heard yet
  m.run(5000);
  CHECK(a.router->linkPing(800, m.now) == PR::BadNode);
  CHECK(a.router->linkPing(801, m.now) == PR::Sent);
  CHECK(a.router->linkPing(801, m.now) == PR::Busy);
  m.run(3000);
  CHECK(a.app.pings.size() == 1 && a.app.pings[0].answered && a.app.pings[0].node == 801 &&
        a.app.pings[0].fwd == -117 && a.app.pings[0].rev == -117);
  CHECK(b.app.pings.empty() && b.app.got.empty());   // nothing shows up as a message on the target
  CHECK(a.router->linkPing(801, m.now) == PR::TooSoon);
  m.run(Router::kLinkPingGapMs);
  m.move(b, 50);   // out of range: the ping goes unanswered
  CHECK(a.router->linkPing(801, m.now) == PR::Sent);
  m.run(Router::kLinkPingTimeoutMs + 100);
  CHECK(a.app.pings.size() == 2 && !a.app.pings[1].answered);
}

// Multi-hop traceroute (probe collects): over a 5-node line every hop is
// listed both ways with the signal the receiving node measured; one reply;
// limits; nothing made up when it goes unanswered.
static void testTraceroute() {
  std::printf("router: traceroute over a 5-node line, both ways, limits\n");
  Medium m;
  for (int i = 0; i < 5; ++i) m.add(900 + i, 2.0 * i);   // 2 km apart: only neighbors hear each other
  auto& a = *m.nodes[0];
  auto& e = *m.nodes[4];
  using TS = Router::TraceStart;
  CHECK(a.router->traceroute(900, 4, m.now) == TS::BadNode);
  CHECK(a.router->traceroute(0, 4, m.now) == TS::BadNode);
  CHECK(a.router->traceroute(904, 9, m.now) == TS::BadHops);
  m.run(5000);
  const uint32_t before = m.count(PType::Diag);
  CHECK(a.router->traceroute(904, 0, m.now) == TS::Sent);   // 0 = the default, 5 hops
  CHECK(a.router->traceroute(904, 0, m.now) == TS::Busy);
  m.run(20000);
  CHECK(a.app.traces.size() == 1);
  if (a.app.traces.size() == 1) {
    const TraceResult& r = a.app.traces[0];
    CHECK(r.answered && r.target == 904);
    CHECK(r.forward.size() == 4 && r.back.size() == 4);
    const uint32_t out[4] = {901, 902, 903, 904}, back[4] = {903, 902, 901, 900};
    for (size_t i = 0; i < r.forward.size() && i < 4; ++i) {
      CHECK(r.forward[i].node == out[i]);
      CHECK(r.forward[i].rssiDbm == -125);   // 2 km of 2.5 km in this medium
    }
    for (size_t i = 0; i < r.back.size() && i < 4; ++i) CHECK(r.back[i].node == back[i] && r.back[i].rssiDbm == -125);
  }
  // One probe, one answer, each relayed once per node at most: no storm.
  const uint32_t diagFrames = m.count(PType::Diag) - before;
  std::printf("  trace frames on air: %u (4 hops each way)\n", diagFrames);
  CHECK(diagFrames >= 8 && diagFrames <= 10);
  CHECK(e.app.got.empty() && e.app.traces.empty());   // nothing shows up as a message on the target
  CHECK(a.router->traceroute(904, 0, m.now) == TS::TooSoon);

  // Too few hops allowed: the probe stops short and the trace goes unanswered.
  m.run(Router::kTraceGapMs);
  CHECK(a.router->traceroute(904, 2, m.now) == TS::Sent);
  m.run(Router::kTraceTimeoutMs + 100);
  CHECK(a.app.traces.size() == 2 && !a.app.traces.back().answered && a.app.traces.back().forward.empty() &&
        a.app.traces.back().back.empty());

  // A neighbor: one hop each way.
  CHECK(a.router->traceroute(901, 1, m.now) == TS::Sent);
  m.run(5000);
  CHECK(a.app.traces.size() == 3 && a.app.traces.back().answered && a.app.traces.back().forward.size() == 1 &&
        a.app.traces.back().forward[0].node == 901 && a.app.traces.back().back.size() == 1 &&
        a.app.traces.back().back[0].node == 900);
}

// Traceroute version 2 (protocol 1.20): every hop's SNR, as the radio that
// received the frame measured it. Version 1 probes from older origins are
// still relayed and answered in version 1; no SNR is made up for a radio
// that gave none.
static void testTraceSnr() {
  std::printf("router: traceroute SNR per hop (version 2) and version 1 interop\n");
  {
    Medium m;
    m.snr = true;
    for (int i = 0; i < 4; ++i) m.add(910 + i, 2.0 * i);
    auto& a = *m.nodes[0];
    m.run(5000);
    m.frames.clear();
    CHECK(a.router->traceroute(913, 0, m.now) == Router::TraceStart::Sent);
    m.run(20000);
    CHECK(a.app.traces.size() == 1 && a.app.traces[0].answered);
    if (a.app.traces.size() == 1) {
      const TraceResult& r = a.app.traces[0];
      CHECK(r.forward.size() == 3 && r.back.size() == 3);
      for (const auto* v : {&r.forward, &r.back})
        for (const auto& h : *v) CHECK(h.rssiDbm == -125 && h.snrQdb == -32);   // -125 dBm over -117: -8 dB
    }
    bool sawV2 = false;
    for (const auto& f : m.frames) {
      Packet p;
      if (decode(f.data(), f.size(), p) && p.type == PType::Diag && !p.payload.empty() && p.payload[1] >= 4)
        sawV2 |= p.payload[0] == diag::kTraceV2;
    }
    CHECK(sawV2);
  }
  {   // an older origin: version 1 out, version 1 back, SNR unknown throughout
    Medium m;
    m.snr = true;
    m.tweak = [](Config& c) { if (c.nodeId == 920) c.traceV1 = true; };
    for (int i = 0; i < 4; ++i) m.add(920 + i, 2.0 * i);
    auto& a = *m.nodes[0];
    m.run(5000);
    m.frames.clear();
    CHECK(a.router->traceroute(923, 0, m.now) == Router::TraceStart::Sent);
    m.run(20000);
    CHECK(a.app.traces.size() == 1 && a.app.traces[0].answered);
    if (a.app.traces.size() == 1) {
      const TraceResult& r = a.app.traces[0];
      CHECK(r.forward.size() == 3 && r.back.size() == 3);
      for (const auto* v : {&r.forward, &r.back})
        for (const auto& h : *v) CHECK(h.rssiDbm == -125 && h.snrQdb == diag::kSnrUnknown);
    }
    for (const auto& f : m.frames) {
      Packet p;
      if (decode(f.data(), f.size(), p) && p.type == PType::Diag && !p.payload.empty() && p.payload[1] >= 4)
        CHECK(p.payload[0] == diag::kTraceV1);
    }
  }
  {   // version 2 over radios that give no SNR: unknown, not zero
    Medium m;
    for (int i = 0; i < 3; ++i) m.add(930 + i, 2.0 * i);
    auto& a = *m.nodes[0];
    m.run(5000);
    CHECK(a.router->traceroute(932, 0, m.now) == Router::TraceStart::Sent);
    m.run(20000);
    CHECK(a.app.traces.size() == 1 && a.app.traces[0].answered);
    if (a.app.traces.size() == 1)
      for (const auto& h : a.app.traces[0].forward) CHECK(h.snrQdb == diag::kSnrUnknown);
  }
}

// A relay passes on at most kTraceRelayMax trace frames a minute.
static void testTraceRelayCap() {
  std::printf("router: traceroute relay cap\n");
  Medium m;
  auto& a = m.add(950, 0);
  auto& b = m.add(951, 2);
  m.run(5000);
  (void)a;
  uint32_t relayed = 0;
  // Probes for a node nobody has: b relays each one until its cap is used up.
  for (int i = 0; i < 10; ++i) {
    diag::Trace t;
    t.token = 100 + i, t.origin = 950, t.target = 0xABCDEF01;
    Packet p;
    p.type = PType::Diag, p.mode = Mode::ScopedFlood, p.src = 950, p.dst = t.target;
    p.msgId = 500 + i, p.hopsLeft = 4, p.prevHop = shortId(950);
    uint8_t buf[128];
    size_t n = diag::encodeTrace(t, buf, sizeof buf);
    p.payload.assign(buf, buf + n);
    uint8_t frame[kMaxFrame];
    size_t len = encode(p, frame, sizeof frame);
    const uint64_t fwdBefore = b.router->stats().forwarded;
    b.router->onReceive(frame, len, -100, m.now);
    relayed += static_cast<uint32_t>(b.router->stats().forwarded - fwdBefore);
    m.run(100);
  }
  CHECK(relayed == Router::kTraceRelayMax);
}

static void testEncryptedRouting() {
  std::printf("router: DM and channel AEAD over a 5-node line (relays hold no keys)\n");
  Medium m;
  for (int i = 0; i < 5; ++i) m.add(500 + i, 2.0 * i);
  auto& a = *m.nodes[0];
  auto& e = *m.nodes[4];
  uint8_t sa[32], se[32], pa[32], pe[32];
  fillKey(sa, 21);
  fillKey(se, 77);
  x25519Public(sa, pa);
  x25519Public(se, pe);
  a.router->setIdentityKey(sa);
  e.router->setIdentityKey(se);
  CHECK(a.router->addPeerKey(504, pe) && e.router->addPeerKey(500, pa));
  m.run(5000);
  a.router->addKnownPosition(504, e.pos, m.now);
  std::string secret = "meet at the saddle";
  CHECK(a.router->send(504, std::vector<uint8_t>(secret.begin(), secret.end()), m.now) != 0);
  m.run(30000);
  CHECK(e.app.got.size() == 1 && std::string(e.app.got[0].second.begin(), e.app.got[0].second.end()) == secret);
  CHECK(a.app.delivered.size() == 1);           // e2e ACK still comes back
  CHECK(!onAir(m, secret));                     // never on the air in clear
  for (int i = 1; i < 4; ++i) CHECK(m.nodes[i]->app.got.empty());

  // channel PSK: nodes 1 and 3 share it, node 2 relays without it
  uint8_t ck[32];
  fillKey(ck, 5);
  m.nodes[1]->router->setChannelKey(ck);
  m.nodes[3]->router->setChannelKey(ck);
  m.nodes[1]->router->addKnownPosition(503, m.nodes[3]->pos, m.now);
  std::string chan = "camp 2 by the lake";
  m.nodes[1]->router->send(503, std::vector<uint8_t>(chan.begin(), chan.end()), m.now);
  m.run(30000);
  CHECK(m.nodes[3]->app.got.size() == 1 && !onAir(m, chan));
  CHECK(m.nodes[1]->app.delivered.size() == 1);

  // a node with the wrong channel key cannot inject: the frame is dropped
  uint8_t bad[32];
  fillKey(bad, 6);
  m.nodes[2]->router->setChannelKey(bad);
  uint32_t authBefore = m.nodes[3]->router->stats().rxAuthFail;
  m.nodes[2]->router->addKnownPosition(503, m.nodes[3]->pos, m.now);
  m.nodes[2]->router->send(503, {'x'}, m.now);
  m.run(30000);
  CHECK(m.nodes[3]->app.got.size() == 1);
  CHECK(m.nodes[3]->router->stats().rxAuthFail > authBefore);
}

// G2 (DESIGN §9.1): the AEAD nonce is src || msg_id || 0, so a sealed frame's
// msg_id must never repeat for one source. It counts up from a saved mark,
// which is saved a block ahead before use, so a restart cannot reuse one.
static void testMsgIdCounter() {
  std::printf("router: sealed msg_ids count up from a saved mark, across restarts\n");
  std::vector<uint32_t> saved;
  Medium m;
  m.tweak = [&](Config& c) {
    if (c.nodeId != 700) return;
    c.msgIdStart = 5000;
    c.saveMsgIdLimit = [&saved](uint32_t lim) {
      saved.push_back(lim);
      return true;
    };
  };
  auto& a = m.add(700, 0);
  auto& b = m.add(701, 1);
  uint8_t sa[32], sb[32], pa[32], pb[32], ck[32];
  fillKey(sa, 31);
  fillKey(sb, 32);
  fillKey(ck, 33);
  x25519Public(sa, pa);
  x25519Public(sb, pb);
  a.router->setIdentityKey(sa);
  b.router->setIdentityKey(sb);
  CHECK(a.router->addPeerKey(701, pb) && b.router->addPeerKey(700, pa));
  uint32_t chan = a.router->addGroupChannel(ck);
  CHECK(saved.empty());   // nothing saved until an id is used
  std::vector<uint32_t> ids;
  for (int i = 0; i < 130; ++i)
    ids.push_back(i % 10 == 9 ? a.router->sendChannel(chan, {'c'}, m.now) : a.router->send(701, {'x'}, m.now));
  bool consecutive = true;
  for (size_t i = 0; i < ids.size(); ++i) consecutive = consecutive && ids[i] == 5000 + i;
  CHECK(consecutive);   // DMs and channel messages share one counter
  CHECK(saved.size() == 2 && saved[0] == 5128 && saved[1] == 5256);

  // the frame on the air opens with the v1 nonce and AD, built here by hand
  // with Monocypher: nothing changed for receivers, so older nodes read these
  // frames unchanged
  m.run(20000);
  {
    Packet q;
    bool found = false;
    for (auto it = m.frames.rbegin(); it != m.frames.rend() && !found; ++it)
      found = decode(it->data(), it->size(), q) && q.type == PType::Data && q.src == 700 && q.dst == 701;
    CHECK(found && q.encrypted && std::count(ids.begin(), ids.end(), q.msgId) == 1);
    uint8_t k[32], nonce[12] = {0}, ad[kHeaderSize + kPosSize + 1] = {0};
    CHECK(dmKey(sb, pa, k));
    auto put32 = [](uint8_t* o, uint32_t v) {
      for (int i = 0; i < 4; ++i) o[i] = static_cast<uint8_t>(v >> (8 * i));
    };
    put32(nonce, q.src);
    put32(nonce + 4, q.msgId);
    ad[0] = static_cast<uint8_t>((1 << 5) | static_cast<uint8_t>(PType::Data));
    ad[1] = static_cast<uint8_t>((q.prio << 6) | (q.hasSrcPos ? 1 << 3 : 0) | (1 << 1));
    put32(ad + 3, q.src);
    put32(ad + 7, q.dst);
    put32(ad + 11, q.msgId);
    size_t adLen = kHeaderSize;
    if (q.hasSrcPos) {
      packPos(q.srcPos, ad + kHeaderSize);
      ad[kHeaderSize + kPosSize] = q.srcAge;
      adLen += kPosSize + 1;
    }
    std::vector<uint8_t> plain(q.payload.size());
    crypto_aead_ctx ctx;
    crypto_aead_init_ietf(&ctx, k, nonce);
    CHECK(crypto_aead_read(&ctx, plain.data(), q.tag.data(), ad, adLen, q.payload.data(), q.payload.size()) == 0);
    CHECK(plain == std::vector<uint8_t>{'x'});
    Packet wrong = q;
    wrong.msgId ^= 1;   // the msg_id is part of the nonce: any other id fails
    CHECK(!aeadOpen(wrong, k, plain));
  }

  // restart: a router started from the saved mark goes on past every id used
  {
    Config c;
    c.nodeId = 700;
    c.allowPlaintextDm = false;
    c.msgIdStart = saved.back();
    c.saveMsgIdLimit = [&saved](uint32_t lim) {
      saved.push_back(lim);
      return true;
    };
    Router r(c, a.radio, a.app);
    r.setIdentityKey(sa);
    CHECK(r.addPeerKey(701, pb));
    uint32_t id = r.send(701, {'y'}, m.now);
    CHECK(id == 5256 && id > ids.back());
    CHECK(saved.back() == 5256 + 128);
  }
  // a mark that cannot be saved refuses the send rather than risk a reused nonce
  {
    Config c;
    c.nodeId = 700;
    c.msgIdStart = 9000;
    c.saveMsgIdLimit = [](uint32_t) { return false; };
    Router r(c, a.radio, a.app);
    r.setIdentityKey(sa);
    CHECK(r.addPeerKey(701, pb));
    CHECK(r.send(701, {'z'}, m.now) == 0);
    CHECK(r.stats().msgIdSaveFail == 1);
  }
  // nothing saved yet (a port without storage, or the first boot after an
  // update): a random start, so two runs of one node do not start together
  {
    Config c1, c2;
    c1.nodeId = c2.nodeId = 700;
    c1.rngSeed = 1;
    c2.rngSeed = 2;
    Router r1(c1, a.radio, a.app), r2(c2, a.radio, a.app);
    for (Router* r : {&r1, &r2}) {
      r->setIdentityKey(sa);
      CHECK(r->addPeerKey(701, pb));
    }
    uint32_t x1 = r1.send(701, {'1'}, m.now), x2 = r2.send(701, {'2'}, m.now);
    CHECK(x1 != 0 && x2 != 0 && x1 != x2);
    CHECK(r1.send(701, {'1'}, m.now) == x1 + 1);
  }
  // the end of the 32-bit space: no wrap back to ids already used
  {
    Config c;
    c.nodeId = 700;
    c.msgIdStart = 0xFFFFFFFEu;
    Router r(c, a.radio, a.app);
    r.setIdentityKey(sa);
    CHECK(r.addPeerKey(701, pb));
    CHECK(r.send(701, {'e'}, m.now) == 0xFFFFFFFEu);
    CHECK(r.send(701, {'f'}, m.now) == 0);
  }
}

static void testSosAckRepeats() {
  std::printf("router: a responder repeats its SOS ack, and the source reports it once\n");
  for (bool loseFirst : {false, true}) {
    Medium m;
    auto& a = m.add(600, 0);
    m.add(601, 2, 0, true);
    m.run(5000);
    int ackFrames = 0;
    m.drop = [&](int from, const uint8_t* buf, size_t) {
      return loseFirst && from == 1 && (buf[0] & 0x1F) == static_cast<uint8_t>(PType::SosAck) && ackFrames++ == 0;
    };
    CHECK(a.router->startSos("broken leg", 40, 3, m.now));
    m.run(5000);
    CHECK(a.app.sosAcks.size() == (loseFirst ? 0u : 1u));
    m.run(60000);
    CHECK(a.app.sosAcks.size() == 1 && a.app.sosAcks[0].first == 601);
    CHECK(m.count(PType::SosAck) == 3);   // the first, then two repeats, then silence
  }
}

static void testSosPartitionedChain() {
  std::printf("router: SOS spreads through a partitioned 4-node chain via a carrier\n");
  Medium m;
  auto& a = m.add(600, 0);                      // in trouble
  auto& b = m.add(601, 2, 0, true);             // hiker, a responder; will carry it
  auto& c = m.add(602, 9);                      // fixed node, other partition
  auto& d = m.add(603, 11);                     // fixed node, two hops from where b goes
  m.run(5000);
  CHECK(a.router->startSos("broken leg", 40, 3, m.now));
  CHECK(!a.router->startSos("again", 40, 3, m.now + 1000));   // 1 SOS per 60 s
  m.run(10000);
  uint16_t seq = 0;
  CHECK(b.router->hasSos(600, &seq) && seq == 1);
  CHECK(b.app.sos.size() == 1 && b.app.sos[0].text == "broken leg" && b.app.sos[0].battery == 40);
  CHECK(b.app.sos[0].pos.valid && distanceM(b.app.sos[0].pos, a.pos) < 5);
  CHECK(a.app.sosAcks.size() == 1 && a.app.sosAcks[0].first == 601);   // "help acknowledged"
  CHECK(!c.router->hasSos(600) && !d.router->hasSos(600));

  m.move(b, 7.5);                               // b walks into c's range (and out of a's)
  m.run(90000);
  CHECK(c.router->hasSos(600, &seq) && seq == 1);
  CHECK(d.router->hasSos(600, &seq) && seq == 1);
  CHECK(d.app.sos.size() == 1 && d.app.sos[0].text == "broken leg");

  // b leaves long enough to become a "new" neighbor again, then returns: c
  // and d already hold seq 1, and their beacon Bloom filters say so: no offers
  m.move(b, 30);
  m.run(25 * 60 * 1000);
  m.move(b, 7.5);
  uint32_t sosBefore = m.count(PType::Sos);
  m.run(3 * 60 * 1000);
  CHECK(m.count(PType::Sos) == sosBefore);

  // b goes back to a, picks up a's newest seq and carries it over: it supersedes seq 1
  m.move(b, 2);
  m.run(6 * 60 * 1000);
  uint16_t aSeq = 0;
  CHECK(b.router->hasSos(600, &aSeq) && aSeq > 1);
  m.move(b, 30);
  m.run(25 * 60 * 1000);
  m.move(b, 7.5);
  m.run(3 * 60 * 1000);
  CHECK(c.router->hasSos(600, &seq) && seq == aSeq);
  CHECK(d.router->hasSos(600, &seq) && seq == aSeq);
  CHECK(d.router->sosCount() == 1 && d.app.sos.size() == 2);

  // stored for 24 h after the last update, then dropped
  a.router->stopSos();
  m.move(b, 30);                                // out of everyone's range
  m.run(25ull * 3600 * 1000, 1000);   // coarse steps: nobody is in range
  CHECK(d.router->sosCount() == 0 && c.router->sosCount() == 0);
}

static void testSosLostOffer() {
  std::printf("router: a lost SOS offer is re-offered once the neighbor's Bloom filter still lacks it\n");
  Medium m;
  auto& a = m.add(600, 0);
  auto& b = m.add(601, 2);
  auto& c = m.add(602, 9);
  auto& d = m.add(603, 11);
  int bi = b.radio.idx;
  int lost = 0;
  auto sosFrames = [&] {   // SOS frames not sent by a (a re-sends its own every 5 min)
    uint32_t n = 0;
    for (auto& f : m.frames) {
      Packet p;
      n += decode(f.data(), f.size(), p) && p.type == PType::Sos && p.prevHop != shortId(600);
    }
    return n;
  };
  // b's first offer to c collides with a hidden terminal: nobody hears it
  m.drop = [&](int from, const uint8_t* buf, size_t len) {
    Packet p;
    if (from != bi || lost || !decode(buf, len, p)) return false;
    if (p.type != PType::Sos || p.nextHop != shortId(602)) return false;
    ++lost;
    return true;
  };
  m.run(5000);
  CHECK(a.router->startSos("broken leg", 40, 3, m.now));
  m.run(10000);
  CHECK(b.router->hasSos(600));
  m.move(b, 7.5);
  uint64_t met = m.now;
  uint32_t sosBefore = sosFrames(), beaconsBefore = m.count(PType::Beacon);
  while (!c.router->hasSos(600) && m.now - met < 15 * 60 * 1000) m.run(1000);
  CHECK(lost == 1);
  CHECK(c.router->hasSos(600));
  CHECK(m.now - met <= 3 * 60 * 1000);          // was 15-20 min before the re-offer
  m.run(30000);
  CHECK(d.router->hasSos(600));
  // bounded: one re-offer, plus a probe beacon from b and c's answer
  CHECK(sosFrames() - sosBefore <= 4);
  CHECK(m.count(PType::Beacon) - beaconsBefore <= 8);

  // once c and d hold it, their Bloom filters stop further offers and probes
  sosBefore = sosFrames();
  beaconsBefore = m.count(PType::Beacon);
  m.run(20 * 60 * 1000);
  CHECK(sosFrames() == sosBefore);
  // c, d, b: one 15-min beacon each; a may add its recovery retries, since it
  // still holds its SOS and its only neighbor (b) goes stale in this window
  CHECK(m.count(PType::Beacon) - beaconsBefore <= 7);
}

// The vmesh failure (docs/verification/SOS_RELIABILITY.md): b, carrying an
// SOS, beacons; c and d both answer within 0.2-2 s. b's offer to c used to go
// out as soon as c's answer arrived, while d (which cannot hear b) was still
// to answer: d's beacon then collided with the offer at c. The offer now
// waits until the answers to b's beacon are done.
static void testSosOfferAfterBeaconAnswers() {
  std::printf("router: an SOS offer waits until neighbors have answered the carrier's beacon\n");
  int checked = 0;
  for (uint64_t seed = 1; seed <= 12; ++seed) {
    Medium m;
    m.tweak = [seed](Config& c) { c.rngSeed = seed * 1000 + c.nodeId; };
    auto& a = m.add(600, 0);
    auto& b = m.add(601, 2);
    auto& c = m.add(602, 9);
    m.add(603, 10.5);   // d: 1.5 km past c, out of b's hearing once b is at 8 km
    m.run(5000);
    CHECK(a.router->startSos("broken leg", 40, 3, m.now));
    m.run(10000);
    CHECK(b.router->hasSos(600));
    m.frames.clear(), m.frameAt.clear();
    m.move(b, 8);
    const uint64_t met = m.now;
    while (!c.router->hasSos(600) && m.now - met < 5 * 60 * 1000) m.run(500);
    CHECK(c.router->hasSos(600));
    // the first offer from b to c, and the last beacon b sent before it
    uint64_t offerAt = 0, beaconAt = 0;
    for (size_t i = 0; i < m.frames.size() && !offerAt; ++i) {
      Packet p;
      if (!decode(m.frames[i].data(), m.frames[i].size(), p) || p.prevHop != shortId(601)) continue;
      if (p.type == PType::Beacon) beaconAt = m.frameAt[i];
      if (p.type == PType::Sos && p.nextHop == shortId(602)) offerAt = m.frameAt[i];
    }
    if (!offerAt || !beaconAt) continue;   // met by c's beacon first: nothing to wait for
    ++checked;
    CHECK(offerAt >= beaconAt + 2000);   // the answer window is over
    CHECK(offerAt >= beaconAt + 5000);   // and IDENT asks prompted by the beacon
    // no answer to b's beacon from c or d starts after the offer
    for (size_t i = 0; i < m.frames.size(); ++i) {
      Packet p;
      if (m.frameAt[i] < offerAt || m.frameAt[i] > beaconAt + 4000) continue;
      if (decode(m.frames[i].data(), m.frames[i].size(), p) && p.type == PType::Beacon)
        CHECK(p.src != 602 && p.src != 603);
    }
  }
  std::printf("  offers checked after a carrier beacon: %d of 12 runs\n", checked);
  CHECK(checked >= 4);
}

// The other vmesh case: b, carrying an SOS and a DM for d, meets c and d.
// It hands the DM to d and d answers with an ACK at once; b's offer to c
// went out right behind the DATA, and where c hears d but b does not, d's
// ACK collided with it at c. An offer now waits out the answers to the last
// DATA or ACK b sent: the ACK, or a relay of the DATA (up to 4 airtimes).
// It also waits out answers to the last beacon b heard (seed 18: c's beacon
// prompted b's offer, and d answered that beacon on top of it).
static void testSosOfferAfterDataAnswers() {
  std::printf("router: an SOS offer waits until answers to the carrier's last DATA or heard beacon are done\n");
  int checked = 0, afterBeacon = 0, afterHeardData = 0;
  for (uint64_t seed = 1; seed <= 12; ++seed) {
    Medium m;
    m.tweak = [seed](Config& c) { c.rngSeed = seed * 1000 + c.nodeId; };
    auto& a = m.add(600, 0);
    auto& b = m.add(601, 2);
    m.add(602, 9.5);
    auto& d = m.add(603, 10);
    m.run(5000);
    a.router->addKnownPosition(603, d.pos, m.now);
    CHECK(a.router->send(603, {'o', 'k'}, m.now));
    CHECK(a.router->startSos("broken leg", 40, 3, m.now));
    m.run(60000);
    CHECK(b.router->hasSos(600) && b.router->storeSize() == 1);
    m.frames.clear(), m.frameAt.clear();
    m.move(b, 8);
    m.run(4 * 60 * 1000);
    CHECK(d.app.got.size() == 1);
    // each offer from b, against the last DATA or ACK b sent before it
    uint64_t dataAt = 0, heardBeaconAt = 0, heardDataAt = 0;
    uint32_t dataAir = 0, heardDataAir = 0;
    for (size_t i = 0; i < m.frames.size(); ++i) {
      Packet p;
      if (!decode(m.frames[i].data(), m.frames[i].size(), p)) continue;
      if (p.type == PType::Beacon && (p.src == 602 || p.src == 603)) heardBeaconAt = m.frameAt[i];
      if ((p.type == PType::Data || p.type == PType::Ack) && p.prevHop != shortId(601)) {
        heardDataAt = m.frameAt[i];   // c's relay, d's ACK: their own answers may follow
        heardDataAir = airtimeMs(Config{}.phy, m.frames[i].size());
      }
      if (p.prevHop != shortId(601)) continue;
      if (p.type == PType::Sos && p.nextHop != 0 && heardDataAt && m.frameAt[i] - heardDataAt < 10000) {
        ++afterHeardData;
        CHECK(m.frameAt[i] >= heardDataAt + 3ull * heardDataAir);
      }
      if (p.type == PType::Sos && p.nextHop != 0 && heardBeaconAt && m.frameAt[i] - heardBeaconAt < 10000) {
        ++afterBeacon;
        CHECK(m.frameAt[i] >= heardBeaconAt + 2000);
      }
      if (p.type == PType::Data || p.type == PType::Ack) {
        dataAt = m.frameAt[i];
        dataAir = airtimeMs(Config{}.phy, m.frames[i].size());
      } else if (p.type == PType::Sos && p.nextHop != 0 && dataAt && m.frameAt[i] - dataAt < 10000) {
        ++checked;
        CHECK(m.frameAt[i] >= dataAt + 4ull * dataAir);
      }
    }
  }
  std::printf("  offers checked after a carrier DATA: %d, after a heard beacon: %d, after a heard DATA/ACK: %d\n",
              checked, afterBeacon, afterHeardData);
  CHECK(checked >= 4 && afterBeacon >= 4 && afterHeardData >= 4);
}

static uint32_t identity(uint8_t seed[32], uint8_t start);

// With identity keys, a carrier meeting a node whose key it lacks asks for
// its IDENT, and the node answers 0.1-1 s later: an offer waits that out.
static void testSosOfferAfterIdentAsk() {
  std::printf("router: an SOS offer waits for the answer to the carrier's IDENT ask\n");
  int asked = 0;
  for (uint8_t seed = 1; seed <= 12; ++seed) {
    Medium m;
    m.tweak = [seed](Config& c) { c.rngSeed = seed * 1000ull + c.nodeId; };
    uint8_t sb[32], sc[32];
    const uint32_t idb = identity(sb, static_cast<uint8_t>(10 * seed));
    const uint32_t idc = identity(sc, static_cast<uint8_t>(10 * seed + 130));
    auto& a = m.add(600, 0);
    auto& b = m.add(idb, 2);
    auto& c = m.add(idc, 9);
    CHECK(b.router->setSigningKey(sb, "b") && c.router->setSigningKey(sc, "c"));
    m.run(5000);
    CHECK(a.router->startSos("broken leg", 40, 3, m.now));
    m.run(30000);
    CHECK(b.router->hasSos(600));
    m.frames.clear(), m.frameAt.clear();
    m.move(b, 8);
    m.run(3 * 60 * 1000);
    CHECK(c.router->hasSos(600));
    uint64_t askAt = 0;
    uint32_t askAir = 0;
    for (size_t i = 0; i < m.frames.size(); ++i) {
      Packet p;
      if (!decode(m.frames[i].data(), m.frames[i].size(), p) || p.prevHop != shortId(idb)) continue;
      if (p.type == PType::Ident && p.dst == idc) {
        askAt = m.frameAt[i];
        askAir = airtimeMs(Config{}.phy, m.frames[i].size());
      }
      if (p.type == PType::Sos && p.nextHop == shortId(idc) && askAt && m.frameAt[i] - askAt < 10000) {
        ++asked;
        CHECK(m.frameAt[i] >= askAt + askAir + 1000);
      }
    }
  }
  std::printf("  offers checked after an IDENT ask: %d of 12 runs\n", asked);
  CHECK(asked >= 4);
}

// A DATA b hears from others (a relay, a DM between two of its neighbors)
// may draw answers b can't hear. Each seed runs twice: once to find when b's
// offer goes out, then with a DATA heard 100 ms before that; the offer must
// then wait out that frame's answers (3 of its airtimes).
static void testSosOfferAfterHeardData() {
  std::printf("router: an SOS offer waits for answers to a DATA the carrier hears\n");
  Packet heard;
  heard.type = PType::Data;
  heard.mode = Mode::Unicast;
  heard.src = 0x777;
  heard.dst = 0x778;
  heard.msgId = 0x1234;
  heard.hopsLeft = 3;
  heard.prevHop = 0x777;
  heard.nextHop = 0x778;
  heard.payload.assign(80, 0x5A);
  uint8_t buf[kMaxFrame];
  const size_t len = encode(heard, buf, sizeof buf);
  CHECK(len > 0);
  const uint32_t dur = airtimeMs(Config{}.phy, len);
  auto firstOffer = [](Medium& m) -> uint64_t {
    for (size_t i = 0; i < m.frames.size(); ++i) {
      Packet p;
      if (decode(m.frames[i].data(), m.frames[i].size(), p) && p.type == PType::Sos && p.prevHop == shortId(601) &&
          p.nextHop == shortId(602))
        return m.frameAt[i];
    }
    return 0;
  };
  int checked = 0;
  for (uint64_t seed = 1; seed <= 6; ++seed) {
    uint64_t t0 = 0;
    for (int pass = 0; pass < 2; ++pass) {
      Medium m;
      m.tweak = [seed](Config& c) { c.rngSeed = seed * 1000 + c.nodeId; };
      auto& a = m.add(600, 0);
      auto& b = m.add(601, 2);
      m.add(602, 9);
      m.run(5000);
      CHECK(a.router->startSos("broken leg", 40, 3, m.now));
      m.run(10000);
      m.frames.clear(), m.frameAt.clear();
      m.move(b, 8);
      if (pass == 0) {
        m.run(2 * 60 * 1000);
        t0 = firstOffer(m);
        continue;
      }
      if (t0 < m.now + 200) break;   // too early to inject before it
      m.run(t0 - 100 - m.now);
      b.router->onReceive(buf, len, -110.f, m.now);
      m.run(2 * 60 * 1000);
      const uint64_t t1 = firstOffer(m);
      ++checked;
      CHECK(t1 >= t0 - 100 + 3ull * dur);
    }
  }
  std::printf("  offers checked: %d of 6 seeds\n", checked);
  CHECK(checked >= 3);
}

// The answer holds are capped: traffic heard every second, each frame
// restarting the hold, must not keep an offer off the air for good.
static void testSosOfferHoldCapped() {
  std::printf("router: a busy channel holds an SOS offer back at most 10 s\n");
  Medium m;
  auto& a = m.add(600, 0);
  auto& b = m.add(601, 2);
  auto& c = m.add(602, 9);
  m.run(5000);
  CHECK(a.router->startSos("broken leg", 40, 3, m.now));
  m.run(10000);
  CHECK(b.router->hasSos(600));
  m.move(b, 8);
  const uint64_t met = m.now;
  Packet chatter;   // a DM between two nodes b hears and c doesn't, once a second
  chatter.type = PType::Data;
  chatter.mode = Mode::Unicast;
  chatter.src = 0x777;
  chatter.dst = 0x778;
  chatter.hopsLeft = 3;
  chatter.prevHop = 0x777;
  chatter.nextHop = 0x778;
  chatter.payload.assign(60, 0x5A);
  uint8_t buf[kMaxFrame];
  CHECK(encode(chatter, buf, sizeof buf) > 0);
  while (!c.router->hasSos(600) && m.now - met < 60 * 1000) {
    chatter.msgId = static_cast<uint32_t>(m.now);
    size_t len = encode(chatter, buf, sizeof buf);
    b.router->onReceive(buf, len, -110.f, m.now);
    m.run(1000);
  }
  CHECK(c.router->hasSos(600));
  CHECK(m.now - met <= 20 * 1000);   // meeting, the offer's own jitter, then at most 10 s held
}

// An offer made on a beacon heard near the floor is likely lost (the beacon
// rode a fade): the neighbor is re-checked after about 15 s, not 60 s, at most
// twice; then the normal backoff. A strong link keeps the 60 s gap.
static void testSosWeakLinkQuickRecheck() {
  std::printf("router: an SOS offer on a weak link is re-checked after 15 s, at most twice\n");
  // b's offers to c: times, and how long until c holds the SOS
  struct Out { std::vector<uint64_t> offers; uint64_t got = 0; };
  auto scenario = [](double bKm, bool snr, int dropOffers, uint64_t settleMs = 70000) {
    Medium m;
    m.snr = snr;
    auto& a = m.add(600, 0);
    auto& b = m.add(601, 2);
    auto& c = m.add(602, 9);
    int bi = b.radio.idx, dropped = 0;
    Out out;
    m.drop = [&](int from, const uint8_t* buf, size_t len) {
      Packet p;
      if (from != bi || !decode(buf, len, p) || p.type != PType::Sos || p.nextHop != shortId(602)) return false;
      out.offers.push_back(m.now);
      return dropped++ < dropOffers;
    };
    m.run(5000);
    CHECK(a.router->startSos("broken leg", 40, 3, m.now));
    m.run(settleMs);   // 70 s: past the 60 s in which b's own flood may still spread
    CHECK(b.router->hasSos(600));
    m.move(b, bKm);
    const uint64_t met = m.now;
    while (!c.router->hasSos(600) && m.now - met < 12 * 60 * 1000) m.run(500);
    out.got = c.router->hasSos(600) ? m.now : 0;
    return out;
  };
  for (bool snr : {false, true}) {
    Out weak = scenario(6.8, snr, 1);   // 2.2 km: 2.4 dB over the floor
    CHECK(weak.offers.size() >= 2 && weak.got);
    if (weak.offers.size() >= 2) {
      const uint64_t gap = weak.offers[1] - weak.offers[0];
      std::printf("  weak link (%s): re-offer after %llu ms\n", snr ? "SNR" : "RSSI", (unsigned long long)gap);
      CHECK(gap >= 15000 && gap <= 35000);
    }
  }
  // b leaves right after hearing the SOS: the quick re-check isn't held back
  // by the 60 s in which b's own flood might still have reached c
  Out early = scenario(6.8, false, 1, 10000);
  CHECK(early.offers.size() >= 2 && early.got);
  if (early.offers.size() >= 2) {
    std::printf("  weak link, b just heard the SOS: re-offer after %llu ms\n",
                (unsigned long long)(early.offers[1] - early.offers[0]));
    CHECK(early.offers[1] - early.offers[0] <= 35000);
  }
  Out strong = scenario(8, false, 1);   // 1 km: 12 dB over the floor
  CHECK(strong.offers.size() >= 2 && strong.got);
  if (strong.offers.size() >= 2) CHECK(strong.offers[1] - strong.offers[0] >= 60000);
  // every offer lost on a weak link: two quick re-checks, then 60 s, 120 s, ...
  Out lost = scenario(6.8, false, 100);
  std::printf("  weak link, every offer lost: %zu offers\n", lost.offers.size());
  CHECK(lost.offers.size() >= 4);
  if (lost.offers.size() >= 4) {
    CHECK(lost.offers[1] - lost.offers[0] <= 35000);
    CHECK(lost.offers[2] - lost.offers[1] <= 35000);
    CHECK(lost.offers[3] - lost.offers[2] >= 60000);
  }
}

// A beacon that still lacks the seq proves the last offer was lost; when it is
// clearly stronger than the beacon that offer was made on (b walked closer),
// b offers again at once instead of waiting out the 60 s gap.
static void testSosReofferOnBetterLink() {
  std::printf("router: an SOS is re-offered at once when the link has clearly improved\n");
  auto run = [](bool walkCloser) {
    Medium m;
    m.tweak = [](Config& c) { c.beaconMinMs = 20 * 1000; };
    auto& a = m.add(600, 0);
    auto& b = m.add(601, 2);
    auto& c = m.add(602, 9);
    int bi = b.radio.idx, dropped = 0;
    std::vector<uint64_t> offers;
    m.drop = [&](int from, const uint8_t* buf, size_t len) {
      Packet p;
      if (from != bi || !decode(buf, len, p) || p.type != PType::Sos || p.nextHop != shortId(602)) return false;
      offers.push_back(m.now);
      return dropped++ < 1;
    };
    m.run(5000);
    CHECK(a.router->startSos("broken leg", 40, 3, m.now));
    m.run(70000);
    m.move(b, 7.8);   // 1.2 km from c: 10.4 dB over the floor, not weak
    while (offers.empty() && m.now < 10 * 60 * 1000) m.run(100);
    m.run(5000);
    if (walkCloser) m.move(b, 8.8);
    // c moves 300 m east, so it beacons (still lacking the seq) at its next
    // chance: b hears it at 17 dB if b came closer, about 10 dB if not
    m.move(c, 9, 0.3);
    const uint64_t moved = m.now;
    while (!c.router->hasSos(600) && m.now - moved < 10 * 60 * 1000) m.run(100);
    CHECK(c.router->hasSos(600) && offers.size() >= 2);
    return offers.size() >= 2 ? offers[1] - offers[0] : 0;
  };
  const uint64_t closer = run(true), same = run(false);
  std::printf("  re-offer after %llu ms (walked closer), %llu ms (stayed)\n", (unsigned long long)closer,
              (unsigned long long)same);
  CHECK(same >= 60000);
  CHECK(closer > 0 && closer < 45000);
}

static void testSosKnownNeighbor() {
  std::printf("router: an SOS reaches a neighbor heard before the carrier picked it up\n");
  Medium m;
  auto& a = m.add(600, 0);
  auto& b = m.add(601, 7.5);                    // starts next to c: each knows the other
  auto& c = m.add(602, 9);
  m.run(5000);
  m.move(b, 2);
  CHECK(a.router->startSos("broken leg", 40, 3, m.now));
  m.run(10000);
  CHECK(b.router->hasSos(600) && !c.router->hasSos(600));
  m.move(b, 7);                                 // back within 20 min, 10 s after hearing it
  uint64_t met = m.now;
  while (!c.router->hasSos(600) && m.now - met < 15 * 60 * 1000) m.run(1000);
  CHECK(c.router->hasSos(600));
  CHECK(m.now - met <= 2 * 60 * 1000);
}

static void testSosEarlyResend() {
  std::printf("router: an SOS originator re-sends early when no neighbor relays its first frame\n");
  auto ownFrames = [](Medium& m) {   // SOS frames sent by 600 itself
    uint32_t n = 0;
    for (auto& f : m.frames) {
      Packet p;
      n += decode(f.data(), f.size(), p) && p.type == PType::Sos && p.src == 600 && p.prevHop == shortId(600);
    }
    return n;
  };
  {   // the first frame is lost at the only neighbor (it was transmitting)
    Medium m;
    auto& a = m.add(600, 0);
    auto& b = m.add(601, 2);
    int ai = a.radio.idx;
    int lost = 0;
    m.drop = [&](int from, const uint8_t* buf, size_t len) {
      Packet p;
      if (from != ai || lost || !decode(buf, len, p) || p.type != PType::Sos) return false;
      ++lost;
      return true;
    };
    m.run(5000);                                // beacons: a knows b
    CHECK(a.router->startSos("broken leg", 40, 3, m.now));
    uint64_t t0 = m.now;
    m.run(5000);
    CHECK(lost == 1 && !b.router->hasSos(600));
    while (!b.router->hasSos(600) && m.now - t0 < 5 * 60 * 1000) m.run(500);
    uint16_t seq = 0;
    CHECK(b.router->hasSos(600, &seq) && seq == 1);
    CHECK(m.now - t0 <= 30 * 1000);             // was 5 min (the next repeat)
    m.run(2 * 60 * 1000);
    CHECK(ownFrames(m) == 2);                   // b's relay stops further re-sends
    m.run(10 * 60 * 1000);
    CHECK(ownFrames(m) == 4);                   // the 5-min repeats only: echo heard once is enough
  }
  {   // first frame heard and relayed: no re-send
    Medium m;
    auto& a = m.add(600, 0);
    m.add(601, 2);
    m.run(5000);
    CHECK(a.router->startSos("broken leg", 40, 3, m.now));
    m.run(2 * 60 * 1000);
    CHECK(ownFrames(m) == 1);
  }
  {   // nobody around: nothing to re-send to (a newcomer gets an offer instead)
    Medium m;
    auto& a = m.add(600, 0);
    m.run(5000);
    CHECK(a.router->startSos("broken leg", 40, 3, m.now));
    m.run(2 * 60 * 1000);
    CHECK(ownFrames(m) == 1);
  }
  {   // every frame lost: two early re-sends per seq, then the 5-min repeat
    Medium m;
    auto& a = m.add(600, 0);
    int ai = a.radio.idx;
    m.add(601, 2);
    m.drop = [&](int from, const uint8_t* buf, size_t len) {
      Packet p;
      return from == ai && decode(buf, len, p) && p.type == PType::Sos;
    };
    m.run(5000);
    CHECK(a.router->startSos("broken leg", 40, 3, m.now));
    m.run(4 * 60 * 1000);
    CHECK(ownFrames(m) == 3);
  }
}

static void testSosBusyChannel() {
  std::printf("router: SOS echo waits start at transmission, including a queued retry\n");
  Medium m;
  auto& a = m.add(600, 0);
  m.add(601, 2);
  m.run(5000);   // learn a fresh neighbor before holding the originator's channel busy
  std::vector<uint64_t> sent;
  std::vector<Packet> packets;
  m.drop = [&](int from, const uint8_t* buf, size_t len) {
    Packet p;
    if (from != a.radio.idx || !decode(buf, len, p) || p.type != PType::Sos) return false;
    sent.push_back(m.now);
    packets.push_back(p);
    return true;   // no echo: exercise both early retries
  };
  a.radio.busy = true;
  CHECK(a.router->startSos("busy channel", 40, 3, m.now));
  m.run(44990);
  CHECK(sent.empty());
  CHECK(a.router->stats().sosTx == 1);   // no retries queued while the first frame waits
  a.radio.busy = false;
  while (sent.empty() && m.now < 52000) m.run(10);
  CHECK(sent.size() == 1);
  if (sent.empty()) return;
  const uint64_t first = sent[0];
  m.run(14000);
  CHECK(sent.size() == 1);              // a full 15 s minimum after it actually left
  // Hold the first retry in the queue past its next nominal echo deadline.
  a.radio.busy = true;
  m.run(45000);
  CHECK(sent.size() == 1);
  CHECK(a.router->stats().sosTx == 2);   // exactly one pending retry
  a.radio.busy = false;
  const uint64_t released = m.now;
  while (sent.size() < 2 && m.now - released < 2000) m.run(10);
  CHECK(sent.size() == 2);
  if (sent.size() < 2) return;
  CHECK(sent[1] - first >= 15000);
  const uint64_t retry = sent[1];
  m.run(29980);
  CHECK(sent.size() == 2);              // second echo wait is a full 30 s after retry TX
  while (sent.size() < 3 && m.now - retry < 36000) m.run(10);
  CHECK(sent.size() == 3);
  if (sent.size() < 3) return;
  CHECK(sent[2] - retry >= 30000 && sent[2] - retry <= 36000);
  for (const auto& p : packets) {
    CHECK(p.msgId == packets[0].msgId);
    CHECK(p.payload == packets[0].payload);   // retries keep the same SOS sequence and body
  }
  m.run(60000);
  CHECK(sent.size() == 3);              // still bounded to two early retries
}

static void testSosRadioFailure() {
  std::printf("router: a failed radio transmit still gets a bounded SOS retry\n");
  Medium m;
  auto& a = m.add(600, 0);
  auto& b = m.add(601, 2);
  m.run(5000);
  a.radio.failSos = 1;
  CHECK(a.router->startSos("radio failure", 40, 3, m.now));
  m.run(5000);
  CHECK(a.radio.failSos == 0 && !b.router->hasSos(600));
  m.run(25000);
  CHECK(b.router->hasSos(600));
  CHECK(a.router->stats().sosTx == 2);
  m.run(60000);
  CHECK(a.router->stats().sosTx == 2);   // the neighbor's echo stops further retries
}

static void testSosCarrierRadioFailure() {
  std::printf("router: carrier recovers from a rejected SOS offer to a new partition\\n");
  Medium m;
  auto& a = m.add(600, 0);
  auto& b = m.add(601, 2);
  auto& c = m.add(602, 9);
  m.run(5000);
  CHECK(a.router->startSos("carrier retry", 40, 3, m.now));
  m.run(10000);
  CHECK(b.router->hasSos(600));
  CHECK(!c.router->hasSos(600));

  // The radio refuses the first offer when the carrier reaches a new
  // partition. A removed queue entry must not remain pending forever.
  b.radio.failSos = 1;
  m.move(b, 7.5);
  m.run(180000);
  CHECK(b.radio.failSos == 0);
  CHECK(c.router->hasSos(600));
}

static void testSosStopRestart() {
  std::printf("router: stopping and replacing SOS cancels queued originator frames\n");
  auto ownPackets = [](const Medium& m) {
    std::vector<Packet> out;
    for (const auto& f : m.frames) {
      Packet p;
      if (decode(f.data(), f.size(), p) && p.type == PType::Sos &&
          p.src == 600 && p.prevHop == shortId(600)) out.push_back(p);
    }
    return out;
  };
  {   // stop before the initial frame ever leaves a busy queue
    Medium m;
    auto& a = m.add(600, 0);
    m.add(601, 2);
    m.run(5000);
    a.radio.busy = true;
    CHECK(a.router->startSos("cancel queued SOS", 40, 3, m.now));
    m.run(5000);
    a.router->stopSos();
    a.router->stopSos();   // idempotent
    CHECK(!a.router->sosActive());
    CHECK(a.router->hasSos(600));   // stop is not a network-wide recall; retain the stored seq
    a.radio.busy = false;
    m.run(120000);
    CHECK(ownPackets(m).empty());
  }
  {   // stopping our own SOS must leave another originator's queued relay intact
    Medium m;
    auto& a = m.add(600, 0);
    auto& b = m.add(601, 2);
    m.run(5000);
    a.radio.busy = true;
    CHECK(b.router->startSos("neighbor needs help", 40, 3, m.now));
    m.run(3000);
    CHECK(a.router->hasSos(601));
    CHECK(a.router->startSos("local session", 40, 3, m.now));
    a.router->stopSos();
    a.radio.busy = false;
    m.run(5000);
    CHECK(ownPackets(m).empty());
    bool relayed = false;
    for (const auto& f : m.frames) {
      Packet p;
      if (decode(f.data(), f.size(), p) && p.type == PType::Sos &&
          p.src == 601 && p.prevHop == shortId(600)) relayed = true;
    }
    CHECK(relayed);
  }
  {   // stop with an early retry queued behind CSMA
    Medium m;
    auto& a = m.add(600, 0);
    m.add(601, 2);
    m.drop = [&](int from, const uint8_t* buf, size_t len) {
      Packet p;
      return from == a.radio.idx && decode(buf, len, p) && p.type == PType::Sos;
    };
    m.run(5000);
    CHECK(a.router->startSos("cancel retry", 40, 3, m.now));
    m.run(5000);
    CHECK(ownPackets(m).size() == 1);
    a.radio.busy = true;
    m.run(25000);
    CHECK(a.router->stats().sosTx == 2);   // a retry was enqueued
    a.router->stopSos();
    a.radio.busy = false;
    m.run(120000);
    CHECK(ownPackets(m).size() == 1);
  }
  for (bool stopFirst : {false, true}) {   // update an active SOS, or stop then restart
    Medium m;
    auto& a = m.add(600, 0);
    m.add(601, 2);
    m.run(5000);
    a.radio.busy = true;
    CHECK(a.router->startSos("old body", 40, 3, m.now));
    if (stopFirst) a.router->stopSos();
    CHECK(!a.router->startSos("too soon", 40, 3, m.now + 1));
    CHECK(a.router->sosActive() == !stopFirst);   // rate-limited start must not change state
    m.run(60000);
    CHECK(a.router->startSos("new body", 80, 5, m.now));
    a.radio.busy = false;
    m.run(5000);
    auto packets = ownPackets(m);
    CHECK(packets.size() == 1);
    for (const auto& p : packets) {
      CHECK(p.payload.size() >= 4 && p.payload[0] == 2 && p.payload[1] == 0);
      CHECK(p.payload[2] == 5 && p.payload[3] == 80);
      CHECK(std::string(p.payload.begin() + 4, p.payload.end()) == "new body");
    }
  }
  {   // a previous session's echo must not suppress retries after a restart
    Medium m;
    auto& a = m.add(600, 0);
    auto& b = m.add(601, 2);
    m.run(5000);
    CHECK(a.router->startSos("first session", 40, 3, m.now));
    m.run(5000);   // B relays seq 1 and A hears the echo
    CHECK(b.router->hasSos(600));
    a.router->stopSos();
    m.run(60000);
    bool lost = false;
    m.drop = [&](int from, const uint8_t* buf, size_t len) {
      Packet p;
      if (from != a.radio.idx || lost || !decode(buf, len, p) || p.type != PType::Sos) return false;
      lost = true;
      return true;
    };
    const size_t before = ownPackets(m).size();
    CHECK(a.router->startSos("second session", 80, 5, m.now));
    m.run(5000);
    uint16_t seq = 0;
    CHECK(lost && b.router->hasSos(600, &seq) && seq == 1);
    m.run(25000);
    CHECK(b.router->hasSos(600, &seq) && seq == 2);
    CHECK(ownPackets(m).size() == before + 2);   // one failed first attempt, one early retry
  }
  {   // a five-minute refresh also supersedes an unsent older seq
    Medium m;
    auto& a = m.add(600, 0);
    m.run(5000);
    a.radio.busy = true;
    CHECK(a.router->startSos("still active", 40, 3, m.now));
    m.run(301000);
    a.radio.busy = false;
    m.run(5000);
    auto packets = ownPackets(m);
    CHECK(packets.size() == 1);
    for (const auto& p : packets) CHECK(p.payload[0] == 2);
  }
}

static void testSosExpiryAndRollover() {
  std::printf("router: SOS expiry, duplicate handling, and sequence rollover\n");
  const uint64_t ttl = 24ull * 3600 * 1000;
  auto inject = [](SimNode& n, uint16_t seq, uint32_t msgId, uint64_t now) {
    Packet p;
    p.type = PType::Sos;
    p.mode = Mode::ScopedFlood;
    p.prio = kPrioSos;
    p.src = 600;
    p.prevHop = shortId(600);
    p.msgId = msgId;
    p.hopsLeft = 3;
    p.payload = {static_cast<uint8_t>(seq), static_cast<uint8_t>(seq >> 8), 3, 40};
    uint8_t frame[kMaxFrame];
    const size_t nbytes = encode(p, frame, sizeof frame);
    CHECK(nbytes != 0);
    if (nbytes) n.router->onReceive(frame, nbytes, -100, now);
  };
  {   // wrap forward; an old packet and the ambiguous half-range cannot replace it
    Medium m;
    auto& n = m.add(601, 0);
    uint16_t held = 0;
    inject(n, 65534, 1, 1000);
    inject(n, 65535, 2, 2000);
    inject(n, 0, 3, 3000);
    inject(n, 1, 4, 4000);
    CHECK(n.router->hasSos(600, &held) && held == 1);
    CHECK(n.app.sos.size() == 4);
    inject(n, 65535, 5, 5000);
    inject(n, 32769, 6, 6000);  // exactly half the 16-bit sequence space
    CHECK(n.router->hasSos(600, &held) && held == 1);
    CHECK(n.app.sos.size() == 4);
    inject(n, 2, 7, 7000);
    CHECK(n.router->hasSos(600, &held) && held == 2);
    CHECK(n.app.sos.size() == 5);
  }
  {   // duplicates do not extend the TTL; an expired pending flood cannot transmit
    Medium m;
    auto& n = m.add(601, 0);
    n.radio.busy = true;
    inject(n, 7, 20, 1000);
    inject(n, 7, 20, 1000 + ttl - 1);
    CHECK(n.app.sos.size() == 1);
    n.router->tick(1000 + ttl);
    CHECK(n.router->hasSos(600));  // current contract: expiry is strictly after TTL
    n.router->tick(1001 + ttl);
    CHECK(!n.router->hasSos(600));
    n.radio.busy = false;
    n.router->tick(1002 + ttl);
    n.router->tick(2002 + ttl);
    CHECK(m.count(PType::Sos) == 0);
  }
  {   // a newer sequence refreshes the stored lifetime
    Medium m;
    auto& n = m.add(601, 0);
    inject(n, 7, 30, 1000);
    inject(n, 8, 31, 1000 + ttl / 2);
    n.router->tick(1001 + ttl);
    uint16_t held = 0;
    CHECK(n.router->hasSos(600, &held) && held == 8);
    n.router->tick(1001 + ttl + ttl / 2);
    CHECK(!n.router->hasSos(600));
  }
  {   // the next packet can arrive after expiry but before the next tick
    Medium m;
    auto& n = m.add(601, 0);
    n.radio.busy = true;
    inject(n, 7, 40, 1000);
    inject(n, 7, 41, 1001 + ttl); // the same sequence must start a fresh stored entry
    uint16_t held = 0;
    CHECK(n.app.sos.size() == 2);
    CHECK(n.router->hasSos(600, &held) && held == 7);
    n.router->tick(1002 + ttl);
    CHECK(n.router->hasSos(600, &held) && held == 7);
    n.radio.busy = false;
    n.router->tick(10000 + ttl);
    n.router->tick(20000 + ttl);
    unsigned fresh = 0, stale = 0;
    for (const auto& frame : m.frames) {
      Packet p;
      if (!decode(frame.data(), frame.size(), p) || p.type != PType::Sos) continue;
      fresh += p.msgId == 41;
      stale += p.msgId == 40;
    }
    CHECK(fresh == 1 && stale == 0); // expired queued flood must stay cancelled
  }
}

// ------------------------------------------------------------------- IDENT --

static void hexTo(const char* hex, uint8_t* out, size_t n) {
  for (size_t i = 0; i < n; ++i) {
    unsigned v;
    std::sscanf(hex + 2 * i, "%2x", &v);
    out[i] = static_cast<uint8_t>(v);
  }
}

// An Ed25519 seed whose node ID is usable, and that ID.
static uint32_t identity(uint8_t seed[32], uint8_t start) {
  uint8_t pub[32];
  for (uint8_t s = start;; ++s) {
    fillKey(seed, s);
    ed25519Public(seed, pub);
    if (nodeIdUsable(nodeIdOf(pub))) return nodeIdOf(pub);
  }
}

static void testIdentCrypto() {
  std::printf("ident: Ed25519, SHA-512 node ID, secret-key conversion, signed body\n");
  // FIPS 180-2 SHA-512("abc"), first 16 bytes
  uint8_t h[64], want[16];
  crypto_sha512(h, reinterpret_cast<const uint8_t*>("abc"), 3);
  hexTo("ddaf35a193617abacc417349ae204131", want, 16);
  CHECK(std::memcmp(h, want, 16) == 0);

  // RFC 8032 §7.1 test 1: monocypher-ed25519 is plain Ed25519
  uint8_t seed[32], pub[32], wantPub[32], sig[64], wantSig[64], sk[64], tmp[32];
  hexTo("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60", seed, 32);
  hexTo("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a", wantPub, 32);
  hexTo("e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b",
        wantSig, 64);
  ed25519Public(seed, pub);
  CHECK(std::memcmp(pub, wantPub, 32) == 0);
  std::memcpy(tmp, seed, 32);
  crypto_ed25519_key_pair(sk, pub, tmp);
  crypto_ed25519_sign(sig, sk, nullptr, 0);
  CHECK(std::memcmp(sig, wantSig, 64) == 0);
  CHECK(crypto_ed25519_check(sig, pub, nullptr, 0) == 0);

  // node ID = first 4 bytes of SHA-512(pub), little-endian
  crypto_sha512(h, pub, 32);
  CHECK(nodeIdOf(pub) == (h[0] | h[1] << 8 | h[2] << 16 | static_cast<uint32_t>(h[3]) << 24));
  CHECK(!nodeIdUsable(0) && !nodeIdUsable(kBroadcast) && !nodeIdUsable(0x12340000) && nodeIdUsable(0x12340001));

  // Ed25519 secret -> X25519 secret agrees with the public-key conversion,
  // so two Ed25519 identities derive the same DM key
  uint8_t sa[32], sb[32], pa[32], pb[32], xa[32], xb[32], xpa[32], xpb[32], ka[32], kb[32];
  identity(sa, 31);
  identity(sb, 62);
  ed25519Public(sa, pa);
  ed25519Public(sb, pb);
  ed25519SecretToX25519(sa, xa);
  ed25519SecretToX25519(sb, xb);
  x25519Public(xa, tmp);
  ed25519ToX25519(pa, xpa);
  ed25519ToX25519(pb, xpb);
  CHECK(std::memcmp(tmp, xpa, 32) == 0);
  CHECK(dmKey(xa, xpb, ka) && dmKey(xb, xpa, kb) && std::memcmp(ka, kb, 32) == 0);

  // signed body: pub || sig || name
  uint32_t ida = nodeIdOf(pa);
  std::vector<uint8_t> body;
  CHECK(identBody(sa, "KJ7RL-1", body) && body.size() == kIdentFixed + 7);
  CHECK(std::memcmp(body.data(), pa, 32) == 0);
  uint8_t got[32];
  std::string name;
  CHECK(identCheck(body, ida, got, name) && name == "KJ7RL-1" && std::memcmp(got, pa, 32) == 0);
  CHECK(!identBody(sa, "ten bytes!", body) && identBody(sa, "nine byte", body));
  CHECK(identCheck(body, ida, got, name) && name == "nine byte");
  // the whole IDENT frame fits with a full-length name
  Packet f;
  f.type = PType::Ident;
  f.mode = Mode::Unicast;
  f.payload = body;
  CHECK(encodedSize(f) == kMaxFrame);
  auto bad = [&](size_t off, uint8_t mask, uint32_t src) {
    std::vector<uint8_t> b = body;
    if (off < b.size()) b[off] ^= mask;
    std::string n;
    return !identCheck(b, src, got, n);
  };
  CHECK(bad(0, 0, nodeIdOf(pb)));               // someone else's ID
  CHECK(bad(0, 0x01, ida));                     // key (no longer hashes to ida)
  CHECK(bad(40, 0x01, ida));                    // signature
  CHECK(bad(kIdentFixed, 0x01, ida));           // name
  std::vector<uint8_t> shortBody(body.begin(), body.begin() + kIdentFixed - 1);
  CHECK(!identCheck(shortBody, ida, got, name));
}

static void testIdentExchange() {
  std::printf("ident: two nodes, no preloaded keys, exchange IDENT then a DM\n");
  Medium m;
  uint8_t sa[32], sb[32];
  uint32_t ida = identity(sa, 1), idb = identity(sb, 100);
  auto& a = m.add(ida, 0);
  auto& b = m.add(idb, 2);
  uint8_t other[32];
  fillKey(other, 200);
  CHECK(!a.router->setSigningKey(other, "x"));            // key does not own this ID
  CHECK(!a.router->setSigningKey(sa, "name too long"));
  CHECK(a.router->setSigningKey(sa, "alice") && b.router->setSigningKey(sb, "bob"));
  CHECK(!a.router->hasPeerKey(idb) && !b.router->hasPeerKey(ida));
  m.run(20000);
  CHECK(a.router->hasPeerKey(idb) && b.router->hasPeerKey(ida));
  // client-link hooks: beacons reach onNeighbor, learned keys show in peerList
  CHECK(!a.app.neighbors.empty() && a.app.neighbors[0] == std::make_pair(idb, true));
  {
    auto pl = a.router->peerList();
    uint8_t ebPub[32], xb[32];
    ed25519Public(sb, ebPub);
    ed25519ToX25519(ebPub, xb);
    CHECK(pl.size() == 1 && pl[0].id == idb && pl[0].name == "bob" && !pl[0].pinned &&
          std::memcmp(pl[0].xPub.data(), xb, 32) == 0);
    uint8_t ebSeen[32];   // the signed key reaches the host (protocol 1.4)
    CHECK(pl[0].hasEdPub && std::memcmp(pl[0].edPub.data(), ebPub, 32) == 0);
    CHECK(a.router->peerEdPub(idb, ebSeen) && std::memcmp(ebSeen, ebPub, 32) == 0);
    CHECK(!a.router->peerEdPub(0x1234, ebSeen));
    CHECK(a.router->setPeerName(idb, "Bob B") && a.router->peerList()[0].name == "Bob B");
    CHECK(!a.router->setPeerName(0x1234, "nobody"));
    CHECK(a.router->setPeerName(idb, "bob"));
  }
  CHECK(a.app.idents.size() == 1 && a.app.idents[0] == std::make_pair(idb, std::string("bob")));
  CHECK(b.app.idents.size() == 1 && b.app.idents[0] == std::make_pair(ida, std::string("alice")));
  uint32_t identFrames = m.count(PType::Ident);
  std::printf("  IDENT frames on air: %u\n", identFrames);
  CHECK(identFrames >= 2 && identFrames <= 6);

  // no channel key anywhere: the DM can only be sealed with the learned key
  a.router->addKnownPosition(idb, b.pos, m.now);
  std::string secret = "water at the spring";
  CHECK(a.router->send(idb, std::vector<uint8_t>(secret.begin(), secret.end()), m.now) != 0);
  m.run(20000);
  CHECK(b.app.got.size() == 1 && std::string(b.app.got[0].second.begin(), b.app.got[0].second.end()) == secret);
  CHECK(!onAir(m, secret));
  CHECK(a.app.delivered.size() == 1);

  // low rate afterwards: one broadcast each per identIntervalMs (1 h + <=10 % jitter)
  identFrames = m.count(PType::Ident);
  m.run(2ull * 3600 * 1000, 1000);
  uint32_t later = m.count(PType::Ident) - identFrames;
  CHECK(later >= 2 && later <= 4);
}

static void testNoPlaintextDm() {
  std::printf("router: a DM is never sent unencrypted\n");
  Medium m;
  m.allowPlaintextDm = false;
  uint8_t sa[32], sb[32];
  uint32_t ida = identity(sa, 1), idb = identity(sb, 100);
  auto& a = m.add(ida, 0);
  auto& b = m.add(idb, 2);
  CHECK(a.router->setSigningKey(sa, "a") && b.router->setSigningKey(sb, "b"));
  CHECK(!a.router->canSealTo(idb));
  uint32_t before = m.count(PType::Data);
  CHECK(a.router->send(idb, {'h', 'i'}, m.now) == 0);   // no key, no channel key: refused
  m.run(2000);
  CHECK(m.count(PType::Data) == before);               // nothing went on the air
  m.run(20000);                                         // IDENT exchange teaches the key
  CHECK(a.router->canSealTo(idb));
  CHECK(a.router->send(idb, {'h', 'i'}, m.now) != 0);
  m.run(10000);
  CHECK(b.app.got.size() == 1);
  for (auto& f : m.frames) {                            // every DATA frame on the air was sealed
    Packet p;
    if (decode(f.data(), f.size(), p) && p.type == PType::Data) CHECK(p.encrypted);
  }
}

// ------------------------------------------------ authenticated receipts --
// G1 (DESIGN §9.1.2, wire revision 2).

// What a revision 1 node puts on the air: ACKs with no payload, LINK_ACKs of
// 5 bytes, SOS_ACKs of 2. Applied to the frames of node `idx` only.
static void stripToRevision1(std::vector<uint8_t>& f) {
  Packet p;
  if (!decode(f.data(), f.size(), p)) return;
  size_t keep = p.type == PType::Ack ? 0 : p.type == PType::LinkAck ? 5 : p.type == PType::SosAck ? 2 : SIZE_MAX;
  if (keep == SIZE_MAX || p.payload.size() <= keep) return;
  p.payload.resize(keep);
  uint8_t buf[kMaxFrame];
  size_t n = encode(p, buf, sizeof buf);
  f.assign(buf, buf + n);
}

static std::vector<uint8_t> frameOf(const Packet& p) {
  uint8_t buf[kMaxFrame];
  size_t n = encode(p, buf, sizeof buf);
  return std::vector<uint8_t>(buf, buf + n);
}

static void testReceiptMacPrimitives() {
  std::printf("crypto: receipt MAC and SOS ack signature\n");
  uint8_t k[32], k2[32], mac[kAckMacSize], mac2[kAckMacSize];
  fillKey(k, 41);
  fillKey(k2, 42);
  ackMac(k, 1, 2, 3, mac);
  CHECK(ackMacCheck(k, 1, 2, 3, mac));
  CHECK(!ackMacCheck(k2, 1, 2, 3, mac));   // another key
  CHECK(!ackMacCheck(k, 2, 1, 3, mac));    // roles swapped
  CHECK(!ackMacCheck(k, 1, 2, 4, mac));    // another message
  ackMac(k, 1, 2, 4, mac2);
  CHECK(std::memcmp(mac, mac2, kAckMacSize) != 0);
  mac[7] ^= 0x80;
  CHECK(!ackMacCheck(k, 1, 2, 3, mac));
  // pinned vector: changing the construction breaks interop between revision 2 nodes
  uint8_t z[32] = {0}, v[kAckMacSize];
  ackMac(z, 0x11223344, 0x55667788, 0x99AABBCC, v);
  const uint8_t want[kAckMacSize] = {0x16, 0x94, 0xfe, 0x21, 0x84, 0x4f, 0x78, 0x36};   // self-generated, a regression pin
  CHECK(std::memcmp(v, want, kAckMacSize) == 0);

  uint8_t seed[32], pub[32], sig[kSigSize];
  uint32_t id = identity(seed, 7);
  ed25519Public(seed, pub);
  sosAckSign(seed, id, 0xAABBCCDD, 9, sig);
  CHECK(sosAckCheck(pub, id, 0xAABBCCDD, 9, sig));
  CHECK(!sosAckCheck(pub, id, 0xAABBCCDD, 10, sig));      // another seq
  CHECK(!sosAckCheck(pub, id, 0xAABBCCDE, 9, sig));       // another SOS source
  CHECK(!sosAckCheck(pub, id + 1, 0xAABBCCDD, 9, sig));   // another responder
  uint8_t cs[kSigSize];
  sosCancelSign(seed, id, 9, cs);                          // a cancel signature is no ack
  CHECK(!sosAckCheck(pub, id, 0xAABBCCDD, 9, cs));
}

static void testAuthenticatedAck() {
  std::printf("router: DM receipts carry a MAC; forged and stripped receipts are refused\n");
  Medium m;
  auto& a = m.add(800, 0);
  auto& b = m.add(801, 1.5);
  uint8_t sa[32], sb[32], pa[32], pb[32];
  fillKey(sa, 51);
  fillKey(sb, 52);
  x25519Public(sa, pa);
  x25519Public(sb, pb);
  a.router->setIdentityKey(sa);
  b.router->setIdentityKey(sb);
  CHECK(a.router->addPeerKey(801, pb) && b.router->addPeerKey(800, pa));
  m.run(5000);

  // 1. a real receipt: proven with the DM key, reported once
  uint32_t mid = a.router->send(801, {'h', 'i'}, m.now);
  m.run(20000);
  CHECK(b.app.got.size() == 1);
  CHECK(a.app.delivered.size() == 1 && a.app.delivered[0] == mid);
  CHECK(a.app.deliveredProof.size() == 1 && a.app.deliveredProof[0] == kProofFull);
  bool macOnAir = false;
  for (auto& f : m.frames) {
    Packet p;
    if (decode(f.data(), f.size(), p) && p.type == PType::Ack && p.src == 801)
      macOnAir = p.payload.size() == kAckMacSize;
  }
  CHECK(macOnAir);

  // 2. forged receipts for a message b has not received yet: b's receipts are
  // lost for now, and a third party injects acks in b's name
  m.drop = [](int from, const uint8_t* buf, size_t) {
    uint8_t t = buf[0] & 0x1F;
    return from == 1 && (t == static_cast<uint8_t>(PType::Ack) || t == static_cast<uint8_t>(PType::LinkAck));
  };
  uint32_t mid2 = a.router->send(801, {'y', 'o'}, m.now);
  m.run(3000);
  Packet f;
  f.type = PType::Ack;
  f.src = 801;
  f.dst = 800;
  f.msgId = mid2;
  f.hopsLeft = 14;
  f.payload.assign(kAckMacSize, 0x5A);   // a guessed MAC
  auto bad = frameOf(f);
  a.router->onReceive(bad.data(), bad.size(), -90, m.now);
  f.payload.clear();                     // stripped: as an older node would send it
  bad = frameOf(f);
  a.router->onReceive(bad.data(), bad.size(), -90, m.now);
  Packet la;                             // a forged link ack, as from b handed the frame
  la.type = PType::LinkAck;
  la.mode = Mode::Unicast;
  la.src = 801;
  la.dst = kBroadcast;
  la.msgId = mid2;
  la.hopsLeft = 0;
  la.prevHop = shortId(801);
  la.nextHop = shortId(800);
  la.payload = {static_cast<uint8_t>(PType::Data), 0x20, 0x03, 0, 0};   // Data from 800
  bad = frameOf(la);
  a.router->onReceive(bad.data(), bad.size(), -90, m.now);
  CHECK(a.app.delivered.size() == 1);    // none of them counted
  CHECK(a.router->stats().ackForged >= 2);
  // the real receipt still counts once it gets through
  m.drop = nullptr;
  m.run(120000);
  CHECK(a.app.delivered.size() == 2 && a.app.delivered[1] == mid2 && a.app.deliveredProof[1] == kProofFull);
}

static void testReceiptInterop() {
  std::printf("router: receipts between revision 1 and revision 2 nodes\n");
  for (bool strict : {false, true}) {
    Medium m;
    m.tweak = [strict](Config& c) {
      if (c.nodeId == 810) c.requireAckMac = strict;
    };
    auto& a = m.add(810, 0);       // revision 2
    auto& old = m.add(811, 1.5);   // emulated revision 1: its receipts lose their MAC on the air
    uint8_t sa[32], so[32], pa[32], po[32];
    fillKey(sa, 61);
    fillKey(so, 62);
    x25519Public(sa, pa);
    x25519Public(so, po);
    a.router->setIdentityKey(sa);
    old.router->setIdentityKey(so);
    CHECK(a.router->addPeerKey(811, po) && old.router->addPeerKey(810, pa));
    m.mangle = [](int from, std::vector<uint8_t>& fr) {
      if (from == 1) stripToRevision1(fr);
    };
    m.run(5000);
    uint32_t mid = a.router->send(811, {'o', 'k'}, m.now);
    m.run(30000);
    CHECK(old.app.got.size() == 1);   // revision 1 nodes open revision 2 DMs
    if (!strict) {
      // accepted, and reported as unproven
      CHECK(a.app.delivered.size() == 1 && a.app.delivered[0] == mid && a.app.deliveredProof[0] == kProofNone);
    } else {
      CHECK(a.app.delivered.empty() && a.router->stats().ackForged > 0);
    }
  }
  // revision 2 receipt, revision 1 originator: an older node ignores the ACK
  // payload, and a relay passes it on unchanged (the MAC is inside the CRC)
  {
    Medium m;
    for (int i = 0; i < 3; ++i) m.add(820 + i, 2.0 * i);
    auto& a = *m.nodes[0];
    auto& d = *m.nodes[2];
    uint8_t sa[32], sd[32], pa[32], pd[32];
    fillKey(sa, 71);
    fillKey(sd, 72);
    x25519Public(sa, pa);
    x25519Public(sd, pd);
    a.router->setIdentityKey(sa);
    d.router->setIdentityKey(sd);
    CHECK(a.router->addPeerKey(822, pd) && d.router->addPeerKey(820, pa));
    m.run(5000);
    a.router->addKnownPosition(822, d.pos, m.now);
    uint32_t mid = a.router->send(822, {'r', 'e', 'l'}, m.now);
    m.run(30000);
    CHECK(a.app.delivered.size() == 1 && a.app.delivered[0] == mid && a.app.deliveredProof[0] == kProofFull);
    bool relayedWithMac = false;   // the relay's copy of the ack still carries the MAC
    for (auto& fr : m.frames) {
      Packet p;
      if (decode(fr.data(), fr.size(), p) && p.type == PType::Ack && p.src == 822 && p.prevHop == shortId(821))
        relayedWithMac = p.payload.size() == kAckMacSize;
    }
    CHECK(relayedWithMac);
  }
  // a DM sealed with the channel key (no DM key for the peer): proven with the
  // channel key only
  {
    Medium m;
    auto& a = m.add(830, 0);
    auto& b = m.add(831, 1.5);
    uint8_t ck[32];
    fillKey(ck, 73);
    a.router->setChannelKey(ck);
    b.router->setChannelKey(ck);
    m.run(5000);
    a.router->send(831, {'c'}, m.now);
    m.run(30000);
    CHECK(b.app.got.size() == 1);
    CHECK(a.app.delivered.size() == 1 && a.app.deliveredProof[0] == kProofPartial);
  }
}

static void testSignedSosAck() {
  std::printf("router: SOS acks are signed; forged ones are dropped, unsigned ones marked\n");
  uint8_t sa[32], sb[32], sc[32];
  uint32_t ida = identity(sa, 1), idb = identity(sb, 100), idc = identity(sc, 160);
  // a stranger responds: signed by a key new to the source
  {
    Medium m;
    auto& a = m.add(ida, 0);
    auto& b = m.add(idb, 2, 0, true);
    CHECK(a.router->setSigningKey(sa, "a") && b.router->setSigningKey(sb, "b"));
    m.run(1000);
    CHECK(a.router->startSos("help", 40, 3, m.now));
    m.run(5000);
    CHECK(a.app.sosAcks.size() == 1 && a.app.sosAcks[0].first == idb);
    CHECK(a.app.sosAckProof.size() == 1 && a.app.sosAckProof[0] <= kProofFull &&
          a.app.sosAckProof[0] >= kProofPartial);
    bool signedOnAir = false;
    for (auto& f : m.frames) {
      Packet p;
      if (decode(f.data(), f.size(), p) && p.type == PType::SosAck)
        signedOnAir = p.payload.size() == 2 + kSigSize + kKeySize && f.size() <= kMaxFrame;
    }
    CHECK(signedOnAir);
  }
  // a known contact responds (its key learned by IDENT first): full proof
  {
    Medium m;
    auto& a = m.add(ida, 0);
    auto& b = m.add(idb, 2, 0, true);
    CHECK(a.router->setSigningKey(sa, "a") && b.router->setSigningKey(sb, "b"));
    m.run(20000);
    CHECK(a.router->hasPeerKey(idb));
    CHECK(a.router->startSos("help", 40, 3, m.now));
    m.run(5000);
    CHECK(a.app.sosAcks.size() == 1 && a.app.sosAckProof[0] == kProofFull);
  }
  // forgeries: c signs an ack in b's name, or with b's ID but its own key;
  // an unsigned ack (an older node's) is still shown, marked unverified
  {
    Medium m;
    auto& a = m.add(ida, 0);
    auto& b = m.add(idb, 2);
    CHECK(a.router->setSigningKey(sa, "a") && b.router->setSigningKey(sb, "b"));
    m.run(20000);   // a holds b's key
    CHECK(a.router->startSos("help", 40, 3, m.now));
    m.run(2000);
    uint16_t seq = 1;
    Packet f;
    f.type = PType::SosAck;
    f.prio = kPrioSos;
    f.mode = Mode::ScopedFlood;
    f.src = idb;
    f.dst = ida;
    f.hopsLeft = 14;
    auto inject = [&](uint32_t mid, const uint8_t* signSeed, uint32_t signAs) {
      f.msgId = mid;
      f.payload = {static_cast<uint8_t>(seq), static_cast<uint8_t>(seq >> 8)};
      if (signSeed) {
        uint8_t sig[kSigSize], pub[32];
        sosAckSign(signSeed, signAs, ida, seq, sig);
        ed25519Public(signSeed, pub);
        f.payload.insert(f.payload.end(), sig, sig + kSigSize);
        f.payload.insert(f.payload.end(), pub, pub + 32);
      }
      auto fr = frameOf(f);
      a.router->onReceive(fr.data(), fr.size(), -90, m.now);
    };
    inject(0x1001, sc, idb);   // c's key does not hash to b's ID
    inject(0x1002, sc, idc);   // signed for another responder than the header names
    CHECK(a.app.sosAcks.empty() && a.router->stats().sosAckForged == 2);
    inject(0x1003, sb, idb);   // the real thing (as b would send it)
    CHECK(a.app.sosAcks.size() == 1 && a.app.sosAckProof.back() == kProofFull);
    inject(0x1004, nullptr, 0);   // unsigned: an older responder
    CHECK(a.app.sosAcks.size() == 2 && a.app.sosAckProof.back() == kProofNone);
  }
}

static void testSosCancel() {
  std::printf("router: a signed SOS cancel clears the alert; a forged one does not\n");
  Medium m;
  uint8_t sa[32], sb[32], sc[32];
  uint32_t ida = identity(sa, 1), idb = identity(sb, 100), idc = identity(sc, 160);
  auto& a = m.add(ida, 0);
  auto& b = m.add(idb, 2);
  CHECK(a.router->setSigningKey(sa, "a") && b.router->setSigningKey(sb, "b"));
  m.run(20000);                                  // IDENT exchange: b holds a's key
  CHECK(b.router->hasPeerKey(ida));
  CHECK(a.router->startSos("broken leg", 40, 3, m.now));
  m.run(5000);
  uint16_t seq = 0;
  CHECK(b.router->hasSos(ida, &seq) && seq == 1);
  std::vector<uint8_t> sosFrame;
  for (auto& f : m.frames) {
    Packet p;
    if (decode(f.data(), f.size(), p) && p.type == PType::Sos && p.src == ida) sosFrame = f;
  }
  CHECK(!sosFrame.empty());

  uint32_t before = m.count(PType::SosCancel);
  a.router->stopSos(m.now);
  m.run(5000);
  CHECK(!b.router->hasSos(ida));
  CHECK(b.app.cancels.size() == 1 && b.app.cancels[0].src == ida && b.app.cancels[0].seq == 1 &&
        b.app.cancels[0].verified);
  b.router->onReceive(sosFrame.data(), sosFrame.size(), -80, m.now);   // a late copy of the old SOS
  CHECK(!b.router->hasSos(ida));
  m.run(30000);
  CHECK(m.count(PType::SosCancel) - before >= 2);   // sent, then repeated once
  CHECK(b.app.cancels.size() == 1);                  // the repeat is new on air but changes nothing

  // a cancel for a's SOS signed with the wrong key: dropped, and the alert stays
  m.run(61000);                                      // past the one-SOS-a-minute limit
  CHECK(a.router->startSos("again", 40, 3, m.now));
  m.run(10000);
  CHECK(b.router->hasSos(ida, &seq) && seq == 2);
  Packet f;
  f.type = PType::SosCancel;
  f.mode = Mode::ScopedFlood;
  f.src = ida;
  f.dst = kBroadcast;
  f.msgId = 0x1234567;
  f.hopsLeft = 2;
  f.payload = {2, 0};
  uint8_t sig[64];
  sosCancelSign(sc, ida, 2, sig);                    // c's key, not a's
  f.payload.insert(f.payload.end(), sig, sig + 64);
  uint8_t buf[256];
  size_t n = encode(f, buf, sizeof buf);
  CHECK(n > 0);
  size_t cancelsBefore = b.app.cancels.size();
  b.router->onReceive(buf, n, -80, m.now);
  CHECK(b.router->hasSos(ida));
  CHECK(b.app.cancels.size() == cancelsBefore);

  // a contact card's Ed25519 key is enough to check a cancel, with no IDENT heard
  {
    Medium m3;
    auto& y = m3.add(idb, 0);
    y.router->setSigningKey(sb, "b");
    uint8_t ea[32], xa[32];
    ed25519Public(sa, ea);
    ed25519ToX25519(ea, xa);
    CHECK(y.router->addPeerKey(ida, xa));
    uint8_t ec[32];
    ed25519Public(sc, ec);
    CHECK(!y.router->setPeerEdPub(ida, ec));    // someone else's key
    CHECK(y.router->setPeerEdPub(ida, ea));
    y.router->onReceive(sosFrame.data(), sosFrame.size(), -80, 1000);
    CHECK(y.router->hasSos(ida));
    Packet k;
    k.type = PType::SosCancel;
    k.mode = Mode::ScopedFlood;
    k.src = ida;
    k.dst = kBroadcast;
    k.msgId = 0x2468ace;
    k.hopsLeft = 2;
    k.payload = {1, 0};
    sosCancelSign(sa, ida, 1, sig);
    k.payload.insert(k.payload.end(), sig, sig + 64);
    size_t kn = encode(k, buf, sizeof buf);
    y.router->onReceive(buf, kn, -80, 2000);
    CHECK(!y.router->hasSos(ida));
    CHECK(y.app.cancels.size() == 1 && y.app.cancels[0].verified);
  }

  // a node with no key for the source cannot check: it keeps the alert, reports it unverified
  Medium m2;
  auto& x = m2.add(idc, 0);
  x.router->setSigningKey(sc, "c");
  Packet s;
  CHECK(decode(sosFrame.data(), sosFrame.size(), s));
  x.router->onReceive(sosFrame.data(), sosFrame.size(), -80, 1000);
  CHECK(x.router->hasSos(ida));
  sosCancelSign(sa, ida, 1, sig);
  f.payload = {1, 0};
  f.payload.insert(f.payload.end(), sig, sig + 64);
  f.msgId = 0x7654321;
  n = encode(f, buf, sizeof buf);
  x.router->onReceive(buf, n, -80, 2000);
  CHECK(x.router->hasSos(ida));
  CHECK(x.app.cancels.size() == 1 && !x.app.cancels[0].verified);
}

static void testIdentAnnounceRepeats() {
  std::printf("ident: a rename is announced twice, so one lost frame does not hide it\n");
  Medium m;
  uint8_t sa[32], sb[32];
  uint32_t ida = identity(sa, 1), idb = identity(sb, 100);
  auto& a = m.add(ida, 0);
  auto& b = m.add(idb, 2);
  CHECK(a.router->setSigningKey(sa, "alice") && b.router->setSigningKey(sb, "bob"));
  m.run(20000);
  CHECK(a.router->hasPeerKey(idb));
  CHECK(b.router->setSigningKey(sb, "bob2"));
  uint32_t before = m.count(PType::Ident);
  int lost = 0;
  m.drop = [&](int from, const uint8_t* buf, size_t) {
    return from == 1 && (buf[0] & 0x1F) == static_cast<uint8_t>(PType::Ident) && lost++ == 0;
  };
  b.router->announceIdent(m.now);
  m.run(10000);
  CHECK(lost == 1 && a.router->peerList()[0].name == "bob");   // the first copy was lost
  m.run(30000);
  CHECK(a.router->peerList()[0].name == "bob2");
  CHECK(m.count(PType::Ident) == before + 2);
}

static void testIdentRequest() {
  std::printf("ident: periodic off, keys learned by request from new neighbors\n");
  Medium m;
  m.identIntervalMs = 0;
  uint8_t s[3][32];
  uint32_t id[3];
  const char* names[3] = {"a", "b", "c"};
  for (int i = 0; i < 3; ++i) {
    id[i] = identity(s[i], static_cast<uint8_t>(10 + 40 * i));
    m.add(id[i], 0.5 * i);
    CHECK(m.nodes[i]->router->setSigningKey(s[i], names[i]));
  }
  m.run(20000);
  for (int i = 0; i < 3; ++i)
    for (int j = 0; j < 3; ++j)
      if (i != j) CHECK(m.nodes[i]->router->hasPeerKey(id[j]));
  uint32_t n = m.count(PType::Ident);
  std::printf("  IDENT frames on air: %u (3 nodes)\n", n);
  CHECK(n <= 6);
  // nothing more once everyone knows everyone
  m.run(30 * 60 * 1000, 100);
  CHECK(m.count(PType::Ident) == n);
  // an explicit request still gets an answer
  CHECK(m.nodes[0]->router->requestIdent(id[1], m.now));
  CHECK(m.nodes[0]->router->identAskedWithin(id[1], m.now, 30000) && !m.nodes[1]->router->identAskedWithin(id[0], m.now, 30000));
  m.run(20000);
  CHECK(m.count(PType::Ident) == n + 2);
}

static void inject(SimNode& to, uint32_t src, uint32_t dst, const std::vector<uint8_t>& body, uint64_t now) {
  Packet p;
  p.type = PType::Ident;
  p.mode = Mode::Unicast;
  p.hopsLeft = 0;
  p.src = src;
  p.dst = dst;
  p.msgId = 0x5150 ^ src;
  p.prevHop = shortId(src);
  p.payload = body;
  uint8_t buf[kMaxFrame];
  size_t n = encode(p, buf, sizeof buf);
  CHECK(n > 0);
  to.router->onReceive(buf, n, -100, now);
}

static void testIdentForgery() {
  std::printf("ident: forged signature or mismatched ID rejected, key change warned\n");
  Medium m;
  uint8_t sr[32], sv[32], sx[32];
  uint32_t idr = identity(sr, 3), idv = identity(sv, 70), idx = identity(sx, 140);
  auto& r = m.add(idr, 0);
  CHECK(r.router->setSigningKey(sr, "r"));
  std::vector<uint8_t> victim, attacker;
  CHECK(identBody(sv, "victim", victim) && identBody(sx, "victim", attacker));

  // attacker signs its own key but claims the victim's ID
  inject(r, idv, kBroadcast, attacker, m.now);
  // victim's genuine body with the name changed: signature no longer matches
  std::vector<uint8_t> renamed = victim;
  renamed.back() ^= 0x20;
  inject(r, idv, kBroadcast, renamed, m.now);
  // victim's genuine body sent under the attacker's ID
  inject(r, idx, kBroadcast, victim, m.now);
  // random signature
  std::vector<uint8_t> junk = victim;
  for (size_t i = kKeySize; i < kIdentFixed; ++i) junk[i] = static_cast<uint8_t>(i * 37);
  inject(r, idv, kBroadcast, junk, m.now);
  CHECK(r.router->stats().identBad == 4 && r.router->stats().identRx == 0);
  CHECK(!r.router->hasPeerKey(idv) && !r.router->hasPeerKey(idx) && r.app.idents.empty());
  m.run(5000);
  CHECK(m.count(PType::Ident) <= 1);            // no replies to forgeries (only r's own announce)

  // the genuine one is accepted (TOFU)
  inject(r, idv, kBroadcast, victim, m.now);
  CHECK(r.router->hasPeerKey(idv) && r.app.idents.size() == 1 && r.app.idents[0].second == "victim");

  // key change: r pinned a wrong key for a real node v; v's IDENT warns and
  // does not replace it, so v's DMs fail until the host accepts the new key
  Medium m2;
  auto& r2 = m2.add(idr, 0);
  auto& v2 = m2.add(idv, 2);
  CHECK(r2.router->setSigningKey(sr, "r") && v2.router->setSigningKey(sv, "victim"));
  uint8_t xx[32], px[32];
  ed25519Public(sx, px);
  ed25519ToX25519(px, xx);
  CHECK(r2.router->addPeerKey(idv, xx));
  m2.run(20000);
  CHECK(!r2.app.keyChanges.empty() && r2.app.keyChanges[0].first == idv);
  CHECK(r2.router->stats().keyChanges >= 1 && r2.app.idents.empty());
  CHECK(v2.router->hasPeerKey(idr));
  v2.router->addKnownPosition(idr, r2.pos, m2.now);
  v2.router->send(idr, {'h', 'i'}, m2.now);
  m2.run(20000);
  CHECK(r2.app.got.empty() && r2.router->stats().rxAuthFail >= 1);
  uint8_t accept[32];
  ed25519ToX25519(r2.app.keyChanges[0].second.data(), accept);
  CHECK(r2.router->addPeerKey(idv, accept));
  v2.router->send(idr, {'h', 'i'}, m2.now);
  m2.run(20000);
  CHECK(r2.app.got.size() == 1);
}

static void testIdentRestoreLearned() {
  std::printf("ident: a learned key saved by the host survives a reboot, still as learned\n");
  uint8_t sr[32], sv[32], sx[32], pv[32], px[32], xr[32], pr[32], xx[32];
  uint32_t idr = identity(sr, 3), idv = identity(sv, 70), idx = identity(sx, 140);
  ed25519Public(sv, pv);
  ed25519Public(sx, px);
  ed25519ToX25519(px, xx);
  ed25519Public(sr, pr);
  ed25519ToX25519(pr, xr);

  // before the reboot: r learns v's key from its IDENT, as the node would
  PeerInfo saved;
  {
    Medium m;
    auto& r = m.add(idr, 0);
    CHECK(r.router->setSigningKey(sr, "r"));
    std::vector<uint8_t> body;
    CHECK(identBody(sv, "victim", body));
    inject(r, idv, kBroadcast, body, m.now);
    for (const PeerInfo& p : r.router->peerList())
      if (p.id == idv) saved = p;
    CHECK(saved.id == idv && saved.hasEdPub && !saved.pinned && saved.name == "victim");
  }

  // after the reboot: put it back, then DMs from v decrypt with no new IDENT
  Medium m;
  auto& r = m.add(idr, 0);
  auto& v = m.add(idv, 2);
  CHECK(r.router->setSigningKey(sr, "r") && v.router->setSigningKey(sv, "victim"));
  CHECK(!r.router->hasPeerKey(idv));
  CHECK(!r.router->restoreLearnedPeer(idx, saved.edPub.data()));            // key does not hash to that ID
  CHECK(!r.router->restoreLearnedPeer(idv, saved.edPub.data(), std::string(kIdentNameMax + 1, 'n')));
  CHECK(r.router->restoreLearnedPeer(idv, saved.edPub.data(), saved.name));
  CHECK(!r.router->restoreLearnedPeer(idv, saved.edPub.data(), saved.name));   // already held
  bool found = false;
  for (const PeerInfo& p : r.router->peerList())
    if (p.id == idv) {
      found = true;
      CHECK(!p.pinned && p.hasEdPub && p.name == "victim" && p.edPub == saved.edPub);
    }
  CHECK(found);
  CHECK(v.router->addPeerKey(idr, xr));
  v.router->addKnownPosition(idr, r.pos, m.now);
  r.router->addKnownPosition(idv, v.pos, m.now);
  CHECK(r.router->send(idv, {'h', 'i'}, m.now) != 0);   // r can seal to v right away
  CHECK(v.router->send(idr, {'o', 'k'}, m.now) != 0);
  m.run(20000);
  CHECK(r.app.got.size() == 1 && r.router->stats().rxAuthFail == 0);
  CHECK(v.app.got.size() == 1);
  CHECK(r.app.keyChanges.empty());   // v's own IDENT matches the restored key

  // a pinned key added after the restore wins
  Medium m3;
  auto& r3 = m3.add(idr, 0);
  CHECK(r3.router->setSigningKey(sr, "r"));
  CHECK(r3.router->restoreLearnedPeer(idv, saved.edPub.data(), saved.name));
  CHECK(r3.router->addPeerKey(idv, xx));
  for (const PeerInfo& p : r3.router->peerList())
    if (p.id == idv) CHECK(p.pinned && std::memcmp(p.xPub.data(), xx, 32) == 0 && !p.hasEdPub);

  // without an identity key nothing can be restored (no DM key to derive)
  Medium m4;
  auto& r4 = m4.add(idr, 0);
  CHECK(!r4.router->restoreLearnedPeer(idv, saved.edPub.data()));
}

static void testIdentRekey() {
  std::printf("ident: identity change re-derives held DM keys and stops stale IDENT\n");
  Medium m;
  uint8_t sa[32], sb[32], tmp[32], pa[32], pb[32], xa[32], xb[32];
  uint32_t ida = identity(sa, 5), idb = identity(sb, 90);
  auto& a = m.add(ida, 0);
  auto& b = m.add(idb, 2);
  ed25519Public(sa, pa);
  ed25519Public(sb, pb);
  ed25519ToX25519(pa, xa);
  ed25519ToX25519(pb, xb);
  // b pins a's key under a throwaway X25519 identity, then switches to its
  // Ed25519 one: the held key must follow
  fillKey(tmp, 77);
  b.router->setIdentityKey(tmp);
  CHECK(!b.router->requestIdent(ida, m.now));   // X25519-only: cannot send IDENT
  CHECK(b.router->addPeerKey(ida, xa));
  CHECK(b.router->setSigningKey(sb, "b"));
  CHECK(a.router->setSigningKey(sa, "a") && a.router->addPeerKey(idb, xb));
  a.router->addKnownPosition(idb, b.pos, m.now);
  b.router->addKnownPosition(ida, a.pos, m.now);
  CHECK(b.router->send(ida, {'o', 'k'}, m.now) != 0);
  m.run(20000);
  CHECK(a.app.got.size() == 1 && a.router->stats().rxAuthFail == 0);
  // dropping to an X25519-only identity stops IDENT for the old key
  b.router->setIdentityKey(tmp);
  CHECK(!b.router->requestIdent(ida, m.now));
  uint32_t before = b.router->stats().identTx;
  m.run(3ull * 3600 * 1000, 1000);
  CHECK(b.router->stats().identTx == before);
}

// ---------------------------------------------------------- virtual radio --

static Position kmNorth(double km) { return {45.0 + km * 0.0089932, -110.0, true}; }

// Beacon recovery costs (DESIGN §6.2): the bound on extra transmissions, and
// the cases that must spend nothing.
static uint32_t seekBeacons(const Medium& m) {
  uint32_t n = 0;
  for (auto& f : m.frames) {
    Packet p;
    n += decode(f.data(), f.size(), p) && p.type == PType::Beacon && !p.payload.empty() && (p.payload[0] & 0x20);
  }
  return n;
}

static void testBeaconRecoveryBounds() {
  std::printf("beacon recovery: bounded extra transmissions\n");
  std::printf("  one beacon: %u ms on air at SF9/125 kHz\n", airtimeMs(Phy{}, 75));
  {   // stationary nodes that can hear each other: the 15-minute behavior, untouched
    Medium m;
    m.add(0xA1, 0);
    m.add(0xA2, 1);
    m.add(0xA3, 2);
    m.run(60 * 60 * 1000, 50);
    CHECK(seekBeacons(m) == 0);
    CHECK(m.count(PType::Beacon) <= 15);   // 1 + 4 each
  }
  {   // a boot with nobody around: three retries, then nothing extra
    Medium m;
    m.add(0xA1, 0);
    m.run(60 * 60 * 1000, 50);
    CHECK(seekBeacons(m) == 3);
    CHECK(m.count(PType::Beacon) <= 8);
  }
  {   // isolated with a stored message: bounded by the token bucket
    Medium m;
    auto& a = m.add(0xA1, 0);
    m.run(1000);
    a.router->addKnownPosition(0xD1, Position{45.2, -110.0, true}, m.now);
    a.router->send(0xD1, {'h', 'i'}, m.now);
    m.run(2 * 60 * 60 * 1000, 50);
    CHECK(a.router->storeSize() == 1);
    uint32_t seeks = seekBeacons(m), total = m.count(PType::Beacon);
    std::printf("  isolated holder, 2 h: %u recovery of %u beacons (9 without recovery)\n", seeks, total);
    CHECK(seeks <= 3 + 8);                 // burst + one per 15 min
    CHECK(total <= 14);
  }
  {   // walking while holding: spends no retries until it stops
    Medium m;
    auto& a = m.add(0xA1, 0);
    m.run(1000);
    a.router->addKnownPosition(0xD1, Position{45.2, -110.0, true}, m.now);
    a.router->send(0xD1, {'h', 'i'}, m.now);
    m.run(5 * 60 * 1000, 50);              // spend the boot retries
    uint32_t before = seekBeacons(m);
    for (int i = 1; i <= 30; ++i) {        // 1.5 km at 5 m/s
      m.move(a, 0.05 * i);
      m.run(10000, 50);
    }
    CHECK(seekBeacons(m) == before);
  }
}

// A peer heard only through its IDENT: asked for its beacon directly.
static void testBeaconRecoveryIdent() {
  std::printf("beacon recovery: a peer known only from IDENT is probed\n");
  Medium m;
  uint8_t sa[32], sb[32];
  uint32_t ida = identity(sa, 7), idb = identity(sb, 107);
  auto& a = m.add(ida, 0);
  auto& b = m.add(idb, 20);                // out of range: a's boot retries run dry
  CHECK(a.router->setSigningKey(sa, "a") && b.router->setSigningKey(sb, "b"));
  m.run(46 * 60 * 1000, 50);               // retries used, tokens refilled, nothing held
  a.router->addKnownPosition(0xD1, Position{45.2, -110.0, true}, m.now);
  a.router->send(0xD1, {'h', 'i'}, m.now);
  for (int i = 0; i < 120 && a.router->storeSize() == 0; ++i) m.run(500, 50);   // no neighbor: custody
  CHECK(a.router->storeSize() == 1);
  int bi = b.radio.idx;
  bool dropBeacons = true;
  m.drop = [&](int from, const uint8_t* buf, size_t) {
    return dropBeacons && from == bi && (buf[0] & 0x1F) == static_cast<uint8_t>(PType::Beacon);
  };
  m.move(b, 1);
  m.run(1000, 50);
  size_t framesBefore = m.frames.size();
  b.router->announceIdent(m.now);
  m.run(8000, 50);
  bool probed = false;
  for (size_t i = framesBefore; i < m.frames.size(); ++i) {
    Packet p;
    if (decode(m.frames[i].data(), m.frames[i].size(), p) && p.type == PType::Beacon && p.src == ida &&
        p.nextHop == shortId(idb))
      probed = true;
  }
  CHECK(probed);
  // the next answer gets through and a has its neighbor
  dropBeacons = false;
  b.router->requestIdent(ida, m.now);
  uint64_t t0 = m.now;
  while (a.router->neighborCount(m.now) == 0 && m.now - t0 < 120000) m.run(500, 50);
  CHECK(a.router->neighborCount(m.now) == 1);
}

// The partition's first holder rechecks its neighbors when its one flood frame
// is lost (vmesh.sh: C got the offer, D lost C's relay).
static void testSosLostRelayFlood() {
  std::printf("router: first holder in a partition rechecks after a lost relay flood\n");
  Medium m;
  auto& a = m.add(600, 0);
  auto& b = m.add(601, 2);
  auto& c = m.add(602, 9);
  auto& d = m.add(603, 11);                // hears c, out of range of b at 7.5 km
  m.run(5000);
  CHECK(c.router->neighborCount(m.now) == 1);
  CHECK(a.router->startSos("carry me", 40, 3, m.now));
  m.run(10000);
  CHECK(b.router->hasSos(600));
  int ci = c.radio.idx, lost = 0;
  m.drop = [&](int from, const uint8_t* buf, size_t len) {
    Packet p;
    if (from != ci || lost || !decode(buf, len, p) || p.type != PType::Sos) return false;
    ++lost;
    return true;
  };
  m.move(b, 7.5);
  uint64_t t0 = m.now;
  while (!c.router->hasSos(600) && m.now - t0 < 5 * 60 * 1000) m.run(1000);
  CHECK(c.router->hasSos(600));
  uint64_t got = m.now;
  while (!d.router->hasSos(600) && m.now - got < 5 * 60 * 1000) m.run(1000);
  CHECK(lost == 1);
  CHECK(d.router->hasSos(600));
  CHECK(m.now - got <= 3 * 60 * 1000);     // was the next 15-min beacon
}

// Beacon MAC (DESIGN §9.1).
// Telemetry trailer (DESIGN §4.4): carried, parsed, cleared, and invisible to
// the gossip parser that firmware before it runs.
static void testBeaconTelemetry() {
  std::printf("beacon telemetry\n");
  auto lastBeacon = [](const Medium& m, uint32_t id, Packet& out) {
    bool found = false;
    for (auto& f : m.frames) {
      Packet p;
      if (decode(f.data(), f.size(), p) && p.type == PType::Beacon && p.src == id) out = p, found = true;
    }
    return found;
  };
  // The gossip loop of firmware that predates the trailer (onBeacon, dev.11).
  auto oldGossip = [](const std::vector<uint8_t>& body) {
    std::vector<uint32_t> ids;
    for (size_t off = 13; off + 11 <= body.size(); off += 11)
      ids.push_back(body[off] | (body[off + 1] << 8) | (body[off + 2] << 16) | (uint32_t(body[off + 3]) << 24));
    return ids;
  };
  {   // nothing set: no trailer, nothing reported
    Medium m;
    auto& a = m.add(0xA1, 0);
    auto& b = m.add(0xB1, 1);
    m.run(5000);
    Packet p;
    CHECK(lastBeacon(m, 0xA1, p) && !(p.payload[0] & 0x80) && (p.payload.size() - 13) % 11 == 0);
    Telemetry t;
    uint64_t at = 0;
    CHECK(!b.router->neighborTelemetry(0xA1, t, at));
    CHECK(b.app.telemetry.empty());
    CHECK(!a.router->ownTelemetry(m.now, t));
  }
  {   // set: carried with gossip and a MAC, read back exactly, uptime advancing
    uint8_t k[32];
    fillKey(k, 31);
    Medium m;
    auto& a = m.add(0xA1, 0);
    auto& b = m.add(0xB1, 1.5);
    auto& c = m.add(0xC1, -1.5);   // A hears B and C; B and C are out of range of each other
    m.rangeM = 2000;
    for (auto* n : {&a, &b, &c}) n->router->setChannelKey(k);
    Telemetry mine;
    mine.batteryPct = 87;
    mine.batteryMv = 3987;
    mine.uptimeS = 1000;
    a.router->setOwnTelemetry(mine, m.now);
    m.run(5000);
    Telemetry own;
    CHECK(a.router->ownTelemetry(m.now, own) && own.batteryPct == 87 && own.uptimeS == 1005);
    // A's beacons after it heard C carry C in gossip
    m.run(16 * 60 * 1000, 50);
    Packet p;
    CHECK(lastBeacon(m, 0xA1, p));
    CHECK((p.payload[0] & 0x80) && (p.payload[0] & 0x40));
    size_t body = p.payload.size() - 4;   // MAC
    CHECK((body - 13) % 11 == 7);
    std::vector<uint8_t> bodyBytes(p.payload.begin(), p.payload.begin() + static_cast<std::ptrdiff_t>(body));
    auto ids = oldGossip(bodyBytes);
    CHECK(!ids.empty() && ids.size() == (body - 13) / 11);
    for (uint32_t id : ids) CHECK(id == 0xA1 || id == 0xB1 || id == 0xC1);
    Position cp;
    CHECK(b.router->knownPosition(0xC1, cp));   // gossip still read past the trailer
    Telemetry t;
    uint64_t at = 0;
    CHECK(b.router->neighborTelemetry(0xA1, t, at));
    CHECK(t.batteryPct == 87 && t.batteryMv == 3987 && t.uptimeS >= 1005 && t.uptimeS <= 1000 + m.now / 1000);
    CHECK(at <= m.now && m.now - at < 16 * 60 * 1000);
    CHECK(!b.app.telemetry.empty() && b.app.telemetry.back().first == 0xA1 && b.app.telemetry.back().second == t);
    CHECK(b.router->stats().beaconMacBad == 0);
    // B and C sent none
    CHECK(!a.router->neighborTelemetry(0xB1, t, at));

    // turned off: the next beacon has no trailer and the old reading is dropped
    a.router->clearOwnTelemetry();
    m.run(16 * 60 * 1000, 50);
    CHECK(!b.router->neighborTelemetry(0xA1, t, at));
    CHECK(b.router->neighborCount(m.now) >= 1);
  }
  {   // unknown readings stay unknown; a longer (later) trailer reads its known part
    Medium m;
    auto& a = m.add(0xA1, 0);
    auto& b = m.add(0xB1, 1);
    a.router->setOwnTelemetry(Telemetry{}, m.now);
    m.run(5000);
    Telemetry t;
    uint64_t at = 0;
    CHECK(b.router->neighborTelemetry(0xA1, t, at));
    CHECK(t.batteryPct == Telemetry::kNoBattery && t.batteryMv == 0 && t.uptimeS == Telemetry::kNoUptime);

    Packet p;
    CHECK(lastBeacon(m, 0xA1, p));
    Packet q = p;
    q.src = 0xA2;
    q.msgId ^= 1;
    q.payload.resize(13);   // no gossip
    q.payload[0] |= 0x80;
    const uint8_t tr[10] = {150, 0x34, 0x12, 0x10, 0x27, 0, 0, 9, 9, 9};   // 150 % is not a reading
    q.payload.insert(q.payload.end(), tr, tr + sizeof tr);
    uint8_t buf[256];
    size_t n = encode(q, buf, sizeof buf);
    CHECK(n > 0);
    b.router->onReceive(buf, n, -90, m.now);
    CHECK(b.router->neighborTelemetry(0xA2, t, at));
    CHECK(t.batteryPct == Telemetry::kNoBattery && t.batteryMv == 0x1234 && t.uptimeS == 10000);
    // flag set but too short to be a trailer: ignored, still a neighbor
    Packet r = q;
    r.src = 0xA3;
    r.payload.resize(13 + 3);
    n = encode(r, buf, sizeof buf);
    b.router->onReceive(buf, n, -90, m.now);
    CHECK(!b.router->neighborTelemetry(0xA3, t, at));
    CHECK(b.router->neighborCount(m.now) == 3);
  }
}

static void testBeaconMac() {
  std::printf("beacon MAC\n");
  uint8_t k1[32], k2[32];
  fillKey(k1, 11);
  fillKey(k2, 12);
  auto beaconFrom = [](const Medium& m, uint32_t id, Packet& out) {
    for (auto& f : m.frames)
      if (decode(f.data(), f.size(), out) && out.type == PType::Beacon && out.src == id) return true;
    return false;
  };
  {   // same key: tagged, 4 bytes longer, accepted, and gossip parsing is unaffected
    Medium m;
    auto& a = m.add(0xA1, 0);
    auto& b = m.add(0xB1, 1);
    a.router->setChannelKey(k1);
    b.router->setChannelKey(k1);
    m.run(5000);
    Packet p;
    CHECK(beaconFrom(m, 0xA1, p) && (p.payload[0] & 0x40) && (p.payload.size() - 13) % 11 == 4);
    CHECK(b.router->neighborCount(m.now) == 1 && b.router->stats().beaconMacBad == 0);
  }
  {   // no key on the receiver: a tagged beacon is an ordinary one
    Medium m;
    auto& a = m.add(0xA1, 0);
    auto& b = m.add(0xB1, 1);
    a.router->setChannelKey(k1);
    m.run(5000);
    CHECK(b.router->neighborCount(m.now) == 1);
    CHECK(a.router->neighborCount(m.now) == 1);   // an untagged beacon is accepted by default
  }
  {   // wrong key, default policy: counted, still a neighbor
    Medium m;
    auto& a = m.add(0xA1, 0);
    auto& b = m.add(0xB1, 1);
    a.router->setChannelKey(k1);
    b.router->setChannelKey(k2);
    m.run(5000);
    CHECK(b.router->neighborCount(m.now) == 1 && b.router->stats().beaconMacBad >= 1);
  }
  {   // required: wrong key and no MAC are dropped, the right key passes
    Medium m;
    m.requireBeaconMac = true;
    auto& a = m.add(0xA1, 0);
    auto& b = m.add(0xB1, 1);
    auto& c = m.add(0xC1, 2);
    m.requireBeaconMac = false;
    auto& d = m.add(0xD1, 1.5);                // no key, untagged
    auto& e = m.add(0xE1, 0.5);                // the wrong key
    a.router->setChannelKey(k1);
    b.router->setChannelKey(k1);
    c.router->setChannelKey(k1);
    e.router->setChannelKey(k2);
    m.run(5000);
    Velocity v;
    CHECK(b.router->neighborVelocity(0xA1, v));
    CHECK(!b.router->neighborVelocity(d.router->id(), v));
    CHECK(!b.router->neighborVelocity(e.router->id(), v));
    CHECK(b.router->stats().beaconMacBad >= 2);

    // a forged position under a valid-looking frame fails: the CRC is recomputed, the MAC cannot be
    Packet p;
    CHECK(beaconFrom(m, 0xC1, p));
    p.fwdPos.lat += 0.5;
    uint8_t buf[kMaxFrame];
    size_t n = encode(p, buf, sizeof buf);
    uint32_t bad = a.router->stats().beaconMacBad;
    a.router->onReceive(buf, n, -100, m.now);
    CHECK(a.router->stats().beaconMacBad == bad + 1);
  }
}

static void testVirtualChannel() {
  std::printf("virtual radio: path loss, range, capture, busy\n");
  ChannelModel m;
  CHECK(std::fabs(pathLossDb(m, 1) - 31.7) < 1e-9);
  CHECK(std::fabs(pathLossDb(m, 1000) - (31.7 + 105)) < 1e-9);   // 35 dB per decade
  CHECK(pathLossDb(m, 0.1) == pathLossDb(m, 1));

  Rng r(42);
  double sum = 0, sq = 0;
  const int n = 20000;
  for (int i = 0; i < n; ++i) {
    double g = gaussian(r);
    sum += g;
    sq += g * g;
  }
  CHECK(std::fabs(sum / n) < 0.05 && std::fabs(sq / n - 1) < 0.05);

  Phy phy;
  ChannelModel flat = m;
  flat.fadeSigmaDb = 0;
  const uint8_t f[20] = {1, 2, 3};
  const uint32_t at = airtimeMs(phy, sizeof f);
  uint8_t out[kMaxFrame];
  float rssi = 0, snr = 0;
  {   // 1.5 km: 24 + 2 - 31.7 - 35*log10(1500) = -116.9 dBm, decoded after its airtime
    VirtualChannel c(phy, flat, 1);
    float p = c.onAir(f, sizeof f, kmNorth(0), 24, kmNorth(1.5), 1000);
    CHECK(std::fabs(p - (26 - pathLossDb(m, distanceM(kmNorth(0), kmNorth(1.5))))) < 0.01);
    CHECK(c.busy(1000) && c.busy(1000 + at - 1) && !c.busy(1000 + at));
    CHECK(c.receive(out, sizeof out, rssi, snr, 1000 + at - 1) == 0);
    CHECK(c.receive(out, sizeof out, rssi, snr, 1000 + at) == sizeof f);
    CHECK(out[2] == 3 && rssi == p && c.stats().decoded == 1);
    CHECK(std::fabs(snr - (p - flat.noiseDbm)) < 0.01);   // over the noise floor
    CHECK(c.receive(out, sizeof out, rssi, snr, 1000 + at) == 0);
  }
  {   // 7 km: below the interference floor, ignored entirely
    VirtualChannel c(phy, flat, 1);
    CHECK(c.onAir(f, sizeof f, kmNorth(0), 24, kmNorth(7), 0) < flat.sensitivityDbm);
    CHECK(!c.busy(1) && c.receive(out, sizeof out, rssi, snr, 10000) == 0);
    CHECK(c.stats().outOfRange == 1);
  }
  {   // 4 km: -134 dBm, interference only; not busy, not decoded
    VirtualChannel c(phy, flat, 1);
    float p = c.onAir(f, sizeof f, kmNorth(0), 24, kmNorth(4), 0);
    CHECK(p < flat.sensitivityDbm && p > flat.interfFloorDbm);
    CHECK(!c.busy(1) && c.receive(out, sizeof out, rssi, snr, 10000) == 0 && c.stats().weak == 1);
  }
  {   // no position on either side: dropped
    VirtualChannel c(phy, flat, 1);
    c.onAir(f, sizeof f, Position{}, 24, kmNorth(1), 0);
    c.onAir(f, sizeof f, kmNorth(0), 24, Position{}, 0);
    CHECK(c.stats().noPos == 2 && c.receive(out, sizeof out, rssi, snr, 10000) == 0);
  }
  {   // overlap within 6 dB: both lost; 0.5 km vs 2 km (> 20 dB apart): the strong one captures
    VirtualChannel c(phy, flat, 1);
    c.onAir(f, sizeof f, kmNorth(1.0), 24, kmNorth(0), 0);
    c.onAir(f, sizeof f, kmNorth(1.1), 24, kmNorth(0), at / 2);
    CHECK(c.receive(out, sizeof out, rssi, snr, 3 * at) == 0 && c.stats().collided == 2);
    VirtualChannel d(phy, flat, 1);
    const uint8_t g[20] = {9};
    d.onAir(f, sizeof f, kmNorth(2.0), 24, kmNorth(0), 0);
    d.onAir(g, sizeof g, kmNorth(0.5), 24, kmNorth(0), at / 2);
    CHECK(d.receive(out, sizeof out, rssi, 3 * at) == sizeof g && out[0] == 9);
    CHECK(d.receive(out, sizeof out, rssi, 3 * at) == 0 && d.stats().collided == 1);
    // back to back, no overlap: both decoded
    VirtualChannel e(phy, flat, 1);
    e.onAir(f, sizeof f, kmNorth(1.0), 24, kmNorth(0), 0);
    e.onAir(g, sizeof g, kmNorth(1.1), 24, kmNorth(0), at);
    CHECK(e.receive(out, sizeof out, rssi, 3 * at) == sizeof f && out[0] == 1);
    CHECK(e.receive(out, sizeof out, rssi, 3 * at) == sizeof g && out[0] == 9);
  }
  {   // half duplex: our transmission kills a frame in progress and one that starts during it
    VirtualChannel c(phy, flat, 1);
    c.onAir(f, sizeof f, kmNorth(1), 24, kmNorth(0), 0);
    c.onTransmit(sizeof f, at / 2);
    CHECK(c.busy(at / 2 + at - 1) && !c.busy(at / 2 + at));
    c.onAir(f, sizeof f, kmNorth(1), 24, kmNorth(0), at);
    CHECK(c.receive(out, sizeof out, rssi, snr, 5 * at) == 0 && c.stats().collided == 2);
  }
  {   // fading: about half the frames at the median range get through, more nearer
    auto rate = [&](double km) {
      VirtualChannel c(phy, m, 7);
      int ok = 0;
      for (int i = 0; i < 2000; ++i) {
        uint64_t t = uint64_t(i) * 2 * at;
        c.onAir(f, sizeof f, kmNorth(0), 24, kmNorth(km), t);
        if (c.receive(out, sizeof out, rssi, snr, t + at)) ++ok;
      }
      return ok / 2000.0;
    };
    double median = std::pow(10, (26 - 31.7 + 129) / 35) / 1000;   // ~3.3 km
    CHECK(std::fabs(rate(median) - 0.5) < 0.05);
    CHECK(rate(1.5) > 0.98 && rate(8) < 0.02);
  }
  {   // bounded: more than 16 frames at once are counted, not stored
    VirtualChannel c(phy, flat, 1);
    for (int i = 0; i < 20; ++i) c.onAir(f, sizeof f, kmNorth(1), 24, kmNorth(0), 0);
    CHECK(c.stats().overflow == 4);
  }
}

// MCU ports cap the duplicate-suppression and neighbor tables (bounded heap).
static void testTableCaps() {
  std::printf("router: seen / neighbor table caps\n");
  struct NullRadio : RadioPort {
    bool busy = false;
  unsigned failSos = 0;
  bool channelBusy() override { return busy; }
    bool transmit(const uint8_t*, size_t) override { return true; }
  } radio;
  struct NullApp : AppPort {
    size_t n = 0;
    void onMessage(uint32_t, uint32_t, const std::vector<uint8_t>&) override { ++n; }
  } app;
  Config cfg;
  cfg.nodeId = 0x77;
  cfg.seenCapacity = 16;
  Router r(cfg, radio, app);
  uint8_t buf[kMaxFrame];
  uint64_t now = 1000;
  for (uint32_t i = 0; i < 100; ++i) {
    Packet p;
    p.src = 0x1000 + i;
    p.dst = 0x77;
    p.msgId = i + 1;
    p.payload = {'m'};
    size_t n = encode(p, buf, sizeof buf);
    r.onReceive(buf, n, -90, now);
    now += 50;
    r.tick(now);
  }
  CHECK(app.n == 100);
  std::printf("  seen entries after 100 messages: %zu (cap 16)\n", r.seenSize());
  CHECK(r.seenSize() <= 16);

  for (uint32_t i = 0; i < 600; ++i) {
    Packet b;
    b.type = PType::Beacon;
    b.mode = Mode::ScopedFlood;
    b.hopsLeft = 0;
    b.src = 0x20000 + i;
    b.hasFwdPos = true;
    b.fwdPos = {46.5 + i * 1e-4, -114.0, true};
    size_t n = encode(b, buf, sizeof buf);
    r.onReceive(buf, n, -90, now);
    now += 10;
  }
  std::printf("  neighbor table after 600 beaconing nodes: %zu (cap 512)\n", r.neighborTableSize());
  CHECK(r.neighborTableSize() == 512);
}

int main() {
  testPacket();
  testAead();
  testPosAge();
  testUtil();
  testBeaconTimingFlags();
  testRxSignal();
  testLinkPing();
  testTraceroute();
  testTraceSnr();
  testTraceRelayCap();
  testBeaconVelocity();
  testBeaconMac();
  testBeaconWithoutPosition();
  testCancelStored();
  testBeaconTelemetry();
  testBeaconRecoveryAfterMove();
  testBeaconRecoveryBounds();
  testBeaconRecoveryIdent();
  testSosLostRelayFlood();
  testGroupChannels();
  testChannelStore();
  testLine();
  testDtnCarry();
  testSpray();
  testDtnBloomOffers();
  testDuplicateSuppression();
  testEncryptedRouting();
  testMsgIdCounter();
  testReceiptMacPrimitives();
  testAuthenticatedAck();
  testReceiptInterop();
  testSignedSosAck();
  testSosPartitionedChain();
  testSosLostOffer();
  testSosOfferAfterBeaconAnswers();
  testSosOfferAfterDataAnswers();
  testSosOfferAfterIdentAsk();
  testSosOfferAfterHeardData();
  testSosOfferHoldCapped();
  testSosWeakLinkQuickRecheck();
  testSosReofferOnBetterLink();
  testSosKnownNeighbor();
  testSosEarlyResend();
  testSosBusyChannel();
  testSosRadioFailure();
  testSosCarrierRadioFailure();
  testSosAckRepeats();
  testSosCancel();
  testNoPlaintextDm();
  testSosStopRestart();
  testSosExpiryAndRollover();
  testIdentCrypto();
  testIdentExchange();
  testIdentAnnounceRepeats();
  testIdentRequest();
  testIdentForgery();
  testIdentRestoreLearned();
  testIdentRekey();
  testVirtualChannel();
  testTableCaps();
  testChannelRelayLimit();
  std::printf("\n%d passed, %d failed\n", g_pass, g_fail);
  return g_fail ? 1 : 0;
}
