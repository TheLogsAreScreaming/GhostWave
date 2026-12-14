#include "ghostwave/router.h"

#include "ghostwave/diagnostics.h"

#include <algorithm>
#include <cmath>
#include <cstring>

#include "ghostwave/crypto.h"

namespace gw {
namespace {

constexpr uint64_t kSeenLifetimeMs = 3600 * 1000;
constexpr uint64_t kNbFreshMs = 20 * 60 * 1000;
constexpr uint32_t kJitterMs = 120;
constexpr uint32_t kMsgIdBlock = 128;   // msg_ids saved ahead per write (DESIGN §9.1)
constexpr uint64_t kTickMs = 30 * 1000;
constexpr size_t kLocCapacity = 512;
constexpr size_t kGossipEntries = 3;
constexpr size_t kGossipSize = 11;
constexpr size_t kBeaconFixed = 13;   // flags, velocity, util, store count, bloom
constexpr size_t kBloomOff = 5;
constexpr int kBloomMaxBits = 32;     // past this a DTN offer ignores the filter
constexpr uint8_t kBeaconHasGps = 0x01;
// Beacon velocity (DESIGN §4.4), measured from successive position fixes.
constexpr uint64_t kVelWindowMs = 20 * 1000;
constexpr uint64_t kVelStaleMs = 60 * 1000;   // an older measurement is not sent
constexpr double kVelNoiseM = 10;
constexpr double kPi = 3.14159265358979323846;
constexpr uint8_t kBeaconSos = 0x10;  // sender holds at least one SOS
constexpr uint8_t kBeaconSeek = 0x20;  // sender heard nobody: please answer (DESIGN §6.2)
constexpr uint8_t kBeaconMac = 0x40;   // body ends in a MAC under the channel key (DESIGN §9.1)
// Body ends (before any MAC) in a telemetry trailer (DESIGN §4.4): battery %,
// battery mV, uptime. Shorter than one gossip entry, so a node that predates it
// skips it as a partial entry; its length is (body - 13) % 11.
constexpr uint8_t kBeaconTelemetry = 0x80;
constexpr size_t kTelemetrySize = 7;
// Beacon recovery (DESIGN §6.2). Retries after a boot/move beacon nobody answered.
constexpr uint64_t kSeekBaseMs = 20 * 1000;     // first retry; doubles each time
constexpr uint8_t kSeekRetries = 3;             // per episode
constexpr uint8_t kSeekTokens = 3;              // burst across episodes...
constexpr uint64_t kSeekRefillMs = 15 * 60 * 1000;   // ...refilled one per this
constexpr double kSeekStillM = 20;              // moved more between checks: still walking
constexpr uint32_t kSeekAnswerMaxMs = 8000;     // cap on the answer jitter window
constexpr uint32_t kIdentReplyMaxMs = 1000;     // an asked node answers within 0.1 s to this
constexpr uint32_t kIdentAskMaxMs = 5000;       // a node lacking our key asks 0.5 s to this after our beacon
constexpr size_t kIdentBytes = 120;             // an IDENT on the air
constexpr uint32_t kAnswerHoldMaxMs = 10000;    // an offer waits for answers at most this long
constexpr uint32_t kAnswerTurnMs = 150;         // a receiver's processing before it answers
constexpr size_t kMaxAckBytes = 48;             // an ACK with a MAC and a position is 44 B
constexpr uint32_t kBeaconAnswerMaxMs = 2000;   // a neighbor answers our beacon within 0.2 s to this
constexpr uint64_t kIdentAskGapMs = 10 * 60 * 1000;   // ask one neighbor at most this often
constexpr uint64_t kIdentReplyGapMs = 15 * 1000;      // our IDENTs are at least this far apart
constexpr uint64_t kIdentRepeatMs = 16 * 1000;        // an announcement goes out twice, this far apart
constexpr uint32_t kIdentRepeatJitterMs = 4 * 1000;
constexpr size_t kIdentWantCapacity = 8;
constexpr size_t kIdentAskedCapacity = 32;
constexpr size_t kSosHeader = 4;      // seq (2), accuracy, battery
constexpr size_t kOfferedCapacity = 32;
constexpr uint64_t kSosReofferMs = 15 * 60 * 1000;   // to a neighbor met again
constexpr uint64_t kSosRetryMs = 60 * 1000;   // first re-offer to a known neighbor still lacking it
constexpr uint64_t kSosRetryWeakMs = 15 * 1000;   // re-check soon after an offer on a weak link
constexpr uint64_t kSosRetryBetterMs = 3 * 1000;  // re-offer once the link is clearly better
constexpr uint8_t kSosQuickMax = 2;               // at most this many quick re-checks per neighbor
constexpr int kSosWeakMarginDb = 10;              // a beacon this close to the floor: the link is weak
constexpr int kSosBetterDb = 6;                   // a lacking beacon this much stronger: offer again
constexpr uint8_t kSosRetryMax = 4;           // probes after an offer: 60, 120, 240, 480 s
constexpr size_t kSosProbeCapacity = 8;
constexpr uint64_t kSosRelayGapMs = 15 * 60 * 1000;   // re-flood a superseding seq at most this often
constexpr uint64_t kBeaconReplyMinMs = 10 * 1000;
constexpr size_t kMaxBeaconBytes = 86;   // three gossip entries, telemetry and a MAC (DESIGN §4.4)
constexpr uint8_t kSosDupCancel = 2;  // counter-based flood suppression
constexpr uint64_t kSosEchoWaitMs = 15 * 1000;   // re-send our SOS if no relay is heard by then
constexpr uint32_t kSosEchoJitterMs = 5 * 1000;
constexpr uint8_t kSosResendMax = 2;             // early re-sends per seq: after ~15 s, then ~30 s more

// An SOS ack gets no reply, and it goes out just as the SOS is being relayed, so
// it is easily lost. The responder repeats it: after ~10 s, then ~20 s more.
constexpr uint8_t kSosAckRepeats = 2;
constexpr uint64_t kSosAckRepeatMs = 10 * 1000;
constexpr uint64_t kSosCancelRepeatMs = 15 * 1000;   // a cancel goes out twice
constexpr uint32_t kSosAckRepeatJitterMs = 5 * 1000;

double clampd(double x, double lo, double hi) { return x < lo ? lo : x > hi ? hi : x; }

// Re-offer gap to a known neighbor after `tries` re-offers: doubles, capped.
uint64_t sosRetryGap(uint8_t tries) {
  return std::min<uint64_t>(kSosRetryMs << std::min<uint8_t>(tries, 8), kSosReofferMs);
}

void put32(std::vector<uint8_t>& v, uint32_t x) {
  for (int i = 0; i < 4; ++i) v.push_back((x >> (8 * i)) & 0xFF);
}
uint32_t get32(const uint8_t* p) {
  return p[0] | (p[1] << 8) | (p[2] << 16) | (static_cast<uint32_t>(p[3]) << 24);
}

// Little-endian u16: heading (7 bits, 360/128 degree steps) above speed (9 bits, 0.1 m/s).
uint16_t packVelocity(const Velocity& v) {
  long speed = std::lround(std::min(v.speedMps, 51.1) * 10);
  long heading = std::lround(v.headingDeg * 128 / 360) % 128;
  return static_cast<uint16_t>((heading << 9) | speed);
}

Velocity unpackVelocity(uint16_t raw) {
  return {(raw & 0x1FF) / 10.0, (raw >> 9) * 360.0 / 128};
}

// Two bit positions (k = 2) in the 64-bit beacon Bloom filter for (src, msg_id).
uint32_t bloomHash(uint32_t src, uint32_t mid) {
  uint8_t b[4];
  for (int i = 0; i < 4; ++i) b[i] = (mid >> (8 * i)) & 0xFF;
  return crc32c(b, 4, src);
}
void bloomAdd(uint8_t* bloom, uint32_t src, uint32_t mid) {
  uint32_t h = bloomHash(src, mid);
  bloom[(h & 63) / 8] |= 1 << (h & 7);
  bloom[((h >> 6) & 63) / 8] |= 1 << ((h >> 6) & 7);
}
bool bloomHas(const uint8_t* bloom, uint32_t src, uint32_t mid) {
  uint32_t h = bloomHash(src, mid);
  return (bloom[(h & 63) / 8] & (1 << (h & 7))) && (bloom[((h >> 6) & 63) / 8] & (1 << ((h >> 6) & 7)));
}
// True if a filter is empty enough to act on. With half its bits set about one
// message in four looks held when it is not (fill squared, k = 2), and a full
// store would otherwise look like it holds everything and starve of offers.
bool bloomUsable(const uint8_t* bloom) {
  int bits = 0;
  for (int i = 0; i < 8; ++i)
    for (uint8_t b = bloom[i]; b; b &= b - 1) ++bits;
  return bits <= kBloomMaxBits;
}

void putTelemetry(std::vector<uint8_t>& v, const Telemetry& t) {
  v.push_back(t.batteryPct);
  v.push_back(static_cast<uint8_t>(t.batteryMv));
  v.push_back(static_cast<uint8_t>(t.batteryMv >> 8));
  put32(v, t.uptimeS);
}

// The telemetry trailer of a beacon body (MAC already stripped), if it has one.
// A trailer longer than ours (a later version) is read up to what we know.
bool getTelemetry(const std::vector<uint8_t>& body, Telemetry& t) {
  if (body.size() < kBeaconFixed || !(body[0] & kBeaconTelemetry)) return false;
  size_t len = (body.size() - kBeaconFixed) % kGossipSize;
  if (len < kTelemetrySize) return false;
  const uint8_t* q = body.data() + body.size() - len;
  t.batteryPct = q[0] <= 100 ? q[0] : Telemetry::kNoBattery;
  t.batteryMv = static_cast<uint16_t>(q[1] | (q[2] << 8));
  t.uptimeS = get32(q + 3);
  return true;
}

// seq numbers wrap: a is newer than b if it is ahead by less than half the space
bool seqNewer(uint16_t a, uint16_t b) { return static_cast<int16_t>(a - b) > 0; }

}  // namespace

Router::Router(const Config& cfg, RadioPort& radio, AppPort& app)
    : cfg_(cfg), radio_(radio), app_(app),
      rng_(cfg.rngSeed ? cfg.rngSeed : (0xA5A5ull << 32) ^ cfg.nodeId),
      tokensMs_(cfg.budgetDepthMs) {
  nextMsgId_ = cfg.msgIdStart ? cfg.msgIdStart : (rng_.next() & 0x7FFFFFFFu) | 1;
  msgIdReserved_ = nextMsgId_;   // the first send saves a mark
}

// The next msg_id for a sealed DATA frame, or 0 if none may be used. The
// nonce is src || msg_id || 0 (packet.h), so msg_id must never repeat for one
// source: it counts up, and a block of ids is saved as used before the first
// of them goes out, so a restart continues past every id it may have sent.
uint32_t Router::takeMsgId() {
  if (nextMsgId_ == 0) return 0;
  if (nextMsgId_ >= msgIdReserved_) {
    uint64_t lim = static_cast<uint64_t>(nextMsgId_) + kMsgIdBlock;
    uint32_t limit = lim > 0xFFFFFFFFull ? 0xFFFFFFFFu : static_cast<uint32_t>(lim);
    if (cfg_.saveMsgIdLimit && !cfg_.saveMsgIdLimit(limit)) {
      ++stats_.msgIdSaveFail;
      return 0;
    }
    msgIdReserved_ = limit;
  }
  uint32_t id = nextMsgId_;
  nextMsgId_ = id == 0xFFFFFFFEu ? 0 : id + 1;   // 0xFFFFFFFF is the mark's ceiling, never an id
  return id;
}

Router::~Router() {
  wipe(idKey_.data(), idKey_.size());
  wipe(chanKey_.data(), chanKey_.size());
  for (auto& [id, pr] : peers_) wipe(pr.dm.data(), pr.dm.size());
}

// -------------------------------------------------------------------- keys --

// A new identity drops any IDENT we were sending (it would advertise the old
// key) and re-derives the DM keys of peers already held.
void Router::setIdentityKey(const uint8_t secret[32]) {
  std::memcpy(idKey_.data(), secret, 32);
  haveIdKey_ = true;
  haveSigKey_ = false;
  identBody_.clear();
  for (auto it = peers_.begin(); it != peers_.end();) {
    if (dmKey(idKey_.data(), it->second.xPub.data(), it->second.dm.data())) {
      ++it;
    } else {
      wipe(it->second.dm.data(), it->second.dm.size());
      it = peers_.erase(it);
    }
  }
}

void Router::setChannelKey(const uint8_t key[32]) {
  std::memcpy(chanKey_.data(), key, 32);
  haveChanKey_ = true;
}

bool Router::setSigningKey(const uint8_t seed[32], const std::string& name) {
  uint8_t pub[32], x[32];
  std::vector<uint8_t> body;
  ed25519Public(seed, pub);
  if (nodeIdOf(pub) != cfg_.nodeId || !nodeIdUsable(cfg_.nodeId) || !identBody(seed, name, body))
    return false;
  ed25519SecretToX25519(seed, x);
  setIdentityKey(x);
  wipe(x, sizeof x);
  identBody_ = std::move(body);
  std::memcpy(sigSeed_.data(), seed, 32);
  haveSigKey_ = true;
  return true;
}

bool Router::setPeerEdPub(uint32_t id, const uint8_t edPub[32]) {
  auto it = peers_.find(id);
  if (it == peers_.end() || nodeIdOf(edPub) != id) return false;
  uint8_t x[32];
  ed25519ToX25519(edPub, x);
  if (std::memcmp(x, it->second.xPub.data(), 32) != 0) return false;
  std::memcpy(it->second.edPub.data(), edPub, 32);
  it->second.hasEdPub = true;
  return true;
}

bool Router::addPeerKey(uint32_t id, const uint8_t pub[32]) { return storePeer(id, pub, true, 0); }

bool Router::restoreLearnedPeer(uint32_t id, const uint8_t edPub[32], const std::string& name) {
  if (peers_.count(id) || nodeIdOf(edPub) != id || !nodeIdUsable(id) || name.size() > kIdentNameMax) return false;
  uint8_t x[32];
  ed25519ToX25519(edPub, x);
  const bool ok = storePeer(id, x, false, 0);   // learnedMs 0: the oldest, evicted first
  wipe(x, sizeof x);
  if (!ok) return false;
  Peer& p = peers_[id];
  std::memcpy(p.edPub.data(), edPub, 32);
  p.hasEdPub = true;
  p.name = name;
  return true;
}

// Pinned keys replace whatever we hold; learned ones only fill a free slot (or
// evict the oldest learned key). The caller does the TOFU comparison.
bool Router::storePeer(uint32_t id, const uint8_t pub[32], bool pinned, uint64_t now) {
  Peer pr{};
  if (!haveIdKey_ || !dmKey(idKey_.data(), pub, pr.dm.data())) return false;
  if (!peers_.count(id) && peers_.size() >= cfg_.peerCapacity) {
    auto victim = peers_.end();
    for (auto it = peers_.begin(); it != peers_.end(); ++it)
      if (!it->second.pinned && (victim == peers_.end() || it->second.learnedMs < victim->second.learnedMs))
        victim = it;
    if (victim == peers_.end()) {
      wipe(pr.dm.data(), pr.dm.size());
      return false;
    }
    wipe(victim->second.dm.data(), victim->second.dm.size());
    peers_.erase(victim);
  }
  std::memcpy(pr.xPub.data(), pub, 32);
  pr.pinned = pinned;
  pr.learnedMs = now;
  auto old = peers_.find(id);
  if (old != peers_.end()) {
    pr.name = old->second.name;
    if (old->second.hasEdPub && old->second.xPub == pr.xPub) {
      pr.edPub = old->second.edPub;
      pr.hasEdPub = true;
    }
    wipe(old->second.dm.data(), old->second.dm.size());
  }
  peers_[id] = pr;
  wipe(pr.dm.data(), pr.dm.size());
  identWant_.erase(id);
  return true;
}

std::vector<PeerInfo> Router::peerList() const {
  std::vector<PeerInfo> out;
  out.reserve(peers_.size());
  for (auto& kv : peers_) {
    PeerInfo pi;
    pi.id = kv.first;
    pi.xPub = kv.second.xPub;
    pi.name = kv.second.name;
    pi.edPub = kv.second.edPub;
    pi.hasEdPub = kv.second.hasEdPub;
    pi.pinned = kv.second.pinned;
    out.push_back(pi);
  }
  return out;
}

bool Router::setPeerName(uint32_t id, const std::string& name) {
  auto it = peers_.find(id);
  if (it == peers_.end()) return false;
  it->second.name = name;
  return true;
}

// `key`, if given, is set to the key that opened it: receipts are MACed under it.
bool Router::openData(const Packet& p, std::vector<uint8_t>& plain, const uint8_t** key) {
  auto pr = peers_.find(p.src);
  if (pr != peers_.end() && aeadOpen(p, pr->second.dm.data(), plain)) {
    if (key) *key = pr->second.dm.data();
    return true;
  }
  if (!haveChanKey_ || !aeadOpen(p, chanKey_.data(), plain)) return false;
  if (key) *key = chanKey_.data();
  return true;
}

// How a receipt from `acker` for our message `msgId` is proven (DESIGN §9.1.2),
// or -1 to drop it. `mac`: its 8-byte receipt MAC, null when it carries none.
int Router::receiptProof(uint32_t acker, uint32_t msgId, const uint8_t* mac) {
  auto pr = peers_.find(acker);
  if (mac) {
    if (pr != peers_.end() && ackMacCheck(pr->second.dm.data(), acker, cfg_.nodeId, msgId, mac)) {
      pr->second.ackMac = true;   // revision 2: from now on its receipts must carry one
      return kProofFull;
    }
    if (haveChanKey_ && ackMacCheck(chanKey_.data(), acker, cfg_.nodeId, msgId, mac)) return kProofPartial;
    return -1;
  }
  // No MAC: an older node, or a forger stripping it. Accepted only while
  // neither the config nor this peer's history says it should have one.
  if (cfg_.requireAckMac || (pr != peers_.end() && pr->second.ackMac)) return -1;
  return kProofNone;
}

// Our message `k` reached `dst`: reported once, and once more if a better
// proof follows (an older node's link ack, then a MACed end-to-end ack).
void Router::reportDelivered(const Key& k, uint32_t dst, uint8_t proof) {
  Seen& ds = seen_[k];
  if (ds.acked && proof <= ds.proof) return;
  ds.acked = true;
  ds.proof = proof;
  app_.onDelivered(dst, k.mid, proof);
}

// ------------------------------------------------------------------ inputs --

void Router::setPosition(const Position& p, uint64_t now) {
  pos_ = p;
  havePos_ = p.valid;
  updateVelocity(p, now);
}

// Velocity from successive fixes, so every host gets it without a GPS speed
// field. Below kVelNoiseM over the window reads as stopped: that is fix jitter.
void Router::updateVelocity(const Position& p, uint64_t now) {
  if (!p.valid) {
    velAnchorSet_ = false;
    velSpeed_ = {};
    return;
  }
  if (!velAnchorSet_) {
    velAnchorSet_ = true;
    velAnchor_ = p;
    velAnchorT_ = now;
    return;
  }
  uint64_t dt = now - velAnchorT_;
  if (dt < kVelWindowMs) return;
  double d = distanceM(velAnchor_, p);
  Velocity v;
  if (dt <= kVelStaleMs && d >= kVelNoiseM) {
    v.speedMps = d / (dt / 1000.0);
    const double r = kPi / 180;
    double dl = (p.lon - velAnchor_.lon) * r;
    double y = std::sin(dl) * std::cos(p.lat * r);
    double x = std::cos(velAnchor_.lat * r) * std::sin(p.lat * r) -
               std::sin(velAnchor_.lat * r) * std::cos(p.lat * r) * std::cos(dl);
    v.headingDeg = std::fmod(std::atan2(y, x) / r + 360.0, 360.0);
  }
  velSpeed_ = v;
  velT_ = now;
  velAnchor_ = p;
  velAnchorT_ = now;
}

bool Router::neighborVelocity(uint32_t id, Velocity& out) const {
  auto it = nb_.find(id);
  if (it == nb_.end()) return false;
  out = it->second.velocity;
  return true;
}

void Router::setOwnTelemetry(const Telemetry& t, uint64_t now) {
  ownTel_ = t;
  ownTelAt_ = now;
  ownTelSet_ = true;
}

bool Router::ownTelemetry(uint64_t now, Telemetry& out) const {
  if (!ownTelSet_) return false;
  out = ownTel_;
  if (out.uptimeS != Telemetry::kNoUptime) {
    uint64_t up = out.uptimeS + (now > ownTelAt_ ? (now - ownTelAt_) / 1000 : 0);
    out.uptimeS = static_cast<uint32_t>(std::min<uint64_t>(up, Telemetry::kNoUptime - 1));
  }
  return true;
}

bool Router::neighborTelemetry(uint32_t id, Telemetry& out, uint64_t& heardMs) const {
  auto it = nb_.find(id);
  if (it == nb_.end() || !it->second.hasTel) return false;
  out = it->second.tel;
  heardMs = it->second.heardMs;
  return true;
}

void Router::addKnownPosition(uint32_t id, const Position& p, uint64_t obsMs) { learn(id, p, obsMs); }

uint32_t Router::send(uint32_t dst, const std::vector<uint8_t>& payload, uint64_t now) {
  lastSendHeld_ = false;
  if (!canSealTo(dst)) return 0;   // never put a DM on the air in the clear
  Packet p;
  p.type = PType::Data;
  p.src = cfg_.nodeId;
  p.dst = dst;
  p.msgId = takeMsgId();
  if (!p.msgId) return 0;
  p.hopsLeft = cfg_.hopLimit;
  p.payload = payload;
  if (havePos_) {
    p.hasSrcPos = true;
    p.srcPos = pos_;
    p.srcAge = 0;
  }
  // seal now: every field the AEAD covers is final from here on
  auto pr = peers_.find(dst);
  if (pr != peers_.end()) {
    if (!aeadSeal(p, pr->second.dm.data())) return 0;
  } else if (haveChanKey_) {
    if (!aeadSeal(p, chanKey_.data())) return 0;
  }
  Key k = keyOf(p);
  seen_[k].t = now;
  auto it = loc_.find(dst);
  if (havePos_ && it != loc_.end()) {
    p.hasDstPos = true;
    p.dstPos = it->second.pos;
    p.dstAge = ageEncode(static_cast<uint32_t>((now - std::min(now, it->second.obsMs)) / 1000));
    geoSend(p, now);
  } else {
    storeMsg(p, true, 1 << cfg_.sprayCopiesLog2, now);
    auto se = store_.find(k);
    bool direct = false;
    for (auto& [id, n] : nb_) {
      if (se == store_.end() || se->second.copies <= 1) break;
      if (now - n.heardMs > 5 * 60 * 1000) continue;
      if (id == dst) {
        unicast(p, shortId(id), 1, now);
        direct = true;
        break;
      }
      se->second.given.insert(shortId(id));
      unicast(p, shortId(id), se->second.copies / 2, now);
    }
    lastSendHeld_ = !direct;
  }
  return p.msgId;
}

void Router::onReceive(const uint8_t* buf, size_t len, float rssi, float snrDb, uint64_t now) {
  heardAirMs_ += airtimeMs(cfg_.phy, len);
  Packet p;
  if (!decode(buf, len, p)) {
    ++stats_.rxBad;
    return;
  }
  ++stats_.rx;
  if (p.prevHop == me16() && p.src == cfg_.nodeId && p.type == PType::Beacon) return;
  rxDbm_ = static_cast<int>(rssi < -200.f ? -200.f : rssi > 50.f ? 50.f : rssi + (rssi < 0 ? -0.5f : 0.5f));
  lastDbm_ = rxDbm_, lastMs_ = now, heardAny_ = true;
  rxSnrQ_ = diag::snrQuarterDb(snrDb);
  rxHopsLeft_ = p.hopsLeft;
  struct InRx {
    bool& f;
    explicit InRx(bool& x) : f(x) { f = true; }
    ~InRx() { f = false; }
  } inRx(inRx_);
  if (p.hasSrcPos && p.srcAge != 0xFF && p.src != cfg_.nodeId) {
    uint64_t age = ageDecode(p.srcAge) * 1000ull;
    learn(p.src, p.srcPos, now > age ? now - age : 0);
  }
  if (p.type == PType::Data || p.type == PType::Ack) {
    // its next hop or destination answers at once, and a geo relay may pass
    // it on after its contention jitter: some may be out of our hearing, so
    // an SOS offer waits (now is about when the frame ended)
    const uint64_t dur = airtimeMs(cfg_.phy, len);
    const uint64_t ack = kAnswerTurnMs + 2ull * airtimeMs(cfg_.phy, kMaxAckBytes);
    answersEnd_ = std::max(answersEnd_, now + std::max<uint64_t>(ack, 3 * dur + kJitterMs));
  }
  switch (p.type) {
    case PType::Beacon:
      if (checkBeaconMac(p)) onBeacon(p, now);
      break;
    case PType::LinkAck: onLinkAck(p, now); break;
    case PType::Ack: onAck(p, now); break;
    case PType::Data: onData(p, rssi, now); break;
    case PType::Sos: onSos(p, now); break;
    case PType::SosAck: onSosAck(p, now); break;
    case PType::SosCancel: onSosCancel(p, now); break;
    case PType::Diag: onDiag(p, now); break;
    case PType::Ident: onIdent(p, now); break;
    default: break;
  }
}

// -------------------------------------------------------------------- tick --

void Router::tick(uint64_t now) {
  if (pingOn_ && now >= ping_.deadline) {
    pingOn_ = false;
    app_.onLinkPing(ping_.node, false, 0, 0);
  }
  if (traceOn_ && now >= trace_.deadline) {
    traceOn_ = false;
    TraceResult r;
    r.target = trace_.target;
    app_.onTrace(r);   // unanswered: nothing known about the path
  }
  for (auto it = pending_.begin(); it != pending_.end();) {
    if (it->second.fireAt > now) {
      ++it;
      continue;
    }
    Pending pd = std::move(it->second);
    Key k = it->first;
    it = pending_.erase(it);
    seen_[k].custodyUp = pd.upstream;
    fresherTarget(pd.pkt, now);
    ++stats_.forwarded;
    geoSend(pd.pkt, now);
  }

  std::vector<Key> expired;
  for (auto& [k, a] : awaiting_)
    if (a.deadline <= now) expired.push_back(k);
  for (const Key& k : expired) {
    auto it = awaiting_.find(k);
    if (it == awaiting_.end()) continue;
    if (!it->second.item->sent) {           // still queued behind CSMA/budget
      it->second.deadline = now + 500;
      continue;
    }
    Await a = std::move(it->second);
    awaiting_.erase(it);
    if (a.triesLeft > 0 || !a.wide) {
      // a failed narrow-area attempt always gets one wide retry
      geoSend(a.orig, now, std::max(1, a.triesLeft), true);
    } else if (a.orig.type == PType::Data) {
      storeMsg(a.orig, false, 1, now);
    }
  }

  std::vector<std::pair<Key, uint16_t>> uexp;
  for (auto& [k, u] : uni_)
    if (u.deadline <= now) uexp.push_back(k);
  for (auto& uk : uexp) {
    auto it = uni_.find(uk);
    UniAwait& u = it->second;
    if (!u.item->sent) {
      u.deadline = now + 500;
      continue;
    }
    if (u.triesLeft <= 0) {
      auto se = store_.find(uk.first);
      if (se != store_.end()) se->second.given.erase(uk.second);
      uni_.erase(it);
      continue;
    }
    --u.triesLeft;
    u.item = enqueue(u.item->pkt, u.item->own, now);
    u.deadline = now + 3 * airtimeMs(cfg_.phy, encodedSize(u.item->pkt)) + 1500;
  }

  if (now >= nextBeaconCheck_) {
    nextBeaconCheck_ = now + kTickMs;
    beaconTick(now);
  }
  if (beaconSoonAt_ && now >= beaconSoonAt_) {
    beaconSoonAt_ = 0;
    if (!beaconed_ || now - lastBeaconT_ >= kBeaconReplyMinMs) sendBeacon(now);
  }
  seekTick(now);
  sosTick(now);
  identTick(now);
  chanResendTick(now);

  for (auto it = store_.begin(); it != store_.end();)
    it = (now - it->second.created > cfg_.storeTtlMs) ? store_.erase(it) : std::next(it);
  for (auto it = seen_.begin(); it != seen_.end();)
    it = (now - it->second.t > kSeenLifetimeMs && !pending_.count(it->first) &&
          !awaiting_.count(it->first) && !store_.count(it->first))
             ? seen_.erase(it)
             : std::next(it);
  // Over capacity (only on a very busy channel): drop the oldest entries that
  // nothing else refers to. A dropped one at worst lets an old duplicate through.
  while (cfg_.seenCapacity && seen_.size() > cfg_.seenCapacity) {
    auto victim = seen_.end();
    for (auto it = seen_.begin(); it != seen_.end(); ++it) {
      if (pending_.count(it->first) || awaiting_.count(it->first) || store_.count(it->first)) continue;
      if (victim == seen_.end() || it->second.t < victim->second.t) victim = it;
    }
    if (victim == seen_.end()) break;
    seen_.erase(victim);
  }

  serviceMac(now);
}

// --------------------------------------------------------------------- MAC --

Router::TxPtr Router::enqueue(const Packet& p, bool own, uint64_t now) {
  auto item = std::make_shared<TxItem>();
  item->pkt = p;
  item->own = own;
  item->readyAt = now;
  item->seq = ++txSeq_;
  txq_.push_back(item);
  return item;
}

double Router::budgetRate(uint64_t now) const {
  return std::max(cfg_.budgetFloor, cfg_.budgetShare / (neighborCount(now) + 1.0));
}

void Router::serviceMac(uint64_t now) {
  txq_.erase(std::remove_if(txq_.begin(), txq_.end(), [](const TxPtr& t) { return t->cancelled; }),
             txq_.end());
  if (now < macBackoffUntil_) return;
  TxPtr best;
  for (auto& t : txq_) {
    if (t->readyAt > now) continue;
    if (t->waitAnswers && now < answersEnd_ && now < t->readyAt + kAnswerHoldMaxMs) continue;
    if (!best || t->pkt.prio > best->pkt.prio ||
        (t->pkt.prio == best->pkt.prio && t->seq < best->seq))
      best = t;
  }
  if (!best) return;
  uint8_t buf[kMaxFrame];
  size_t len = encode(best->pkt, buf, sizeof buf);
  if (len == 0) {       // cannot fit: drop
    best->cancelled = true;
    return;
  }
  uint32_t dur = airtimeMs(cfg_.phy, len);
  if (best->own && best->pkt.prio < kPrioSos) {
    double rate = budgetRate(now);
    tokensMs_ = std::min(cfg_.budgetDepthMs, tokensMs_ + (now - tokensT_) * rate);
    tokensT_ = now;
    if (tokensMs_ < dur) {
      best->readyAt = now + static_cast<uint64_t>((dur - tokensMs_) / rate) + 1;
      return;
    }
    tokensMs_ -= dur;
  }
  if (radio_.channelBusy()) {
    macBackoffUntil_ = now + rng_.range(50, 600);
    return;
  }
  txq_.erase(std::find(txq_.begin(), txq_.end(), best));
  if (radio_.transmit(buf, len)) {
    best->sent = true;
    best->sentAt = now;
    ++stats_.tx;
    stats_.airMs += dur;
    if (best->pkt.type == PType::Data || best->pkt.type == PType::Ack) {
      // Who answers: the next hop or destination at once (LINK_ACK, ACK), and
      // a geo relay after its contention jitter (up to 2 airtimes + jitter),
      // for one more airtime. Some may be out of our hearing.
      const uint64_t ack = dur + kAnswerTurnMs + 2ull * airtimeMs(cfg_.phy, kMaxAckBytes);
      const uint64_t relay = 4ull * dur + kJitterMs;
      answersEnd_ = std::max(answersEnd_, now + std::max(ack, relay));
    } else if (best->pkt.type == PType::Ident && best->pkt.dst != kBroadcast) {
      // an ask: the node answers with its IDENT 0.1-1 s after hearing it (onIdent)
      answersEnd_ =
          std::max<uint64_t>(answersEnd_, now + dur + kIdentReplyMaxMs + airtimeMs(cfg_.phy, len) + kJitterMs);
    }
  } else {
    // The queue entry has already been removed. Mark the failed attempt
    // cancelled so a retained SOS offer pointer cannot indefinitely block
    // re-offering to this or another neighbor.
    best->cancelled = true;
  }
  // A queued SOS has not had a chance to be echoed yet. Start each echo
  // window at the radio attempt, including retries. A failed transmit still
  // needs a bounded retry; merely waiting behind CSMA must not consume one.
  if (best == sosOwnTx_ && sosOn_ && !sosEcho_ && sosResends_ < kSosResendMax) {
    uint64_t wait = kSosEchoWaitMs << sosResends_;
    sosResendAt_ = now + wait + rng_.range(0, kSosEchoJitterMs);
  }
  macBackoffUntil_ = now + dur;   // radio is half duplex
}

// ---------------------------------------------------------------- location --

void Router::learn(uint32_t id, const Position& p, uint64_t obsMs) {
  if (id == cfg_.nodeId || !p.valid) return;
  auto it = loc_.find(id);
  if (it != loc_.end()) {
    if (it->second.obsMs < obsMs) it->second = {p, obsMs};
    return;
  }
  if (loc_.size() >= kLocCapacity) {
    auto oldest = std::min_element(loc_.begin(), loc_.end(), [](auto& a, auto& b) {
      return a.second.obsMs < b.second.obsMs;
    });
    loc_.erase(oldest);
  }
  loc_[id] = {p, obsMs};
}

bool Router::fresherTarget(Packet& p, uint64_t now) const {
  auto it = loc_.find(p.dst);
  if (it == loc_.end()) return false;
  uint64_t age = p.hasDstPos ? ageDecode(p.dstAge) * 1000ull : UINT64_MAX;
  uint64_t pktObs = (age == UINT64_MAX || age > now) ? 0 : now - age;
  if (p.hasDstPos && it->second.obsMs <= pktObs) return false;
  p.hasDstPos = true;
  p.dstPos = it->second.pos;
  p.dstAge = ageEncode(static_cast<uint32_t>((now - std::min(now, it->second.obsMs)) / 1000));
  return true;
}

size_t Router::neighborCount(uint64_t now) const {
  size_t n = 0;
  for (auto& [id, nb] : nb_)
    if (now - nb.heardMs < kNbFreshMs) ++n;
  return n;
}

size_t Router::freshNeighbors(uint64_t now, uint32_t* out, size_t max) const {
  size_t n = 0;
  for (auto& [id, nb] : nb_) {
    if (n == max) break;
    if (now - nb.heardMs < kNbFreshMs) out[n++] = id;
  }
  return n;
}

bool Router::closerNeighbor(const Position& tgt, uint64_t maxAge, uint64_t now) const {
  double mine = distanceM(pos_, tgt);
  for (auto& [id, n] : nb_)
    if (now - n.heardMs < maxAge && n.pos.valid && distanceM(n.pos, tgt) < mine - cfg_.progressThresholdM)
      return true;
  return false;
}

// -------------------------------------------------------------- forwarding --

void Router::geoSend(const Packet& f, uint64_t now, int tries, bool wide) {
  if (!havePos_ || !f.hasDstPos) {
    if (f.type == PType::Data) storeMsg(f, !f.hasDstPos, 1, now);
    return;
  }
  Key k = keyOf(f);
  if (tries < 0) {
    bool closer = closerNeighbor(f.dstPos, 10 * 60 * 1000, now) || nb_.count(f.dst);
    tries = closer ? 3 : 2;
  }
  Packet g = f;
  g.mode = Mode::Geo;
  g.hasFwdPos = true;
  g.fwdPos = pos_;
  g.prevHop = me16();
  g.nextHop = 0;
  // the narrow forwarding area only pays off where it is crowded (sim: DESIGN §5.2)
  g.wide = wide || neighborCount(now) < cfg_.areaMinNeighbors;
  TxPtr item = enqueue(g, f.src == cfg_.nodeId, now);
  uint32_t unit = airtimeMs(cfg_.phy, encodedSize(g));
  uint64_t wait = cfg_.contentionK * unit + 2 * unit + 2500;
  awaiting_[k] = Await{f, item, tries - 1, now + wait, pos_, f.prevHop, g.wide};
}

void Router::scheduleForward(const Packet& f, float rssi, uint64_t now) {
  if (!havePos_ || !f.hasFwdPos || !f.hasDstPos || f.hopsLeft == 0) return;
  const Position& tgt = f.dstPos;
  double dtot = distanceM(f.fwdPos, tgt);
  double prog = dtot - distanceM(pos_, tgt);
  if (prog < cfg_.progressThresholdM) return;
  if (!f.wide && dtot > 0) {
    // first attempt: only nodes inside a circle of diameter D toward the target
    // contend, so every candidate can hear every other one (no hidden forks)
    double d = std::min(cfg_.areaDiameterM, dtot);
    Position c = lerp(f.fwdPos, tgt, d / 2 / dtot);
    if (distanceM(pos_, c) > d / 2) return;
  }
  double q = clampd((rssi - cfg_.phy.sensitivityDbm) / 10.0, 0.2, 1.0);
  double s = 1.0 - clampd(prog * q / cfg_.phy.maxRangeM, 0, 1);
  bool destFirst = dtot < 0.4 * cfg_.phy.maxRangeM;   // let the target ack first
  double unit = airtimeMs(cfg_.phy, encodedSize(f));
  double delay = (s * cfg_.contentionK + (destFirst ? cfg_.contentionK + 1 : 0)) * unit;
  Packet g = f;
  g.hopsLeft = f.hopsLeft - 1;
  pending_[keyOf(f)] = Pending{g, now + static_cast<uint64_t>(delay) + rng_.range(0, kJitterMs), f.prevHop};
}

void Router::overheard(const Key& k, const Packet& f, uint64_t now) {
  if (f.hasFwdPos && f.hasDstPos) {
    const Position& tgt = f.dstPos;
    auto a = awaiting_.find(k);
    auto pd = pending_.find(k);
    auto st = store_.find(k);
    if (a != awaiting_.end()) {
      if (!a->second.item->sent) {
        if (f.prevHop != a->second.upstream) implicitAck(k);   // someone else took custody
      } else if (distanceM(f.fwdPos, tgt) <
                 distanceM(a->second.posAtTx, tgt) - cfg_.progressThresholdM / 2) {
        implicitAck(k);
      }
    } else if (pd != pending_.end()) {
      if (f.prevHop != pd->second.upstream) implicitAck(k);
    } else if (st != store_.end() && havePos_ && distanceM(f.fwdPos, tgt) < distanceM(pos_, tgt)) {
      store_.erase(st);
    }
  }
  // we already took custody and our upstream is retrying: tell it to stop
  Seen& s = seen_[k];
  if (s.custodyUp >= 0 && f.prevHop == s.custodyUp && !awaiting_.count(k) && !pending_.count(k) &&
      now - s.lackT > 5000) {
    s.lackT = now;
    sendLinkAck(k, f.prevHop, now);
  }
}

void Router::implicitAck(const Key& k) {
  auto a = awaiting_.find(k);
  if (a != awaiting_.end()) {
    a->second.item->cancelled = true;
    awaiting_.erase(a);
  }
  pending_.erase(k);
  store_.erase(k);
}

// macKey: we are the frame's destination and opened it with this key; the link
// ack then carries the receipt MAC, as it may be the sender's only receipt.
void Router::sendLinkAck(const Key& k, uint16_t to, uint64_t now, const uint8_t* macKey) {
  Packet p;
  p.type = PType::LinkAck;
  p.mode = Mode::Unicast;
  p.src = cfg_.nodeId;
  p.dst = kBroadcast;
  p.msgId = k.mid;
  p.hopsLeft = 0;
  p.prevHop = me16();
  p.nextHop = to;
  p.payload.push_back(k.type);
  put32(p.payload, k.src);
  if (macKey) {
    uint8_t mac[kAckMacSize];
    ackMac(macKey, cfg_.nodeId, k.src, k.mid, mac);
    p.payload.insert(p.payload.end(), mac, mac + kAckMacSize);
  }
  enqueue(p, false, now);
}

// -------------------------------------------------------------- DTN store --

bool Router::cancelStored(uint32_t msgId, bool& copiesOut) {
  copiesOut = false;
  const Key k{static_cast<uint8_t>(PType::Data), cfg_.nodeId, msgId};
  auto se = store_.find(k);
  if (se == store_.end()) return false;
  const std::set<uint16_t> given = se->second.given;
  store_.erase(se);
  auto sameKey = [&k](const Key& o) { return o.type == k.type && o.src == k.src && o.mid == k.mid; };
  for (uint16_t to : given)
    if (!uni_.count({k, to})) copiesOut = true;   // that neighbor already took its copies
  for (auto it = uni_.begin(); it != uni_.end();) {
    if (!sameKey(it->first.first)) {
      ++it;
      continue;
    }
    if (it->second.item->sent) {
      copiesOut = true;   // on the air already: it may arrive
      ++it;
      continue;
    }
    it->second.item->cancelled = true;
    it = uni_.erase(it);
  }
  return true;
}

void Router::storeMsg(const Packet& f, bool spray, int copies, uint64_t now) {
  Key k = keyOf(f);
  auto s = seen_.find(k);
  if (s != seen_.end() && s->second.acked) return;
  if (store_.size() >= cfg_.storeCapacity && !store_.count(k)) {
    auto oldest = std::min_element(store_.begin(), store_.end(), [](auto& a, auto& b) {
      if (a.second.pkt.prio != b.second.pkt.prio) return a.second.pkt.prio < b.second.pkt.prio;
      return a.second.created < b.second.created;
    });
    store_.erase(oldest);
  }
  Seen& sn = seen_[k];
  sn.t = now;
  store_[k] = StoreEntry{f, spray, copies, {}, now, now, sn.storeAttempts};
  ++stats_.stored;
}

bool Router::storeReady(const StoreEntry& e, uint64_t now) const {
  uint64_t gap = std::min<uint64_t>(600000, 30000ull << std::min<int>(e.attempts, 5));
  return now - e.last >= gap;
}

void Router::reattempt(const Key& k, uint64_t now) {
  StoreEntry e = store_[k];
  store_.erase(k);
  Seen& s = seen_[k];
  s.t = now;
  // the count survives a failed attempt (it lives on the dedup entry), so
  // backoff keeps growing if the message lands back in the store
  if (s.storeAttempts < 255) ++s.storeAttempts;
  geoSend(e.pkt, now, 2, true);
}

void Router::retryStore(uint64_t now) {
  if (!havePos_) return;
  std::vector<Key> keys;
  for (auto& [k, e] : store_) keys.push_back(k);
  for (const Key& k : keys) {
    auto it = store_.find(k);
    if (it == store_.end()) continue;
    StoreEntry& e = it->second;
    auto lc = loc_.find(e.pkt.dst);
    if (e.spray && lc != loc_.end()) {
      Packet p = e.pkt;
      store_.erase(it);
      fresherTarget(p, now);
      geoSend(p, now);
    } else if (!e.spray && e.pkt.hasDstPos && storeReady(e, now) &&
               closerNeighbor(e.pkt.dstPos, 180 * 1000, now)) {
      reattempt(k, now);
    }
  }
}

void Router::unicast(const Packet& f, uint16_t nh, int copies, uint64_t now) {
  Packet g = f;
  g.mode = Mode::Unicast;
  g.nextHop = nh;
  g.prevHop = me16();
  int log2 = 0;
  while ((1 << (log2 + 1)) <= copies && log2 < 15) ++log2;
  g.copiesLog2 = static_cast<uint8_t>(log2);
  g.hasFwdPos = havePos_;
  g.fwdPos = pos_;
  TxPtr item = enqueue(g, f.src == cfg_.nodeId, now);
  uni_[{keyOf(f), nh}] =
      UniAwait{f, item, 2, now + 3 * airtimeMs(cfg_.phy, encodedSize(g)) + 1500, copies};
}

// ---------------------------------------------------------------- receive --

void Router::onBeacon(const Packet& p, uint64_t now) {
  // The sender's other neighbors may answer this beacon within 0.2-2 s, and
  // some may not hear us: an SOS offer (often prompted by this very beacon)
  // waits until they are done.
  answersEnd_ =
      std::max<uint64_t>(answersEnd_, now + kBeaconAnswerMaxMs + airtimeMs(cfg_.phy, kMaxBeaconBytes) + kJitterMs);
  // A beacon without a position (the sender has no fix) still makes it a
  // neighbor: it can take direct messages, though not geographic forwarding.
  auto old = nb_.find(p.src);
  bool isNew = old == nb_.end() || now - old->second.heardMs >= kNbFreshMs;
  const uint8_t* bloom = p.payload.size() >= kBeaconFixed ? p.payload.data() + kBloomOff : nullptr;
  bool carrier = !p.payload.empty() && (p.payload[0] & kBeaconSos);
  if (carrier && bloom && sosOn_) {   // it holds our current seq: as good as hearing a relay
    auto own = sos_.find(cfg_.nodeId);
    if (own != sos_.end() && bloomHas(bloom, cfg_.nodeId, own->second.pkt.msgId)) sosEcho_ = true;
  }
  // a known neighbor that still carries no SOS at all missed what we hold (a
  // lost offer, or we picked it up since): re-offer with backoff (DESIGN §8).
  // One that is merely behind by a seq is left to the relay gap.
  bool empty = bloom && !carrier;
  bool lacks = true;
  if (isNew || empty) lacks = offerSos(p.src, bloom, !isNew, empty, now);
  if (!lacks || carrier) sosProbe_.erase(shortId(p.src));
  // a neighbor carrying SOS can only filter its offers by our Bloom filter:
  // let it see one now instead of at our next scheduled beacon, if it is new,
  // or known while we hold no SOS (once per filter it shows: it came back
  // carrying one). A beacon with next_hop = us asks the same (a probe).
  uint64_t theirs = 0, answered = isNew ? 0 : old->second.bloomAnswered;
  if (bloom)
    for (int i = 0; i < 8; ++i) theirs |= static_cast<uint64_t>(bloom[i]) << (8 * i);
  bool ahead = bloom && sos_.empty() && theirs != answered;
  if ((carrier && (isNew || ahead)) || (p.nextHop && p.nextHop == me16())) {
    beaconSoonAt_ = now + rng_.range(200, kBeaconAnswerMaxMs);
    answered = theirs;
  }
  seekHeard_ = true;
  if (!p.payload.empty() && (p.payload[0] & kBeaconSeek)) {
    // Everyone in range answers this one, so spread the answers over a window
    // sized for them: 0.2-2 s is too tight for two nodes at SF9.
    uint32_t window = static_cast<uint32_t>(
        std::min<uint64_t>(kSeekAnswerMaxMs, 2 * airtimeMs(cfg_.phy, kMaxBeaconBytes) * (neighborCount(now) + 2)));
    beaconSoonAt_ = now + 200 + rng_.range(0, window);
  }
  if (old == nb_.end() && nb_.size() >= kLocCapacity) {
    nb_.erase(std::min_element(nb_.begin(), nb_.end(), [](auto& a, auto& b) {
      return a.second.heardMs < b.second.heardMs;
    }));
  }
  Velocity velocity;
  if (p.payload.size() >= kBeaconFixed)
    velocity = unpackVelocity(static_cast<uint16_t>(p.payload[1] | (p.payload[2] << 8)));
  nb_[p.src] = {p.hasFwdPos ? p.fwdPos : Position{}, now, answered, velocity};
  if (p.hasFwdPos) learn(p.src, p.fwdPos, now);
  app_.onNeighbor(p.src, p.fwdPos, isNew);
  Telemetry tel;
  if (getTelemetry(p.payload, tel)) {   // a beacon without it clears the old one
    Neighbor& n = nb_[p.src];
    n.hasTel = true;
    n.tel = tel;
    app_.onTelemetry(p.src, tel);
  }
  wantIdent(p.src, now);
  if (p.payload.size() >= kBeaconFixed) {
    for (size_t off = kBeaconFixed; off + kGossipSize <= p.payload.size(); off += kGossipSize) {
      const uint8_t* g = p.payload.data() + off;
      uint8_t age = g[10];
      if (age == 0xFF) continue;
      uint64_t a = ageDecode(age) * 1000ull;
      learn(get32(g), unpackPos(g + 4), now > a ? now - a : 0);
    }
  }
  if (!havePos_) return;
  const bool useBloom = bloom && bloomUsable(bloom);
  std::vector<Key> keys;
  for (auto& [k, e] : store_) keys.push_back(k);
  for (const Key& k : keys) {
    auto it = store_.find(k);
    if (it == store_.end()) continue;
    StoreEntry& e = it->second;
    if (e.pkt.dst == p.src) {
      unicast(e.pkt, shortId(p.src), e.copies, now);
      continue;
    }
    if (e.spray && loc_.count(e.pkt.dst)) {
      Packet q = e.pkt;
      store_.erase(it);
      fresherTarget(q, now);
      geoSend(q, now);
      continue;
    }
    if (!e.spray) {
      double myDist = distanceM(pos_, e.pkt.dstPos);
      if (storeReady(e, now) &&
          distanceM(p.fwdPos, e.pkt.dstPos) < myDist - cfg_.progressThresholdM)
        reattempt(k, now);
    } else if (e.copies > 1 && !e.given.count(shortId(p.src))) {
      // It already carries this one (§5.4). A false positive only keeps the
      // copies for the next neighbor or its next beacon, so `given` stays unset.
      if (useBloom && bloomHas(bloom, k.src, k.mid)) {
        ++stats_.dtnOffersSkipped;
        continue;
      }
      e.given.insert(shortId(p.src));
      unicast(e.pkt, shortId(p.src), e.copies / 2, now);
    }
  }
}

void Router::onLinkAck(const Packet& p, uint64_t now) {
  (void)now;
  if (p.payload.size() < 5) return;
  Key k{p.payload[0], get32(p.payload.data() + 1), p.msgId};
  if (p.nextHop != me16()) {
    if (pending_.count(k)) implicitAck(k);   // it already arrived further on
    return;
  }
  auto u = uni_.find({k, p.prevHop});
  if (u == uni_.end()) {
    implicitAck(k);
    return;
  }
  const uint32_t dst = u->second.orig.dst;
  bool toDst = shortId(dst) == p.prevHop;
  int given = u->second.copies;
  uni_.erase(u);
  auto se = store_.find(k);
  if (toDst) {
    // Handed straight to the destination (no position to route on, or it was
    // a neighbor): its link ack is the receipt. For our own message it must
    // prove itself like an end-to-end ack, or the copy stays in the store.
    if (k.type == static_cast<uint8_t>(PType::Data) && k.src == cfg_.nodeId) {
      const bool hasMac = p.payload.size() >= 5 + kAckMacSize;
      int proof = receiptProof(dst, k.mid, hasMac ? p.payload.data() + 5 : nullptr);
      if (proof < 0) {
        ++stats_.ackForged;
        return;
      }
      if (se != store_.end()) store_.erase(se);
      reportDelivered(k, dst, static_cast<uint8_t>(proof));
      return;
    }
    if (se != store_.end()) store_.erase(se);
    seen_[k].acked = true;
  } else if (se != store_.end()) {
    se->second.copies -= given;
    if (se->second.copies < 1) store_.erase(se);
  }
}

void Router::onAck(const Packet& p, uint64_t now) {
  Key dkey{static_cast<uint8_t>(PType::Data), p.dst, p.msgId};
  Key akey = keyOf(p);
  if (p.dst == cfg_.nodeId) {
    // Our message's receipt: checked before anything changes, so a forged ack
    // neither reports delivery nor stops our own retries (DESIGN §9.1.2).
    int proof = receiptProof(p.src, p.msgId, p.payload.size() >= kAckMacSize ? p.payload.data() : nullptr);
    if (proof < 0) {
      ++stats_.ackForged;
      return;
    }
    seen_[dkey].t = now;
    implicitAck(dkey);
    reportDelivered(dkey, p.src, static_cast<uint8_t>(proof));
    Seen& as = seen_[akey];
    as.t = now;
    if (now - as.lackT > 5000) {
      as.lackT = now;
      sendLinkAck(akey, p.prevHop, now);
    }
    return;
  }
  // Relays hold no key to check the MAC: they purge their copies on any ack.
  Seen& ds = seen_[dkey];
  ds.acked = true;
  ds.t = now;
  implicitAck(dkey);
  auto s = seen_.find(akey);
  if (s != seen_.end()) {
    overheard(akey, p, now);
    return;
  }
  seen_[akey].t = now;
  // ack's rssi is not tracked separately: treat as a solid link
  scheduleForward(p, cfg_.phy.sensitivityDbm + 10, now);
}

void Router::onData(const Packet& p, float rssi, uint64_t now) {
  if (p.dst == kBroadcast && p.mode == Mode::ScopedFlood) {
    onChannelData(p, now);
    return;
  }
  Key k = keyOf(p);
  if (p.dst == cfg_.nodeId) {
    std::vector<uint8_t> plain;
    const uint8_t* key = nullptr;   // the receipts' MAC key; none for plaintext
    if (p.encrypted ? !openData(p, plain, &key) : cfg_.requireEncryption) {
      ++stats_.rxAuthFail;   // no seen_ entry: a forgery must not block the real frame
      return;
    }
    Seen& s = seen_[k];
    s.t = now;
    if (!s.delivered) {
      s.delivered = true;
      ++stats_.delivered;
      app_.onMessage(p.src, p.msgId, p.encrypted ? plain : p.payload);
    }
    if (p.mode == Mode::Unicast) sendLinkAck(k, p.prevHop, now, key);
    if (now - s.ackSentT > 10000 || s.ackSentT == 0) {
      s.ackSentT = now;
      Packet a;
      a.type = PType::Ack;
      a.src = cfg_.nodeId;
      a.dst = p.src;
      a.msgId = p.msgId;
      a.hopsLeft = cfg_.hopLimit;
      if (key) {   // revision 2 receipt MAC; older nodes ignore the payload
        a.payload.resize(kAckMacSize);
        ackMac(key, cfg_.nodeId, p.src, p.msgId, a.payload.data());
      }
      if (p.hasSrcPos) {
        a.hasDstPos = true;
        a.dstPos = p.srcPos;
        a.dstAge = p.srcAge;
      }
      fresherTarget(a, now);
      seen_[keyOf(a)].t = now;
      auto srcNb = nb_.find(p.src);
      bool direct = srcNb != nb_.end() && now - srcNb->second.heardMs < kNbFreshMs;
      if (a.hasDstPos && havePos_)
        geoSend(a, now, 2);
      else if (direct)
        unicast(a, shortId(p.src), 1, now);   // no position on one side: the sender is a neighbor, hand it over
      else if (p.mode != Mode::Unicast)
        sendLinkAck(k, p.prevHop, now, key);   // no way to route an ack: at least stop the last hop
    }
    return;
  }
  auto s = seen_.find(k);
  if (s != seen_.end() && s->second.acked) {
    if (p.mode == Mode::Unicast && p.nextHop == me16()) sendLinkAck(k, p.prevHop, now);
    return;
  }
  if (p.mode == Mode::Unicast) {
    if (p.nextHop != me16()) return;
    sendLinkAck(k, p.prevHop, now);
    if (store_.count(k) || awaiting_.count(k)) return;
    seen_[k].t = now;
    Packet g = p;
    if (havePos_ && fresherTarget(g, now)) {
      geoSend(g, now);
    } else if (havePos_ && g.hasDstPos) {
      geoSend(g, now);
    } else {
      storeMsg(g, true, 1 << p.copiesLog2, now);
    }
    return;
  }
  if (s != seen_.end()) {
    overheard(k, p, now);
    return;
  }
  seen_[k].t = now;
  Packet g = p;
  fresherTarget(g, now);
  scheduleForward(g, rssi, now);
}

// ---------------------------------------------------------- group channels --

uint32_t Router::addGroupChannel(const uint8_t key[32]) {
  uint32_t id = groupChannelId(key);
  for (auto& c : chans_)
    if (c.id == id) return id;
  if (chans_.size() >= kMaxGroupChannels) return 0;
  GroupChan c{id, {}};
  std::memcpy(c.key.data(), key, 32);
  chans_.push_back(c);
  return id;
}

bool Router::removeGroupChannel(uint32_t chanId) {
  for (auto it = chans_.begin(); it != chans_.end(); ++it) {
    if (it->id != chanId) continue;
    wipe(it->key.data(), it->key.size());
    chans_.erase(it);
    return true;
  }
  return false;
}

bool Router::hasGroupChannel(uint32_t chanId) const {
  for (auto& c : chans_)
    if (c.id == chanId) return true;
  return false;
}

uint32_t Router::sendChannel(uint32_t chanId, const std::vector<uint8_t>& payload, uint64_t now) {
  const GroupChan* ch = nullptr;
  for (auto& c : chans_)
    if (c.id == chanId) ch = &c;
  if (!ch || payload.size() > kChannelPayloadMax) return 0;
  Packet p;
  p.type = PType::Data;
  p.mode = Mode::ScopedFlood;
  p.src = cfg_.nodeId;
  p.dst = kBroadcast;
  p.msgId = takeMsgId();
  if (!p.msgId) return 0;
  p.hopsLeft = cfg_.channelHops;
  p.prevHop = me16();
  p.payload = payload;
  if (havePos_) {
    p.hasSrcPos = true;
    p.srcPos = pos_;
    p.srcAge = 0;
  }
  if (!aeadSeal(p, ch->key.data())) return 0;
  seen_[keyOf(p)].t = now;
  auto item = enqueue(p, true, now);
  if (cfg_.channelHops > 0) chanOwn_[p.msgId] = ChanOwn{p, item, 0, 0, false, now};
  return p.msgId;
}

// Our channel frames (DESIGN §9.3): a neighbor relaying one is the only sign
// it went out. Without that, re-send it (same msg_id, so receivers drop the
// copy) up to kChanResendMax times, while some neighbor is around to hear it.
void Router::chanResendTick(uint64_t now) {
  constexpr uint8_t kChanResendMax = 2;
  constexpr uint64_t kChanResendBaseMs = 4000;
  for (auto it = chanOwn_.begin(); it != chanOwn_.end();) {
    ChanOwn& o = it->second;
    if (o.echoed || now - o.created > 60000) {
      it = chanOwn_.erase(it);
      continue;
    }
    if (o.item && o.item->sent && !o.sentAt) o.sentAt = now;   // the radio took it: start the clock
    if (o.item && (o.item->cancelled || o.item->sent) && o.sentAt && o.resends < kChanResendMax &&
        now >= o.sentAt + (kChanResendBaseMs << o.resends) && neighborCount(now) > 0) {
      ++o.resends;
      o.sentAt = 0;
      o.item = enqueue(o.pkt, true, now);
      o.item->readyAt = now + rng_.range(0, kJitterMs * 4);
    } else if (o.resends >= kChanResendMax && o.item && o.item->sent) {
      it = chanOwn_.erase(it);
      continue;
    }
    ++it;
  }
}

// A channel frame (DESIGN §9.3): deliver it if one of our channel keys opens
// it, and relay it once either way (relays need no key), unless enough copies
// were heard first.
void Router::onChannelData(const Packet& p, uint64_t now) {
  if (!p.encrypted) return;   // plaintext broadcasts are not a thing
  if (p.src == cfg_.nodeId) {   // a neighbor relayed ours: it got out
    auto own = chanOwn_.find(p.msgId);
    if (own != chanOwn_.end()) own->second.echoed = true;
    return;
  }
  Key k = keyOf(p);
  if (seen_.count(k)) {
    auto f = chanFlood_.find(k);
    if (f != chanFlood_.end() && f->second.item && !f->second.item->sent && ++f->second.dups >= kSosDupCancel)
      f->second.item->cancelled = true;
    return;
  }
  seen_[k].t = now;
  std::vector<uint8_t> plain;
  for (auto& c : chans_) {
    if (!aeadOpen(p, c.key.data(), plain)) continue;
    ++stats_.delivered;
    app_.onChannelMessage(c.id, p.src, p.msgId, plain);
    break;
  }
  if (p.hopsLeft == 0) return;
  if (!chanRelayAllowed(p.src, now)) {
    ++stats_.relayLimited;
    return;
  }
  Packet g = p;
  g.hopsLeft = p.hopsLeft - 1;
  g.prevHop = me16();
  g.nextHop = 0;
  auto item = enqueue(g, false, now);
  uint32_t unit = airtimeMs(cfg_.phy, encodedSize(g));
  item->readyAt = now + rng_.range(0, 2 * unit + kJitterMs);
  chanFlood_[k] = ChanFlood{item, 0, now};
  ++stats_.forwarded;
  // relays are rare; drop bookkeeping for floods long gone
  for (auto it = chanFlood_.begin(); it != chanFlood_.end();)
    it = now - it->second.t > 60000 ? chanFlood_.erase(it) : std::next(it);
}

void Router::announceIdent(uint64_t now) {
  if (!haveSigKey_) return;
  uint64_t at = now + rng_.range(100, 1000);
  if (identSent_) at = std::max(at, lastIdentT_ + kIdentReplyGapMs);
  if (!identReplyAt_ || at < identReplyAt_) identReplyAt_ = at;
  // One frame, no acknowledgement, and a neighbor may be transmitting at that
  // moment (half duplex), so say it once more.
  identRepeatAt_ = at + kIdentRepeatMs + rng_.range(0, kIdentRepeatJitterMs);
}

// ----------------------------------------------------------------- beacons --

void Router::beaconTick(uint64_t now) {
  if (now > utilT_) util_ = double(heardAirMs_ - heardMark_) / double(now - utilT_);
  heardMark_ = heardAirMs_;
  utilT_ = now;
  {
    // A node with no position (no GPS fix, none set) still beacons, so its
    // neighbors hear it and direct messages reach it; it just never moves. A
    // position that appears after a position-less beacon counts as a move.
    double scale = std::max(1.0, util_ / cfg_.utilTarget);
    uint64_t el = now - lastBeaconT_;
    double moved = !beaconed_                                     ? 1e9
                   : !havePos_                                    ? 0
                   : !lastBeaconPos_.valid                        ? 1e9
                                                                  : distanceM(pos_, lastBeaconPos_);
    if (!beaconed_ || (el >= cfg_.beaconMinMs * scale &&
                       (moved >= cfg_.beaconMoveM || el >= cfg_.beaconMaxMs * scale))) {
      bool boot = !beaconed_;
      bool arm = boot ? neighborCount(now) == 0 : moved >= cfg_.beaconMoveM;
      sendBeacon(now);
      if (arm) armSeek(now, boot);
    } else if (!seekAt_ && holding() && neighborCount(now) == 0 && seekTokens_ > 0 &&
               el >= cfg_.beaconMinMs * scale) {
      armSeek(now, false);   // a message waits and nobody is known to be around
    }
  }
  retryStore(now);
}

// Recovery from a lost beacon exchange (DESIGN §6.2): a beacon that nothing
// answered is retried with back-off, asking anyone in range to answer.
void Router::armSeek(uint64_t now, bool boot) {
  seekAt_ = now + kSeekBaseMs + rng_.range(0, kSeekBaseMs / 4);
  seekTries_ = 0;
  seekBoot_ = boot;
  seekHeard_ = false;
  seekPos_ = pos_;
}

void Router::seekTick(uint64_t now) {
  if (seekTokens_ >= kSeekTokens) {
    seekRefillT_ = now;
  } else if (now - seekRefillT_ >= kSeekRefillMs) {
    ++seekTokens_;
    seekRefillT_ = now;
  }
  bool gapOk = !beaconed_ || now - lastBeaconT_ >= kBeaconReplyMinMs;
  if (identProbeAt_ && now >= identProbeAt_) {
    auto nb = nb_.find(identProbeId_);
    if ((nb != nb_.end() && now - nb->second.heardMs < kNbFreshMs) || !holding() || seekTokens_ == 0) {
      identProbeAt_ = 0;
    } else if (gapOk) {
      identProbeAt_ = 0;
      --seekTokens_;
      sendBeacon(now, shortId(identProbeId_));
      gapOk = false;
    }
  }
  if (!seekAt_ || now < seekAt_) return;
  if (seekHeard_ || (!seekBoot_ && !holding()) || seekTokens_ == 0) {
    seekAt_ = 0;
    return;
  }
  // still walking: the next 250 m beacon is the retry, so spend nothing yet
  if (havePos_ && seekPos_.valid && distanceM(pos_, seekPos_) > kSeekStillM) {
    seekPos_ = pos_;
    seekAt_ = now + kSeekBaseMs;
    return;
  }
  if (!gapOk || util_ > cfg_.utilTarget) {
    seekAt_ = now + 5000;
    return;
  }
  --seekTokens_;
  sendBeacon(now, 0, true);
  if (++seekTries_ >= kSeekRetries) {
    seekAt_ = 0;
  } else {
    uint64_t gap = kSeekBaseMs << seekTries_;
    seekAt_ = now + gap + rng_.range(0, static_cast<uint32_t>(gap / 4));
  }
}

// Covers the fields a forger would change; hop-by-hop header bytes do not apply
// to a beacon, which is never forwarded.
void Router::macBeacon(const Packet& p, size_t bodyLen, uint8_t out[kBeaconMacSize]) const {
  std::vector<uint8_t> msg;
  put32(msg, p.src);
  put32(msg, p.msgId);
  msg.push_back(static_cast<uint8_t>(p.nextHop));
  msg.push_back(static_cast<uint8_t>(p.nextHop >> 8));
  uint8_t pos[kPosSize];
  packPos(p.fwdPos, pos);
  msg.insert(msg.end(), pos, pos + kPosSize);
  msg.insert(msg.end(), p.payload.begin(), p.payload.begin() + static_cast<std::ptrdiff_t>(bodyLen));
  beaconMac(chanKey_.data(), msg.data(), msg.size(), out);
}

// Strips a beacon's MAC and checks it if we hold the channel key. A node with
// another key (or none) is still a usable relay, so a bad or missing MAC only
// costs the beacon when requireBeaconMac is set. False = drop it.
bool Router::checkBeaconMac(Packet& p) {
  bool required = cfg_.requireBeaconMac && haveChanKey_;
  bool tagged = !p.payload.empty() && (p.payload[0] & kBeaconMac) &&
                p.payload.size() >= kBeaconFixed + kBeaconMacSize;
  if (!tagged) {
    if (required) ++stats_.beaconMacBad;
    return !required;
  }
  size_t body = p.payload.size() - kBeaconMacSize;
  bool ok = true;
  if (haveChanKey_) {
    uint8_t mac[kBeaconMacSize], diff = 0;
    macBeacon(p, body, mac);
    for (size_t i = 0; i < sizeof mac; ++i) diff |= mac[i] ^ p.payload[body + i];
    ok = diff == 0;
    if (!ok) ++stats_.beaconMacBad;
  }
  p.payload.resize(body);
  return ok || !required;
}

void Router::sendBeacon(uint64_t now, uint16_t to, bool seek) {
  Packet b;
  b.type = PType::Beacon;
  b.mode = Mode::Unicast;   // 1-hop, never forwarded
  b.src = cfg_.nodeId;
  b.dst = kBroadcast;
  b.msgId = rng_.next();
  b.hopsLeft = 0;
  b.prevHop = me16();
  b.nextHop = to;           // non-zero: that neighbor should answer with its beacon
  b.hasFwdPos = havePos_;   // a node with no position beacons without one
  if (havePos_) b.fwdPos = pos_;
  auto& pl = b.payload;
  pl.push_back((havePos_ ? kBeaconHasGps : 0) | (sos_.empty() ? 0 : kBeaconSos) | (seek ? kBeaconSeek : 0));
  uint16_t vel = packVelocity(now - velT_ <= kVelStaleMs ? velSpeed_ : Velocity{});
  pl.push_back(static_cast<uint8_t>(vel));
  pl.push_back(static_cast<uint8_t>(vel >> 8));
  pl.push_back(static_cast<uint8_t>(clampd(util_, 0, 1) * 255));
  pl.push_back(static_cast<uint8_t>(std::min<size_t>(store_.size() + sos_.size(), 255)));
  uint8_t bloom[8] = {0};
  for (auto& [k, e] : store_) bloomAdd(bloom, k.src, k.mid);
  for (auto& [src, e] : sos_) bloomAdd(bloom, src, e.pkt.msgId);
  pl.insert(pl.end(), bloom, bloom + 8);
  std::vector<std::pair<uint32_t, LocEntry>> fresh;
  for (auto& [id, l] : loc_)
    if (now - l.obsMs < 30 * 60 * 1000) fresh.push_back({id, l});
  for (size_t i = 0; i < kGossipEntries && !fresh.empty(); ++i) {
    size_t j = rng_.range(0, static_cast<uint32_t>(fresh.size()));
    put32(pl, fresh[j].first);
    uint8_t pp[kPosSize];
    packPos(fresh[j].second.pos, pp);
    pl.insert(pl.end(), pp, pp + kPosSize);
    pl.push_back(ageEncode(static_cast<uint32_t>((now - fresh[j].second.obsMs) / 1000)));
    fresh.erase(fresh.begin() + j);
  }
  Telemetry tel;
  if (ownTelemetry(now, tel)) {
    pl[0] |= kBeaconTelemetry;
    putTelemetry(pl, tel);
  }
  if (haveChanKey_) {
    pl[0] |= kBeaconMac;
    uint8_t mac[kBeaconMacSize];
    macBeacon(b, pl.size(), mac);
    pl.insert(pl.end(), mac, mac + sizeof mac);
  }
  enqueue(b, true, now);
  lastBeaconT_ = now;
  {   // our beacon's airtime, the answer jitter, then the last answer's airtime
    const uint32_t unit = airtimeMs(cfg_.phy, kMaxBeaconBytes);
    const uint64_t window =
        seek ? std::min<uint64_t>(kSeekAnswerMaxMs, 2ull * unit * (neighborCount(now) + 2)) + 200 : kBeaconAnswerMaxMs;
    beaconAnswersEnd_ = now + 2ull * unit + window + kJitterMs;
    // and a neighbor lacking our key asks for our IDENT 0.5-5 s after it (wantIdent)
    beaconAnswersEnd_ = std::max<uint64_t>(beaconAnswersEnd_,
                                           now + unit + kIdentAskMaxMs + airtimeMs(cfg_.phy, kIdentBytes) + kJitterMs);
  }
  lastBeaconPos_ = pos_;
  beaconed_ = true;
}

// --------------------------------------------------------------------- SOS --

bool Router::startSos(const std::string& text, uint8_t battery, uint8_t accuracy, uint64_t now) {
  if (sosEver_ && now - sosLastTx_ < cfg_.sosMinGapMs) return false;
  sosText_ = text.substr(0, kSosTextMax);
  sosBattery_ = battery;
  sosAccuracy_ = accuracy;
  if (!sosOn_) sosEcho_ = false;
  sosOn_ = true;
  sendSosNow(now);
  return true;
}

void Router::stopSos() {
  sosOn_ = false;
  sosResendAt_ = 0;
  if (sosOwnTx_) sosOwnTx_->cancelled = true;
  sosOwnTx_.reset();
}

void Router::stopSos(uint64_t now) {
  const bool wasOn = sosOn_;
  stopSos();
  if (!wasOn) return;
  sos_.erase(cfg_.nodeId);   // no more offers of it to neighbors met later
  if (!haveSigKey_) return;
  sendSosCancel(sosSeq_, now);
  sosCancelSeq_ = sosSeq_;
  sosCancelRepeatAt_ = now + kSosCancelRepeatMs + rng_.range(0, kSosAckRepeatJitterMs);   // one repeat
}

void Router::sendSosCancel(uint16_t seq, uint64_t now) {
  Packet c;
  c.type = PType::SosCancel;
  c.prio = kPrioSos;
  c.mode = Mode::ScopedFlood;
  c.src = cfg_.nodeId;
  c.dst = kBroadcast;
  c.msgId = rng_.next() | 1;
  c.hopsLeft = cfg_.hopLimit;
  c.prevHop = me16();
  c.payload = {static_cast<uint8_t>(seq & 0xFF), static_cast<uint8_t>(seq >> 8)};
  uint8_t sig[kSigSize];
  sosCancelSign(sigSeed_.data(), cfg_.nodeId, seq, sig);
  c.payload.insert(c.payload.end(), sig, sig + kSigSize);
  seen_[keyOf(c)].t = now;
  enqueue(c, true, now);
}

void Router::onSosCancel(const Packet& p, uint64_t now) {
  if (p.payload.size() != 2 + kSigSize || p.encrypted || p.src == cfg_.nodeId) return;
  Key k = keyOf(p);
  if (seen_.count(k)) return;
  seen_[k].t = now;
  const uint16_t seq = static_cast<uint16_t>(p.payload[0] | (p.payload[1] << 8));
  bool verified = false;
  auto pr = peers_.find(p.src);
  if (pr != peers_.end() && pr->second.hasEdPub)
    verified = sosCancelCheck(pr->second.edPub.data(), p.src, seq, p.payload.data() + 2);
  if (pr != peers_.end() && pr->second.hasEdPub && !verified) return;   // forged: drop it, do not relay
  if (verified) {
    auto it = sos_.find(p.src);
    if (it != sos_.end() && !seqNewer(it->second.seq, seq)) {
      if (it->second.flood) it->second.flood->cancelled = true;
      if (it->second.offer) it->second.offer->cancelled = true;
      sos_.erase(it);
    }
  }
  // Report each cancel once: the source sends it twice, under new msg IDs.
  auto known = sosCancelled_.find(p.src);
  const bool fresh = known == sosCancelled_.end() || seqNewer(seq, known->second);
  if (fresh && verified) {
    if (known == sosCancelled_.end() && sosCancelled_.size() >= cfg_.sosCapacity) sosCancelled_.erase(sosCancelled_.begin());
    sosCancelled_[p.src] = seq;
  }
  if (fresh) app_.onSosCancelled(p.src, seq, verified);
  if (p.hopsLeft == 0) return;
  Packet g = p;
  g.hopsLeft = p.hopsLeft - 1;
  g.prevHop = me16();
  TxPtr t = enqueue(g, false, now);
  t->readyAt = now + rng_.range(0, 2 * airtimeMs(cfg_.phy, encodedSize(g)) + kJitterMs);
}

void Router::sendSosNow(uint64_t now) {
  // An update supersedes a queued original or retry, even when CSMA kept it
  // waiting longer than the repeat interval. Never send the stale seq later.
  if (sosOwnTx_) sosOwnTx_->cancelled = true;
  Packet p;
  p.type = PType::Sos;
  p.prio = kPrioSos;
  p.mode = Mode::ScopedFlood;
  p.src = cfg_.nodeId;
  p.dst = kBroadcast;
  p.msgId = rng_.next() | 1;      // fresh per seq: the Bloom filter tells seqs apart
  p.hopsLeft = cfg_.hopLimit;
  p.prevHop = me16();
  if (havePos_) {
    p.hasSrcPos = true;
    p.srcPos = pos_;
    p.srcAge = 0;
  }
  ++sosSeq_;
  p.payload = {static_cast<uint8_t>(sosSeq_ & 0xFF), static_cast<uint8_t>(sosSeq_ >> 8), sosAccuracy_,
               sosBattery_};
  p.payload.insert(p.payload.end(), sosText_.begin(), sosText_.end());
  sosEver_ = true;
  sosLastTx_ = now;
  // our own SOS sits in the store too, so it is offered to new neighbors
  SosEntry& e = sos_[cfg_.nodeId];
  if (e.offer) e.offer->cancelled = true;
  auto offered = std::move(e.offered);
  e = SosEntry{p, sosSeq_, now, now, nullptr, 0, nullptr, std::move(offered)};
  sosOwnTx_ = enqueue(p, true, now);   // prio 2: jumps the queue, bypasses the fair-share budget
  ++stats_.sosTx;
  // until a neighbor is heard relaying one of our seqs, a lost frame (the only
  // neighbor was transmitting) would cost a whole sosRepeatMs: re-send early
  sosResends_ = 0;
  sosResendAt_ = 0;   // armed by the radio attempt, not enqueue time
}

// Early re-send of our current seq (DESIGN §8): only while no copy of any seq
// of ours has been heard back, only with a fresh neighbor that could relay it,
// and at most kSosResendMax times per seq, waiting twice as long each time.
void Router::sosResendTick(uint64_t now) {
  if (!sosResendAt_ || now < sosResendAt_) return;
  auto it = sos_.find(cfg_.nodeId);
  if (!sosOn_ || sosEcho_ || it == sos_.end() || sosResends_ >= kSosResendMax || neighborCount(now) == 0) {
    sosResendAt_ = 0;
    return;
  }
  Packet g = it->second.pkt;   // same seq and msg_id: holders take it as a duplicate
  g.hopsLeft = cfg_.hopLimit;
  g.prevHop = me16();
  g.nextHop = 0;
  sosOwnTx_ = enqueue(g, true, now);
  ++sosResends_;
  ++stats_.sosTx;
  sosResendAt_ = 0;   // the next echo window starts when this retry transmits
}

bool Router::hasSos(uint32_t src, uint16_t* seq) const {
  auto it = sos_.find(src);
  if (it == sos_.end()) return false;
  if (seq) *seq = it->second.seq;
  return true;
}

void Router::onSos(const Packet& p, uint64_t now) {
  if (p.payload.size() < kSosHeader || p.encrypted) return;
  uint16_t seq = static_cast<uint16_t>(p.payload[0] | (p.payload[1] << 8));
  if (p.src == cfg_.nodeId) {
    if (sosOn_ && seq == sosSeq_) sosEcho_ = true;   // a neighbor relayed or offered it
    return;
  }
  auto gone = sosCancelled_.find(p.src);
  if (gone != sosCancelled_.end() && !seqNewer(seq, gone->second)) return;   // a late copy of a cancelled SOS
  auto it = sos_.find(p.src);
  // Reception can occur after the TTL but before sosTick has removed the
  // entry. Expire it here too, so it cannot suppress a newly received SOS.
  if (it != sos_.end() && now - it->second.heardMs > cfg_.sosTtlMs) {
    if (it->second.flood) it->second.flood->cancelled = true;
    if (it->second.offer) it->second.offer->cancelled = true;
    sos_.erase(it);
    it = sos_.end();
  }
  if (it != sos_.end() && !seqNewer(seq, it->second.seq)) {
    SosEntry& e = it->second;
    if (seq == e.seq) {
      if (e.flood && !e.flood->sent && ++e.dups >= kSosDupCancel) e.flood->cancelled = true;
      // A duplicate only proves that its sender carries this SOS. Keep an
      // offer queued for a different partition/neighbor; otherwise a nearby
      // duplicate can suppress delivery across a moving carrier's new link.
      if (e.offer && !e.offer->sent &&
          (e.offer->pkt.nextHop == 0 || e.offer->pkt.nextHop == p.prevHop))
        e.offer->cancelled = true;
      if (p.prevHop) sosProbe_.erase(p.prevHop);   // its sender has it: no need to check
    } else {
      offerSos(0, nullptr, false, false, now);   // sender is behind: our newer seq goes out (rate-limited)
    }
    return;
  }
  if (it == sos_.end() && sos_.size() >= cfg_.sosCapacity) {
    auto oldest = std::min_element(sos_.begin(), sos_.end(), [](auto& a, auto& b) {
      return a.second.heardMs < b.second.heardMs;
    });
    sos_.erase(oldest);
  }
  bool fresh = it == sos_.end();
  SosEntry& e = sos_[p.src];
  if (e.flood) e.flood->cancelled = true;
  if (e.offer) e.offer->cancelled = true;
  // the first seq floods at once; superseding seqs (every 5 min) are stored
  // everywhere but re-flooded by relays at most every kSosRelayGapMs (sim: the
  // full-rate re-flood tripled SOS airtime without improving reach)
  bool relay = fresh || now - e.relayMs >= kSosRelayGapMs;
  uint64_t relayMs = relay ? now : e.relayMs;
  auto offered = std::move(e.offered);
  e = SosEntry{p, seq, now, relayMs, nullptr, 0, nullptr, std::move(offered)};
  ++stats_.sosHeard;
  if (p.hopsLeft > 0 && relay) {
    Packet g = p;
    g.hopsLeft = p.hopsLeft - 1;
    g.prevHop = me16();
    g.nextHop = 0;
    e.flood = enqueue(g, false, now);
    uint32_t unit = airtimeMs(cfg_.phy, encodedSize(g));
    e.flood->readyAt = now + rng_.range(0, 2 * unit + kJitterMs);
  }
  // An offer made us this partition's only holder, and our flood is one frame:
  // check each neighbor once, so one that lost it shows its filter (DESIGN §8).
  if (fresh && p.nextHop == me16()) {
    for (auto& [id, nb] : nb_)
      if (now - nb.heardMs < kNbFreshMs && shortId(id) != p.prevHop && id != p.src)
        probeSos(shortId(id), now + kSosRetryMs, kSosRetryMs / 4);
  }
  SosInfo info;
  info.src = p.src;
  info.seq = seq;
  info.pos = p.hasSrcPos ? p.srcPos : Position{};
  info.accuracy = p.payload[2];
  info.battery = p.payload[3];
  info.text.assign(p.payload.begin() + kSosHeader, p.payload.end());
  app_.onSos(info);
  if (cfg_.responder) ackSos(p.src, now);
}

bool Router::ackSos(uint32_t sosSrc, uint64_t now) {
  auto it = sos_.find(sosSrc);
  if (it == sos_.end() || sosSrc == cfg_.nodeId) return false;
  Packet a;
  a.type = PType::SosAck;
  a.prio = kPrioSos;
  a.mode = Mode::ScopedFlood;
  a.src = cfg_.nodeId;
  a.dst = sosSrc;
  a.msgId = rng_.next() | 1;
  a.hopsLeft = cfg_.hopLimit;
  a.prevHop = me16();
  a.payload = {static_cast<uint8_t>(it->second.seq & 0xFF), static_cast<uint8_t>(it->second.seq >> 8)};
  if (haveSigKey_ && identBody_.size() >= kKeySize) {
    // revision 2: signed, with our key, so the source can check it without
    // having heard our IDENT (DESIGN §9.1.2). 2 + 64 + 32 bytes: a 121-byte frame.
    uint8_t sig[kSigSize];
    sosAckSign(sigSeed_.data(), cfg_.nodeId, sosSrc, it->second.seq, sig);
    a.payload.insert(a.payload.end(), sig, sig + kSigSize);
    a.payload.insert(a.payload.end(), identBody_.begin(), identBody_.begin() + kKeySize);
  }
  seen_[keyOf(a)].t = now;
  enqueue(a, true, now);
  sosAckRepeat_[sosSrc] = {a, it->second.seq, now + kSosAckRepeatMs + rng_.range(0, kSosAckRepeatJitterMs),
                           kSosAckRepeats};
  return true;
}

void Router::sosAckRepeatTick(uint64_t now) {
  for (auto it = sosAckRepeat_.begin(); it != sosAckRepeat_.end();) {
    SosAckRepeat& r = it->second;
    auto held = sos_.find(it->first);
    if (held == sos_.end() || held->second.seq != r.seq) {   // expired, or a newer SOS needs its own ack
      it = sosAckRepeat_.erase(it);
      continue;
    }
    if (now < r.at) {
      ++it;
      continue;
    }
    enqueue(r.pkt, true, now);
    if (--r.left == 0) {
      it = sosAckRepeat_.erase(it);
      continue;
    }
    r.at = now + (kSosAckRepeatMs << (kSosAckRepeats - r.left)) + rng_.range(0, kSosAckRepeatJitterMs);
    ++it;
  }
}

void Router::onSosAck(const Packet& p, uint64_t now) {
  if (p.payload.size() < 2) return;
  Key k = keyOf(p);
  if (seen_.count(k)) return;
  if (p.dst == cfg_.nodeId) {
    const uint16_t seq = static_cast<uint16_t>(p.payload[0] | (p.payload[1] << 8));
    uint8_t proof = kProofNone;   // an older node's ack: shown, marked unverified
    if (p.payload.size() >= 2 + kSigSize + kKeySize) {
      const uint8_t* sig = p.payload.data() + 2;
      const uint8_t* pub = sig + kSigSize;
      bool known = false, ok = nodeIdOf(pub) == p.src;
      auto pr = peers_.find(p.src);
      if (ok && pr != peers_.end()) {
        // a node we hold a key for must sign with that key
        if (pr->second.hasEdPub) {
          ok = std::memcmp(pr->second.edPub.data(), pub, kKeySize) == 0;
        } else {
          uint8_t x[kKeySize];
          ed25519ToX25519(pub, x);
          ok = std::memcmp(pr->second.xPub.data(), x, kKeySize) == 0;
        }
        known = ok;
      }
      if (!ok || !sosAckCheck(pub, p.src, cfg_.nodeId, seq, sig)) {
        ++stats_.sosAckForged;   // no seen_ entry: a forgery must not block the real ack
        return;
      }
      proof = known ? kProofFull : kProofPartial;
    }
    seen_[k].t = now;
    app_.onSosAck(p.src, seq, proof);
    return;
  }
  seen_[k].t = now;
  if (p.hopsLeft == 0) return;
  Packet g = p;
  g.hopsLeft = p.hopsLeft - 1;
  g.prevHop = me16();
  TxPtr t = enqueue(g, false, now);
  t->readyAt = now + rng_.range(0, 2 * airtimeMs(cfg_.phy, encodedSize(g)) + kJitterMs);
}

double Router::rxMarginDb() const {
  // LoRa demodulates down to about -2.5 dB per SF step below 0 dB SNR at SF4
  // (SF7 -7.5, SF9 -12.5, SF12 -20); without an SNR, RSSI over the sensitivity
  if (rxSnrQ_ != diag::kSnrUnknown) return rxSnrQ_ / 4.0 + 2.5 * (cfg_.phy.sf - 4);
  return rxDbm_ - cfg_.phy.sensitivityDbm;
}

// Offer every SOS we hold that `bloom` (a neighbor's beacon filter) lacks.
// known = false: a new neighbor, offered at most every kSosReofferMs. known =
// true: one heard within kNbFreshMs that carries no SOS, so an earlier offer
// was lost or it never got one: re-offered after sosRetryGap (and not within
// kSosRetryMs of hearing the seq, while the flood may still reach it), or
// sooner on a weak or improved link (kSosQuickMax quick re-checks). probe:
// each offer, or offer held back, schedules a beacon with next_hop = it so that
// its Bloom filter comes back without waiting up to 15 min for its next beacon.
// Returns false if it lacks nothing we hold.
// nbId = 0 / bloom = null: offer to whoever is listening (a neighbor is behind).
bool Router::offerSos(uint32_t nbId, const uint8_t* bloom, bool known, bool probe, uint64_t now) {
  uint16_t nb16 = shortId(nbId);
  bool lacks = false;
  // A beacon decoded just above the floor most likely rode a lucky fade, and
  // the offer back over the same link is likely lost (DESIGN §8). It still
  // goes out, but the neighbor is re-checked after 15 s instead of 60 s, when
  // a walking carrier is likely in better range. And a beacon that still
  // lacks the seq is proof the last offer was lost: when it is clearly
  // stronger than the beacon that offer was made on, offer again at once.
  // Both are quick re-checks, at most kSosQuickMax per neighbor, so a link
  // that stays at the edge isn't hammered.
  const int margin = nbId && inRx_ ? static_cast<int>(std::lround(std::clamp(rxMarginDb(), -100.0, 100.0))) : 127;
  auto weakAt = [](const SosEntry::Offered& o) { return o.marginDb < kSosWeakMarginDb; };
  auto gapOf = [&](const SosEntry::Offered& o) {
    return weakAt(o) && o.quick < kSosQuickMax ? kSosRetryWeakMs : sosRetryGap(o.tries);
  };
  for (auto& [src, e] : sos_) {
    if (src == nbId) continue;                                   // its own SOS
    auto o = e.offered.find(nb16);
    if (bloom && bloomHas(bloom, src, e.pkt.msgId)) {           // already carries this seq
      if (o != e.offered.end()) o->second.tries = 0;
      continue;
    }
    lacks = true;
    uint8_t tries = 0, quick = 0;
    uint64_t readyAt = now;
    uint64_t jitter = kSosRetryMs / 4;
    const bool pendingHere = e.offer && !e.offer->sent && !e.offer->cancelled && e.offer->pkt.nextHop == nb16;
    bool quickGap = false;
    if (o != e.offered.end()) {
      const SosEntry::Offered& prev = o->second;
      const bool better = known && !pendingHere && margin != 127 && prev.marginDb != 127 &&
                          margin >= prev.marginDb + kSosBetterDb && prev.quick < kSosQuickMax;
      quickGap = known && prev.quick < kSosQuickMax && (better || weakAt(prev));
      const uint64_t gap = better ? kSosRetryBetterMs : gapOf(prev);
      readyAt = prev.t + (known ? gap : kSosReofferMs);
      if (better && e.offer && e.offer->sent && e.offer->pkt.nextHop == nb16)   // a beacon that
        readyAt = std::max(readyAt, e.offer->sentAt + kSosRetryBetterMs);       // crossed it proves nothing
      jitter = gap / 4;
      quick = prev.quick;
      if (quickGap) {   // a quick re-check is not one of the kSosRetryMax re-offers
        ++quick;
        tries = prev.tries;
      } else if (known) {
        tries = static_cast<uint8_t>(std::min<int>(prev.tries + 1, 255));
      }
    }
    // our own flood may still reach it; not for a quick re-check, where the
    // neighbor's beacon showed it didn't (and at worst it drops a duplicate)
    if (known && !quickGap) readyAt = std::max(readyAt, e.heardMs + kSosRetryMs);
    if (now < readyAt) {
      // held back: make sure its Bloom filter comes back once we may offer
      if (probe && known && tries <= kSosRetryMax) probeSos(nb16, readyAt, jitter);
      continue;
    }
    if (e.offer && !e.offer->sent && !e.offer->cancelled && e.offer->pkt.nextHop != nb16) {
      // Another neighbor owns the queued offer. Do not evict this neighbor's
      // offer history until we can actually enqueue its frame.
      if (probe) probeSos(nb16, now + kSosRetryMs, kSosRetryMs / 4);
      continue;
    }
    if (e.offered.size() >= kOfferedCapacity && o == e.offered.end()) {
      auto oldest = std::min_element(e.offered.begin(), e.offered.end(),
                                     [](auto& a, auto& b) { return a.second.t < b.second.t; });
      e.offered.erase(oldest);
    }
    const SosEntry::Offered rec{now, tries, static_cast<int8_t>(std::min(margin, 127)), quick};
    const uint64_t next = gapOf(rec);
    // Do not record an offer for this neighbor when the queued frame targets
    // someone else: it has not actually been offered to this recipient.
    if (e.offer && !e.offer->sent && !e.offer->cancelled) {
      if (e.offer->pkt.nextHop == nb16) {
        e.offered[nb16] = rec;
        if (probe && tries < kSosRetryMax) probeSos(nb16, now + next, next / 4);
      } else if (probe) {
        probeSos(nb16, now + kSosRetryMs, kSosRetryMs / 4);
      }
      continue;
    }
    e.offered[nb16] = rec;
    if (probe && tries < kSosRetryMax) probeSos(nb16, now + next, next / 4);
    // an offer starts a fresh scoped flood in the neighbor's partition; nodes
    // that already hold this seq drop it, so it only spreads where it is new
    Packet g = e.pkt;
    g.hopsLeft = cfg_.hopLimit;
    g.prevHop = me16();
    g.nextHop = nb16;
    // jittered: when several holders meet the same newcomer, one offer suffices
    e.offer = enqueue(g, false, now);
    e.offer->readyAt = now + rng_.range(0, 2 * airtimeMs(cfg_.phy, encodedSize(g)) + kJitterMs);
    // Likewise answers to a DATA or ACK we send before the offer goes out
    // (serviceMac): a DM's destination we hear may sit next to a neighbor we
    // can't, and its ACK would collide with the offer there.
    e.offer->waitAnswers = true;
    // An offer usually follows a neighbor's answer to our beacon, and other
    // neighbors may still be answering it, some out of our hearing (hidden
    // terminals): an offer sent then collides with their answers at the very
    // node it is for. Wait until the answers are done (DESIGN §8).
    if (beaconed_ && beaconAnswersEnd_ > e.offer->readyAt) e.offer->readyAt = beaconAnswersEnd_ + rng_.range(0, kJitterMs);
    ++stats_.sosTx;
  }
  return lacks;
}

// Schedules a beacon with next_hop = nb16 at `at` plus up to `jitterMs`, unless
// one is already due by then.
void Router::probeSos(uint16_t nb16, uint64_t at, uint64_t jitterMs) {
  auto it = sosProbe_.find(nb16);
  if (it != sosProbe_.end() ? it->second >= at : sosProbe_.size() >= kSosProbeCapacity) return;
  sosProbe_[nb16] = at + rng_.range(0, static_cast<uint32_t>(jitterMs));
}

void Router::sosTick(uint64_t now) {
  if (sosOn_ && now - sosLastTx_ >= cfg_.sosRepeatMs) sendSosNow(now);
  sosResendTick(now);
  sosAckRepeatTick(now);
  if (sosCancelRepeatAt_ && now >= sosCancelRepeatAt_) {
    sosCancelRepeatAt_ = 0;
    if (!sosOn_ && haveSigKey_) sendSosCancel(sosCancelSeq_, now);
  }
  if (sos_.empty()) sosProbe_.clear();
  // one probe per beacon gap; the others wait their turn
  for (auto it = sosProbe_.begin(); it != sosProbe_.end(); ++it) {
    if (now < it->second) continue;
    if (!beaconed_ || now - lastBeaconT_ >= kBeaconReplyMinMs) {
      uint16_t to = it->first;
      sosProbe_.erase(it);
      sendBeacon(now, to);
    }
    break;
  }
  for (auto it = sos_.begin(); it != sos_.end();) {
    bool own = it->first == cfg_.nodeId && sosOn_;
    if (!own && now - it->second.heardMs > cfg_.sosTtlMs) {
      if (it->second.flood) it->second.flood->cancelled = true;
      if (it->second.offer) it->second.offer->cancelled = true;
      it = sos_.erase(it);
    } else {
      ++it;
    }
  }
}

// ------------------------------------------------------------------- IDENT --

bool Router::requestIdent(uint32_t id, uint64_t now) {
  if (!haveSigKey_ || id == cfg_.nodeId || id == kBroadcast) return false;
  askIdent(id, now);
  return true;
}

bool Router::identAskedWithin(uint32_t id, uint64_t now, uint64_t withinMs) const {
  auto a = identAsked_.find(id);
  return a != identAsked_.end() && now - a->second < withinMs;
}

bool Router::peerEdPub(uint32_t id, uint8_t out[32]) const {
  auto it = peers_.find(id);
  if (it == peers_.end() || !it->second.hasEdPub) return false;
  std::memcpy(out, it->second.edPub.data(), 32);
  return true;
}

void Router::askIdent(uint32_t id, uint64_t now) {
  if (identAsked_.size() >= kIdentAskedCapacity && !identAsked_.count(id)) {
    auto oldest = std::min_element(identAsked_.begin(), identAsked_.end(),
                                   [](auto& a, auto& b) { return a.second < b.second; });
    identAsked_.erase(oldest);
  }
  identAsked_[id] = now;
  sendIdent(id, now);
}

// A neighbor we hold no key for: ask for its IDENT after a short jitter. If
// its broadcast (answering someone else) arrives first, the ask is dropped.
void Router::wantIdent(uint32_t id, uint64_t now) {
  if (!haveSigKey_ || peers_.count(id) || identWant_.count(id)) return;
  if (identWant_.size() >= kIdentWantCapacity) return;
  auto a = identAsked_.find(id);
  if (a != identAsked_.end() && now - a->second < kIdentAskGapMs) return;
  identWant_[id] = now + rng_.range(500, kIdentAskMaxMs);
}

// dst = broadcast announces us; dst = a node asks it for its IDENT (and
// announces us to everyone in range, since the body is the same).
void Router::sendIdent(uint32_t dst, uint64_t now) {
  Packet p;
  p.type = PType::Ident;
  p.mode = Mode::Unicast;   // 1-hop, never forwarded
  p.src = cfg_.nodeId;
  p.dst = dst;
  p.msgId = rng_.next() | 1;
  p.hopsLeft = 0;
  p.prevHop = me16();
  p.nextHop = dst == kBroadcast ? 0 : shortId(dst);
  p.payload = identBody_;
  enqueue(p, true, now);
  lastIdentT_ = now;
  identSent_ = true;
  ++stats_.identTx;
}

void Router::onIdent(const Packet& p, uint64_t now) {
  if (p.src == cfg_.nodeId) return;
  uint8_t edPub[32];
  std::string name;
  if (p.encrypted || !identCheck(p.payload, p.src, edPub, name)) {
    ++stats_.identBad;   // forged signature or a key that does not hash to src
    return;
  }
  ++stats_.identRx;
  if (p.dst == cfg_.nodeId && haveSigKey_ && !identReplyAt_) {
    // answer with a broadcast: every neighbor that lacks our key learns it too
    uint64_t at = now + rng_.range(100, kIdentReplyMaxMs);
    if (identSent_) at = std::max(at, lastIdentT_ + kIdentReplyGapMs);
    identReplyAt_ = at;
  }
  uint8_t x[32];
  ed25519ToX25519(edPub, x);
  auto it = peers_.find(p.src);
  if (it == peers_.end()) {
    if (storePeer(p.src, x, false, now)) {   // trust on first use
      Peer& fresh = peers_[p.src];
      fresh.name = name;
      std::memcpy(fresh.edPub.data(), edPub, 32);
      fresh.hasEdPub = true;
      app_.onPeerIdent(p.src, name, true);
    }
  } else if (std::memcmp(it->second.xPub.data(), x, 32) != 0) {
    ++stats_.keyChanges;   // keep the key we have; the host decides
    app_.onKeyChange(p.src, edPub, name);
  } else {
    std::memcpy(it->second.edPub.data(), edPub, 32);   // matches the key we hold
    it->second.hasEdPub = true;
    if (it->second.name != name) {
      it->second.name = name;   // signed by the key we already trust
      app_.onPeerIdent(p.src, name, false);
    }
  }
  // IDENT is one hop, so its sender is in range; a message waits and its beacon
  // never got through: ask for that beacon instead of waiting for its next one.
  auto nb = nb_.find(p.src);
  if (holding() && !identProbeAt_ && (nb == nb_.end() || now - nb->second.heardMs >= kNbFreshMs)) {
    identProbeId_ = p.src;
    identProbeAt_ = now + rng_.range(500, 3000);
  }
}

void Router::identTick(uint64_t now) {
  if (!haveSigKey_) return;
  for (auto it = identWant_.begin(); it != identWant_.end();) {
    if (it->second > now) {
      ++it;
      continue;
    }
    uint32_t id = it->first;
    it = identWant_.erase(it);
    if (!peers_.count(id)) askIdent(id, now);
  }
  if (identRepeatAt_ && now >= identRepeatAt_) {
    identRepeatAt_ = 0;
    if (!identReplyAt_) identReplyAt_ = now;
  }
  if (identReplyAt_ && now >= identReplyAt_) {
    identReplyAt_ = 0;
    sendIdent(kBroadcast, now);
  }
  if (cfg_.identIntervalMs == 0) return;
  if (nextIdentAt_ == 0) {
    nextIdentAt_ = now + rng_.range(1000, 15000);   // announce soon after start
  } else if (now >= nextIdentAt_) {
    if (now - lastIdentT_ >= kIdentReplyGapMs || !identSent_) sendIdent(kBroadcast, now);
    double scale = std::max(1.0, util_ / cfg_.utilTarget);
    nextIdentAt_ = now + static_cast<uint64_t>(cfg_.identIntervalMs * scale) +
                   rng_.range(0, cfg_.identIntervalMs / 10 + 1);
  }
}

// ------------------------------------------------------------- link ping --

Router::PingResult Router::linkPing(uint32_t node, uint64_t now) {
  if (node == 0 || node == kBroadcast || node == cfg_.nodeId) return PingResult::BadNode;
  if (pingOn_) return PingResult::Busy;
  if (pingEver_ && now - lastPingMs_ < kLinkPingGapMs) return PingResult::TooSoon;
  if (nb_.find(node) == nb_.end()) return PingResult::NotNeighbor;   // one hop only: it must be heard directly
  diag::Probe pr;
  pr.token = rng_.next() | 1u;
  pr.origin = cfg_.nodeId;
  pr.target = node;
  uint8_t b[diag::kProbeBytes];
  if (!diag::encodeProbe(pr, b, sizeof b)) return PingResult::BadNode;
  sendDiag(node, b, sizeof b, now);
  pingOn_ = pingEver_ = true;
  ping_ = {node, pr.token, now + kLinkPingTimeoutMs};
  lastPingMs_ = now;
  return PingResult::Sent;
}

void Router::sendDiag(uint32_t to, const uint8_t* payload, size_t n, uint64_t now) {
  Packet p;
  p.type = PType::Diag;
  p.mode = Mode::Unicast;
  p.src = cfg_.nodeId;
  p.dst = to;
  p.msgId = rng_.next();
  p.hopsLeft = 0;   // never forwarded
  p.prevHop = me16();
  p.nextHop = shortId(to);
  p.payload.assign(payload, payload + n);
  enqueue(p, true, now);
}

void Router::onDiag(const Packet& p, uint64_t now) {
  if (!inRx_) return;   // needs this frame's signal
  if (p.payload.size() >= 2 && (p.payload[1] == static_cast<uint8_t>(diag::Kind::Trace) ||
                                p.payload[1] == static_cast<uint8_t>(diag::Kind::TraceBack))) {
    onTraceFrame(p, now);
    return;
  }
  if (p.dst != cfg_.nodeId) return;   // link ping: one hop, addressed to us
  diag::Probe pr;
  if (diag::decodeProbe(p.payload.data(), p.payload.size(), pr)) {
    if (pr.kind != diag::Kind::Probe || pr.target != cfg_.nodeId || pr.origin != p.src) return;
    if (pingReplyEver_ && now - lastPingReplyMs_ < kLinkPingReplyGapMs) return;   // no amplification
    diag::Hop h;
    h.token = pr.token;
    h.node = cfg_.nodeId;
    h.previous = pr.origin;
    h.rxRssiDbm = static_cast<int16_t>(rxDbm_);
    h.hop = 1;
    uint8_t b[diag::kHopBytes];
    if (!diag::encodeHop(h, b, sizeof b)) return;
    sendDiag(pr.origin, b, sizeof b, now);
    pingReplyEver_ = true;
    lastPingReplyMs_ = now;
    return;
  }
  diag::Hop h;
  if (!diag::decodeHop(p.payload.data(), p.payload.size(), h)) return;
  if (!pingOn_ || h.token != ping_.token || h.node != ping_.node || p.src != ping_.node) return;
  pingOn_ = false;
  app_.onLinkPing(h.node, true, h.rxRssiDbm, rxDbm_);
}

// -------------------------------------------------------------- traceroute --

Router::TraceStart Router::traceroute(uint32_t node, uint8_t maxHops, uint64_t now) {
  if (node == 0 || node == kBroadcast || node == cfg_.nodeId) return TraceStart::BadNode;
  if (maxHops == 0) maxHops = kTraceDefaultHops;
  if (maxHops > diag::kMaxTraceHops) return TraceStart::BadHops;
  if (traceOn_) return TraceStart::Busy;
  if (traceEver_ && now - lastTraceMs_ < kTraceGapMs) return TraceStart::TooSoon;
  diag::Trace t;
  t.version = cfg_.traceV1 ? diag::kTraceV1 : diag::kTraceV2;
  t.kind = diag::Kind::Trace;
  t.token = rng_.next() | 1u;
  t.origin = cfg_.nodeId;
  t.target = node;
  Packet p;
  p.type = PType::Diag;
  p.mode = Mode::ScopedFlood;
  p.src = cfg_.nodeId;
  p.dst = node;   // older nodes drop a Diag frame not addressed to them
  p.msgId = rng_.next() | 1u;
  p.hopsLeft = static_cast<uint8_t>(maxHops - 1);   // relays allowed on the way out
  p.prevHop = me16();
  uint8_t b[kMaxFrame];
  const size_t n = diag::encodeTrace(t, b, sizeof b);
  if (!n) return TraceStart::BadNode;
  p.payload.assign(b, b + n);
  seen_[keyOf(p)].t = now;
  enqueue(p, true, now);
  traceOn_ = traceEver_ = true;
  trace_ = {node, t.token, now + kTraceTimeoutMs};
  lastTraceMs_ = now;
  return TraceStart::Sent;
}

bool Router::chanRelayAllowed(uint32_t src, uint64_t now) {
  const uint16_t cap = cfg_.chanRelayPerSourcePerMin;
  if (cap == 0) return true;
  constexpr uint64_t kWindowMs = 60000;
  // Bounded: drop windows that have run out before tracking a new sender.
  if (srcRelay_.size() >= 128 && !srcRelay_.count(src)) {
    for (auto it = srcRelay_.begin(); it != srcRelay_.end();)
      it = now - it->second.windowMs >= kWindowMs ? srcRelay_.erase(it) : std::next(it);
    if (srcRelay_.size() >= 128) return true;   // all busy: never block on bookkeeping
  }
  SrcRelay& r = srcRelay_[src];
  if (r.count == 0 || now - r.windowMs >= kWindowMs) {
    r.windowMs = now;
    r.count = 0;
  }
  if (r.count >= cap) return false;
  ++r.count;
  return true;
}

bool Router::traceRelayAllowed(uint64_t now) {
  if (now - traceWindowMs_ >= kTraceRelayWindowMs) {
    traceWindowMs_ = now;
    traceRelays_ = 0;
  }
  if (traceRelays_ >= kTraceRelayMax) return false;
  ++traceRelays_;
  return true;
}

// A trace probe or its answer. Relayed once (scoped flood, hop-limited, rate
// capped, suppressed when neighbors already relayed it), with this node's
// reading appended. The target answers the first copy it hears; the origin
// takes the first answer.
void Router::onTraceFrame(const Packet& p, uint64_t now) {
  if (p.encrypted) return;
  diag::Trace t;
  if (!diag::decodeTrace(p.payload.data(), p.payload.size(), t)) return;
  const bool out = t.kind == diag::Kind::Trace;
  if (p.src != (out ? t.origin : t.target) || p.dst != (out ? t.target : t.origin)) return;
  Key k = keyOf(p);
  if (seen_.count(k)) {
    auto f = traceFlood_.find(k);
    if (f != traceFlood_.end() && f->second.item && !f->second.item->sent && ++f->second.dups >= kSosDupCancel)
      f->second.item->cancelled = true;
    return;
  }
  seen_[k].t = now;
  const diag::TraceHop mine{cfg_.nodeId, diag::clampDbm(rxDbm_), t.version == diag::kTraceV2 ? rxSnrQ_ : diag::kSnrUnknown};
  if (out && t.target == cfg_.nodeId) {
    if (t.forward.size() >= diag::kMaxTraceHops) return;
    if (traceAnswered_ && now - lastTraceAnswerMs_ < kTraceAnswerGapMs) return;   // no amplification
    diag::Trace back;
    back.version = t.version;   // answer in the probe's format: its origin may be older
    back.kind = diag::Kind::TraceBack;
    back.token = t.token;
    back.origin = t.origin;
    back.target = t.target;
    back.forward = t.forward;
    back.forward.push_back(mine);
    Packet r;
    r.type = PType::Diag;
    r.mode = Mode::ScopedFlood;
    r.src = cfg_.nodeId;
    r.dst = t.origin;
    r.msgId = rng_.next() | 1u;
    // The way back may be a little longer than the way out.
    r.hopsLeft = static_cast<uint8_t>(std::min<size_t>(diag::maxTraceBack(t.version), t.forward.size() + 2));
    r.prevHop = me16();
    uint8_t b[kMaxFrame];
    const size_t n = diag::encodeTrace(back, b, sizeof b);
    if (!n) return;
    r.payload.assign(b, b + n);
    seen_[keyOf(r)].t = now;
    auto item = enqueue(r, true, now);
    item->readyAt = now + rng_.range(0, kJitterMs);
    traceAnswered_ = true;
    lastTraceAnswerMs_ = now;
    return;
  }
  if (!out && t.origin == cfg_.nodeId) {
    if (!traceOn_ || t.token != trace_.token || t.target != trace_.target) return;
    traceOn_ = false;
    TraceResult res;
    res.target = t.target;
    res.answered = true;
    for (const auto& h : t.forward) res.forward.push_back({h.node, h.rssiDbm, h.snrQdb});
    for (const auto& h : t.back) res.back.push_back({h.node, h.rssiDbm, h.snrQdb});
    res.back.push_back({cfg_.nodeId, mine.rssiDbm, mine.snrQdb});
    app_.onTrace(res);
    return;
  }
  if (t.origin == cfg_.nodeId || t.target == cfg_.nodeId) return;   // our own frame, relayed back to us
  if (p.hopsLeft == 0) return;
  // Leave room: a probe for the target's own record, an answer within its cap.
  if (out ? t.forward.size() + 1 >= diag::kMaxTraceHops : t.back.size() >= diag::maxTraceBack(t.version)) return;
  for (const auto& h : out ? t.forward : t.back)
    if (h.node == cfg_.nodeId) return;   // a loop
  if (!traceRelayAllowed(now)) return;
  (out ? t.forward : t.back).push_back(mine);
  Packet g = p;
  g.hopsLeft = p.hopsLeft - 1;
  g.prevHop = me16();
  g.nextHop = 0;
  uint8_t b[kMaxFrame];
  const size_t n = diag::encodeTrace(t, b, sizeof b);
  if (!n) return;
  g.payload.assign(b, b + n);
  auto item = enqueue(g, false, now);
  const uint32_t unit = airtimeMs(cfg_.phy, encodedSize(g));
  item->readyAt = now + rng_.range(0, 2 * unit + kJitterMs);
  traceFlood_[k] = TraceFlood{item, 0, now};
  ++stats_.forwarded;
  for (auto it = traceFlood_.begin(); it != traceFlood_.end();)
    it = now - it->second.t > 60000 ? traceFlood_.erase(it) : std::next(it);
}

}  // namespace gw
