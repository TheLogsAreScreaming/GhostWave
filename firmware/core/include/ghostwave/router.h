// GhostWave router: contention-based geographic forwarding, DTN custody store,
// spray-and-wait, airtime budget and CSMA (docs/DESIGN.md §5–6), the SOS lane
// (§8), DATA encryption (§9.1) and IDENT key exchange (§4.5).
//
// Platform-agnostic: the host supplies a RadioPort (send / CAD), an AppPort
// (delivery callbacks), a position, and calls tick() every few milliseconds.
#pragma once

#include <array>
#include <cmath>
#include <functional>
#include <map>
#include <memory>
#include <set>
#include <string>
#include <utility>
#include <vector>

#include "ghostwave/crypto.h"
#include "ghostwave/packet.h"
#include "ghostwave/util.h"

namespace gw {

class RadioPort {
 public:
  virtual ~RadioPort() = default;
  // True if a LoRa preamble/packet is on the air right now (CAD or RSSI).
  virtual bool channelBusy() = 0;
  // Transmit one frame; returns when it is on the air or failed.
  virtual bool transmit(const uint8_t* buf, size_t len) = 0;
};

// From a neighbor's beacon (DESIGN §4.4). Speed 0 = stopped or not measured.
struct Velocity {
  double speedMps = 0;
  double headingDeg = 0;   // true, clockwise from north
};

// A node's own readings, carried in an optional beacon trailer (DESIGN §4.4).
// Each field has an "unknown" value; nothing is guessed when a board cannot
// read it.
struct Telemetry {
  static constexpr uint8_t kNoBattery = 0xFF;
  static constexpr uint32_t kNoUptime = 0xFFFFFFFF;
  uint8_t batteryPct = kNoBattery;   // 0-100, kNoBattery unknown
  uint16_t batteryMv = 0;            // cell voltage in mV, 0 unknown
  uint32_t uptimeS = kNoUptime;      // seconds since the node booted
  bool operator==(const Telemetry& o) const {
    return batteryPct == o.batteryPct && batteryMv == o.batteryMv && uptimeS == o.uptimeS;
  }
};

// SOS body (DESIGN §8). Position travels in the frame's src_pos.
struct SosInfo {
  uint32_t src = 0;
  uint16_t seq = 0;
  Position pos;               // valid = false if the originator had no fix
  uint8_t accuracy = 0xFF;    // 4 m steps, 0xFF unknown
  uint8_t battery = 0xFF;     // percent, 0xFF unknown
  std::string text;           // <= kSosTextMax bytes
};
constexpr size_t kSosTextMax = 60;

// One node on a traced path and how strongly it heard the frame it received:
// on the way out, the probe from the hop before it; on the way back, the reply.
struct TraceHop {
  uint32_t node = 0;
  int rssiDbm = 0;
  int snrQdb = -128;   // SNR in quarter-dB; -128 (diag::kSnrUnknown): not reported
};

// The result of a multi-hop traceroute (docs/TRACEROUTE.md). answered false:
// no reply in time, and then nothing is known about the path (no guesses).
// forward: relays in order, then the target. back: relays from the target in
// order, then us. Routes can differ each way and from one trace to the next.
struct TraceResult {
  uint32_t target = 0;
  bool answered = false;
  std::vector<TraceHop> forward, back;
};

// Receipt proof levels (DESIGN §9.1.2), as AppPort and the client protocol report them.
constexpr uint8_t kProofNone = 0, kProofPartial = 1, kProofFull = 2;
// A short note for console logs, " (...)" or "" for an unknown level.
inline const char* proofNote(uint8_t proof, bool sosAck) {
  if (proof == kProofFull) return sosAck ? " (signed by its known key)" : " (proven: DM key)";
  if (proof == kProofPartial) return sosAck ? " (signed by a key new to us)" : " (proven: channel key only)";
  return sosAck ? " (unsigned: older node)" : " (unproven: older node)";
}

class AppPort {
 public:
  virtual ~AppPort() = default;
  virtual void onMessage(uint32_t src, uint32_t msgId, const std::vector<uint8_t>& payload) = 0;
  // End-to-end receipt for a message we sent, and how it was proven (DESIGN
  // §9.1.2): kProofNone (an older node's receipt, no MAC), kProofPartial (MAC
  // under the channel key, which every channel member holds) or kProofFull
  // (MAC under the DM key). Called again, once, if a better proof follows.
  virtual void onDelivered(uint32_t dst, uint32_t msgId, uint8_t proof) { (void)dst, (void)msgId, (void)proof; }
  // A new SOS, or a newer seq of one we already hold.
  virtual void onSos(const SosInfo& sos) { (void)sos; }
  // A responder acknowledged our SOS. proof (DESIGN §9.1.2): kProofNone (an
  // older node's unsigned ack), kProofPartial (signed by the key it carries,
  // new to us: proves only that the sender holds the key for that ID) or
  // kProofFull (signed by the key we already hold for it).
  virtual void onSosAck(uint32_t responder, uint16_t seq, uint8_t proof) { (void)responder, (void)seq, (void)proof; }
  // The source of an SOS ended it. `verified`: its signature matched the key we
  // hold for it, and the alert was removed. Unverified (no key yet): the alert
  // stays, and the host should show it as "sender says resolved".
  virtual void onSosCancelled(uint32_t src, uint16_t seq, bool verified) { (void)src, (void)seq, (void)verified; }
  // A verified IDENT taught us a new peer key (trust on first use), or a known
  // peer changed its name.
  virtual void onPeerIdent(uint32_t id, const std::string& name, bool firstSeen) {
    (void)id, (void)name, (void)firstSeen;
  }
  // A correctly signed IDENT for `id` carries a different key from the one we
  // hold. Since node ID = hash(key), an honest node cannot do this: it means a
  // brute-forced ID collision (DESIGN §9.2). The old key stays in use; call
  // Router::addPeerKey(id, ed25519ToX25519(newEdPub)) to accept the new one.
  virtual void onKeyChange(uint32_t id, const uint8_t newEdPub[32], const std::string& name) {
    (void)id, (void)newEdPub, (void)name;
  }
  // A neighbor's beacon: its position, and whether it was new or had not been
  // heard for a while (client link, docs/CLIENT_PROTOCOL.md).
  virtual void onNeighbor(uint32_t id, const Position& pos, bool isNew) { (void)id, (void)pos, (void)isNew; }
  // A group channel message (DESIGN §9.3) on a channel we joined; `chanId` is
  // groupChannelId(key) as returned by Router::addGroupChannel.
  virtual void onChannelMessage(uint32_t chanId, uint32_t src, uint32_t msgId, const std::vector<uint8_t>& payload) {
    (void)chanId, (void)src, (void)msgId, (void)payload;
  }
  // A link ping we started (Router::linkPing) ended. answered: the neighbor
  // replied. forwardDbm: how strongly it heard our ping; reverseDbm: how
  // strongly we heard its reply. Both measured, never inferred.
  virtual void onLinkPing(uint32_t node, bool answered, int forwardDbm, int reverseDbm) {
    (void)node, (void)answered, (void)forwardDbm, (void)reverseDbm;
  }
  // A traceroute we started (Router::traceroute) ended (TraceResult below).
  virtual void onTrace(const TraceResult& r) { (void)r; }
  // A neighbor's beacon carried its telemetry (DESIGN §4.4); called after
  // onNeighbor for the same beacon. As the neighbor reported it.
  virtual void onTelemetry(uint32_t id, const Telemetry& t) { (void)id, (void)t; }
};


// Group channels a node can join at once (DESIGN §9.3).
constexpr size_t kMaxGroupChannels = 8;

// A peer key the router holds (pinned, or learned from IDENT).
struct PeerInfo {
  uint32_t id = 0;
  std::array<uint8_t, 32> xPub{};
  std::array<uint8_t, 32> edPub{};   // valid if hasEdPub (learned from a signed IDENT)
  bool hasEdPub = false;
  std::string name;
  bool pinned = false;
};

struct Config {
  uint32_t nodeId = 0;
  Phy phy;
  double progressThresholdM = 150;
  double areaDiameterM = 2500;      // first-attempt forwarding area
  size_t areaMinNeighbors = 10;     // ...used only when this crowded
  int contentionK = 3;
  uint8_t hopLimit = 15;
  uint8_t channelHops = 3;          // group channel messages: scoped-flood radius (DESIGN §9.3)
  uint8_t sprayCopiesLog2 = 3;      // 8 copies
  size_t storeCapacity = 64;
  uint64_t storeTtlMs = 6ull * 3600 * 1000;
  double beaconMoveM = 250;
  uint32_t beaconMaxMs = 15 * 60 * 1000;
  uint32_t beaconMinMs = 60 * 1000;
  double utilTarget = 0.25;
  double budgetShare = 0.30;        // airtime fair share for originated traffic
  double budgetFloor = 0.02;
  double budgetDepthMs = 8000;
  uint64_t rngSeed = 0;
  // First msg_id for sealed DATA (DESIGN §9.1): the port's saved high-water
  // mark, so a msg_id, and with it an AEAD nonce, is never used twice under one
  // key, across restarts too. 0 = nothing saved: start at a random point.
  uint32_t msgIdStart = 0;
  // Saves a new high-water mark before any msg_id below it is used. Must be
  // durable when it returns true; false makes send() and sendChannel() refuse.
  // Unset: nothing is saved (host tests, tools).
  std::function<bool(uint32_t limit)> saveMsgIdLimit;
  bool requireEncryption = false;   // drop plaintext DATA addressed to us
  // Send a DM unencrypted when we hold no key for the peer and no channel key.
  // Off: send() refuses instead. Host tests of plaintext routing only.
  bool allowPlaintextDm = false;
  bool requireBeaconMac = false;    // with a channel key: drop beacons without a valid MAC
  bool responder = false;           // auto-reply SOS_ACK to every new SOS seq
  // Drop receipts (ACK, LINK_ACK from the destination) for our sealed messages
  // that carry no MAC, as older nodes send them. Off: they count as delivered
  // with kProofNone, except from a peer that has already sent a valid MAC.
  bool requireAckMac = false;
  // Send traceroute probes in the version 1 format (RSSI only), as firmware
  // before protocol 1.20 does: its targets cannot read version 2. Answers and
  // relays always keep the version of the frame they received.
  bool traceV1 = false;
  uint64_t sosTtlMs = 24ull * 3600 * 1000;
  uint32_t sosRepeatMs = 5 * 60 * 1000;
  uint32_t sosMinGapMs = 60 * 1000;  // originate at most 1 SOS per this
  size_t sosCapacity = 16;           // distinct originators held
  uint32_t identIntervalMs = 60 * 60 * 1000;   // broadcast IDENT this often; 0 = only on request
  size_t peerCapacity = 64;          // peer keys held (pinned + learned)
  size_t seenCapacity = 0;           // duplicate-suppression entries; 0 = unbounded (MCU ports set it)
  // Channel frames relayed per originator per minute; past it this node
  // still delivers them to its own app but stops passing them on, so one
  // noisy or hostile sender can't fill the shared airtime. 0 = no limit.
  uint16_t chanRelayPerSourcePerMin = 30;
};

struct Key {
  uint8_t type;
  uint32_t src;
  uint32_t mid;
  bool operator<(const Key& o) const {
    if (type != o.type) return type < o.type;
    if (src != o.src) return src < o.src;
    return mid < o.mid;
  }
  bool operator==(const Key& o) const { return type == o.type && src == o.src && mid == o.mid; }
};

struct RouterStats {
  uint32_t tx = 0, rx = 0, rxBad = 0, delivered = 0, forwarded = 0, stored = 0;
  uint32_t rxAuthFail = 0, sosHeard = 0, sosTx = 0;
  uint32_t identTx = 0, identRx = 0, identBad = 0, keyChanges = 0;
  uint32_t beaconMacBad = 0;   // beacons with a wrong MAC, or none when one is required
  uint32_t dtnOffersSkipped = 0;   // spray copies not handed over: the neighbor's filter has them
  uint32_t relayLimited = 0;   // channel frames not relayed: their sender was over its per-minute share
  uint32_t msgIdSaveFail = 0;
  uint32_t ackForged = 0;      // receipts for our messages dropped: bad MAC, or none where one is required
  uint32_t sosAckForged = 0;   // SOS acks dropped: a signature that does not check  // sends refused: the msg_id high-water mark could not be saved
  uint64_t airMs = 0;
};

class Router {
 public:
  Router(const Config& cfg, RadioPort& radio, AppPort& app);
  ~Router();
  Router(const Router&) = delete;
  Router& operator=(const Router&) = delete;

  void setPosition(const Position& p, uint64_t nowMs);
  // Seed the location table (contact card / QR code / manual entry).
  void addKnownPosition(uint32_t id, const Position& p, uint64_t observedMs);
  // Keys (DESIGN §9.1). DATA to a peer with a known key is sealed with the DM
  // key, else with the channel key if set, else sent with the CRC MIC only.
  // setSigningKey sets our Ed25519 identity: it derives the X25519 secret (no
  // separate setIdentityKey needed) and enables IDENT. False if the key's node
  // ID (nodeIdOf) is not Config::nodeId or the name is over kIdentNameMax bytes.
  bool setSigningKey(const uint8_t ed25519Seed[32], const std::string& name = "");
  // X25519-only identity, for nodes without an Ed25519 key: can learn peers
  // from IDENT but cannot send one. Replaces (and stops IDENT for) any signing
  // key set before; DM keys of peers already held are re-derived.
  void setIdentityKey(const uint8_t x25519Secret[32]);
  void setChannelKey(const uint8_t key[32]);
  // Pins a key the host trusts (key file, QR code). Overrides any key learned
  // from IDENT. Call after setIdentityKey / setSigningKey. False on a low-order
  // key or a table full of pinned keys.
  bool addPeerKey(uint32_t id, const uint8_t x25519Public[32]);
  // Puts back a key learned from an earlier IDENT (saved by the host so it
  // survives a reboot). It stays learned, not pinned: a different key in a
  // later IDENT is still reported as a key change. False if `edPub` does not
  // hash to `id`, the ID is reserved, a key is already held for `id`, or the
  // table is full of pinned keys. Call after setIdentityKey / setSigningKey
  // and before addPeerKey, so a pinned key always wins.
  bool restoreLearnedPeer(uint32_t id, const uint8_t edPub[32], const std::string& name = "");
  bool hasPeerKey(uint32_t id) const { return peers_.count(id) != 0; }
  // Every peer key held, in node ID order. No DM keys leave the router.
  std::vector<PeerInfo> peerList() const;
  // Names a peer we hold a key for (contact card). An IDENT later overrides it.
  bool setPeerName(uint32_t id, const std::string& name);
  // Asks a neighbor for its IDENT (1 hop; the request carries our own IDENT).
  // False without a signing key.
  bool requestIdent(uint32_t id, uint64_t nowMs);
  // Whether send() can encrypt a DM to `dst` (its key, or a channel key), or
  // plaintext is allowed. send() returns 0 when this is false.
  bool canSealTo(uint32_t dst) const { return peers_.count(dst) || haveChanKey_ || cfg_.allowPlaintextDm; }
  // Whether we asked `id` for its IDENT less than `withinMs` ago.
  bool identAskedWithin(uint32_t id, uint64_t nowMs, uint64_t withinMs) const;
  // The Ed25519 key a signed IDENT taught us for `id`. False if we have none.
  bool peerEdPub(uint32_t id, uint8_t out[32]) const;
  // Records a peer's Ed25519 key from a contact card, so its signatures (SOS
  // cancels) can be checked before any IDENT arrives. Only if the key owns `id`
  // and matches the X25519 key we hold for it.
  bool setPeerEdPub(uint32_t id, const uint8_t edPub[32]);

  // Queue a message; returns its msg_id, or 0 if it cannot be sealed (too big).
  uint32_t send(uint32_t dst, const std::vector<uint8_t>& payload, uint64_t nowMs);
  // After send(): true when the message went into the DTN store without being
  // put on the air toward its destination (we know no position for it and have
  // not heard it in the last 5 minutes). It goes out when the destination, or
  // a node that knows where it is, is next heard; the app shows it as waiting.
  bool lastSendHeld() const { return lastSendHeld_; }
  // Takes back a DM this node sent that still waits in its store: the entry
  // and any handoff not yet on the air are dropped. False when it is no longer
  // held here (passed on, delivered, expired, or not ours). copiesOut: copies
  // already given to other nodes, which may still reach the destination.
  bool cancelStored(uint32_t msgId, bool& copiesOut);

  // Group channels (DESIGN §9.3): a pre-shared 256-bit key per channel.
  // addGroupChannel returns the channel ID (groupChannelId(key)); adding the
  // same key again returns the same ID. 0 when kMaxGroupChannels are joined.
  uint32_t addGroupChannel(const uint8_t key[32]);
  bool removeGroupChannel(uint32_t chanId);
  bool hasGroupChannel(uint32_t chanId) const;
  // Floods a message to everyone holding the channel key, cfg.channelHops
  // hops out; best effort (no store-and-forward, no receipt). Hearing a
  // neighbor relay it counts as sent; otherwise, with a neighbor around, it
  // is re-sent up to twice (~4 s, then ~8 s after going out). Returns its
  // msg_id, or 0 for an unknown channel or a payload over kChannelPayloadMax.
  uint32_t sendChannel(uint32_t chanId, const std::vector<uint8_t>& payload, uint64_t nowMs);
  // Largest channel payload: 128-byte frame - 19 header - 7 sender position - 16 tag.
  static constexpr size_t kChannelPayloadMax = 86;
  // Broadcast our IDENT soon (after a name change via setSigningKey).
  void announceIdent(uint64_t nowMs);

  // SOS lane (DESIGN §8). Sends now and re-sends every sosRepeatMs with the
  // current position and a new seq; re-sends a seq early (up to twice, ~15 s
  // and ~45 s on) while no neighbor has been heard relaying any of ours. Calling again updates the body. Returns
  // false when rate limited (sosMinGapMs since the last origination).
  bool startSos(const std::string& text, uint8_t batteryPct, uint8_t accuracy4m, uint64_t nowMs);
  // Cancels pending origination/retries. Stored SOS remains available to carriers until TTL.
  void stopSos();
  // Stops our SOS and tells everyone, with a signed cancel (needs a signing key).
  void stopSos(uint64_t nowMs);
  bool sosActive() const { return sosOn_; }
  // Send SOS_ACK for the SOS we hold from `sosSrc`. False if we hold none.
  bool ackSos(uint32_t sosSrc, uint64_t nowMs);
  size_t sosCount() const { return sos_.size(); }
  // True if we hold an SOS from `src`; fills its seq.
  bool hasSos(uint32_t src, uint16_t* seq = nullptr) const;

  void onReceive(const uint8_t* buf, size_t len, float rssiDbm, uint64_t nowMs) {
    onReceive(buf, len, rssiDbm, NAN, nowMs);
  }
  // snrDb: the radio's SNR for this frame, NaN when it has none. Used for
  // traceroute readings (docs/TRACEROUTE.md).
  void onReceive(const uint8_t* buf, size_t len, float rssiDbm, float snrDb, uint64_t nowMs);
  void tick(uint64_t nowMs);

  // Link ping (one hop, both directions): asks neighbor `node` how strongly it
  // hears us; its reply says, and we measure the reply. One at a time, at
  // most one every kLinkPingGapMs; the answer comes as AppPort::onLinkPing,
  // or as unanswered after kLinkPingTimeoutMs.
  enum class PingResult { Sent, Busy, TooSoon, NotNeighbor, BadNode };
  PingResult linkPing(uint32_t node, uint64_t nowMs);
  static constexpr uint64_t kLinkPingGapMs = 5000;
  static constexpr uint64_t kLinkPingTimeoutMs = 10000;
  static constexpr uint64_t kLinkPingReplyGapMs = 1000;   // we answer at most this often

  // Multi-hop traceroute: the probe floods out at most `maxHops` hops (1-8;
  // 0 = kTraceDefaultHops) and collects each relay's ID and signal; the target
  // answers once and the answer collects the way back. One at a time, at most
  // one every kTraceGapMs; the result comes as AppPort::onTrace, or as
  // unanswered after kTraceTimeoutMs. Relays pass on at most kTraceRelayMax
  // trace frames per kTraceRelayWindowMs, so traces cannot crowd the channel.
  enum class TraceStart { Sent, Busy, TooSoon, BadNode, BadHops };
  TraceStart traceroute(uint32_t node, uint8_t maxHops, uint64_t nowMs);
  static constexpr uint8_t kTraceDefaultHops = 5;
  static constexpr uint64_t kTraceGapMs = 30000;
  static constexpr uint64_t kTraceTimeoutMs = 45000;
  static constexpr uint64_t kTraceRelayWindowMs = 60000;
  static constexpr uint8_t kTraceRelayMax = 6;
  static constexpr uint64_t kTraceAnswerGapMs = 2000;   // a target answers at most this often

  // Signal of the frame being handled right now, in whole dBm. True only while
  // onReceive is running, so AppPort callbacks it triggers can report how the
  // frame that caused them was heard (the last hop, not the whole path).
  bool rxSignal(int& dbm) const {
    if (!inRx_) return false;
    dbm = rxDbm_;
    return true;
  }
  // Relays the frame being handled right now passed through before this node
  // heard it: 0 when the sender was heard directly. Exact for data frames,
  // which every node starts at the fixed hop limit and each relay counts down
  // by one; callers use it only for those. True only while onReceive runs.
  bool rxRelays(int& relays) const {
    if (!inRx_ || rxHopsLeft_ > cfg_.hopLimit) return false;
    relays = cfg_.hopLimit - rxHopsLeft_;
    return true;
  }
  // The last good frame heard: its signal and when. False if none yet.
  bool lastHeard(int& dbm, uint64_t& atMs) const {
    if (!heardAny_) return false;
    dbm = lastDbm_, atMs = lastMs_;
    return true;
  }

  const RouterStats& stats() const { return stats_; }
  size_t storeSize() const { return store_.size(); }
  size_t neighborCount(uint64_t nowMs) const;
  // IDs of neighbors heard recently, up to `max`. Returns how many were written.
  size_t freshNeighbors(uint64_t nowMs, uint32_t* out, size_t max) const;
  size_t neighborTableSize() const { return nb_.size(); }
  // The velocity in a neighbor's latest beacon. False for an unknown neighbor.
  // Informational: no forwarding decision uses it yet.
  bool neighborVelocity(uint32_t id, Velocity& out) const;
  // Our own readings for the beacon trailer (DESIGN §4.4). Until this is called
  // beacons carry no telemetry. The uptime advances on its own from `nowMs`;
  // call again when the battery reading changes.
  void setOwnTelemetry(const Telemetry& t, uint64_t nowMs);
  void clearOwnTelemetry() { ownTelSet_ = false; }
  // Where we think `id` is (beacon, gossip, contact card). False if unknown.
  bool knownPosition(uint32_t id, Position& out) const {
    auto it = loc_.find(id);
    if (it == loc_.end()) return false;
    out = it->second.pos;
    return true;
  }
  // Our telemetry as the next beacon would carry it. False if none is set.
  bool ownTelemetry(uint64_t nowMs, Telemetry& out) const;
  // The telemetry in a neighbor's latest beacon and when that beacon was
  // heard. False if its latest beacon carried none, or it is not a neighbor.
  bool neighborTelemetry(uint32_t id, Telemetry& out, uint64_t& heardMs) const;
  size_t seenSize() const { return seen_.size(); }
  uint32_t id() const { return cfg_.nodeId; }

 private:
  struct TxItem {
    Packet pkt;
    bool own;
    uint64_t readyAt;
    uint64_t seq;
    bool cancelled = false;
    bool sent = false;
    uint64_t sentAt = 0;        // when it went on the air
    bool waitAnswers = false;   // an SOS offer: held until answersEnd_ (at most 10 s)
  };
  using TxPtr = std::shared_ptr<TxItem>;
  struct LocEntry { Position pos; uint64_t obsMs; };
  struct Neighbor {
    Position pos;
    uint64_t heardMs;
    uint64_t bloomAnswered;   // its Bloom filter we last answered with an early beacon
    Velocity velocity;
    bool hasTel = false;      // its latest beacon carried telemetry
    Telemetry tel = {};
  };
  struct Seen {
    uint64_t t = 0;
    int32_t custodyUp = -1;     // short id we took custody from
    uint64_t lackT = 0;
    bool acked = false;
    uint8_t proof = 0;          // our own messages: best receipt proof reported
    bool delivered = false;
    uint64_t ackSentT = 0;
    uint8_t storeAttempts = 0;
  };
  struct Pending { Packet pkt; uint64_t fireAt; uint16_t upstream; };
  struct Await {
    Packet orig;
    TxPtr item;
    int triesLeft;
    uint64_t deadline;
    Position posAtTx;
    uint16_t upstream;
    bool wide;
  };
  struct StoreEntry {
    Packet pkt;
    bool spray;
    int copies;
    std::set<uint16_t> given;
    uint64_t last;
    uint64_t created;
    uint8_t attempts;
  };
  struct UniAwait { Packet orig; TxPtr item; int triesLeft; uint64_t deadline; int copies; };
  struct SosEntry {
    Packet pkt;                 // as heard (or as sent, for our own)
    uint16_t seq;
    uint64_t heardMs;
    uint64_t relayMs;           // last time we re-flooded a seq from this originator
    TxPtr flood;                // pending scoped-flood rebroadcast
    uint8_t dups = 0;           // copies heard while that is pending
    TxPtr offer;                // pending offer to a neighbor
    struct Offered {             // last offer to a neighbor
      uint64_t t;
      uint8_t tries;             // re-offers since
      int8_t marginDb = 127;     // of the beacon it was made on, dB over the floor (127: unknown)
      uint8_t quick = 0;         // quick re-checks used (kSosQuickMax)
    };
    std::map<uint16_t, Offered> offered;             // by neighbor
  };

  static Key keyOf(const Packet& p) { return {static_cast<uint8_t>(p.type), p.src, p.msgId}; }
  uint16_t me16() const { return shortId(cfg_.nodeId); }

  TxPtr enqueue(const Packet& p, bool own, uint64_t now);
  void serviceMac(uint64_t now);
  double budgetRate(uint64_t now) const;

  void learn(uint32_t id, const Position& p, uint64_t obsMs);
  bool fresherTarget(Packet& p, uint64_t now) const;
  void geoSend(const Packet& f, uint64_t now, int tries = -1, bool wide = false);
  void scheduleForward(const Packet& f, float rssi, uint64_t now);
  void overheard(const Key& k, const Packet& f, uint64_t now);
  void implicitAck(const Key& k);
  void sendLinkAck(const Key& k, uint16_t to, uint64_t now, const uint8_t* macKey = nullptr);
  void storeMsg(const Packet& f, bool spray, int copies, uint64_t now);
  void unicast(const Packet& f, uint16_t nh, int copies, uint64_t now);
  void onBeacon(const Packet& p, uint64_t now);
  void macBeacon(const Packet& p, size_t bodyLen, uint8_t out[kBeaconMacSize]) const;
  bool checkBeaconMac(Packet& p);
  void updateVelocity(const Position& p, uint64_t now);
  void onLinkAck(const Packet& p, uint64_t now);
  void onAck(const Packet& p, uint64_t now);
  void onData(const Packet& p, float rssi, uint64_t now);
  void beaconTick(uint64_t now);
  void retryStore(uint64_t now);
  bool storeReady(const StoreEntry& e, uint64_t now) const;
  void reattempt(const Key& k, uint64_t now);
  bool closerNeighbor(const Position& tgt, uint64_t maxAgeMs, uint64_t now) const;
  void sendBeacon(uint64_t now, uint16_t to = 0, bool seek = false);
  void armSeek(uint64_t now, bool boot);
  void seekTick(uint64_t now);
  bool holding() const { return !store_.empty() || !sos_.empty(); }
  bool openData(const Packet& p, std::vector<uint8_t>& plain, const uint8_t** key = nullptr);
  int receiptProof(uint32_t acker, uint32_t msgId, const uint8_t* mac);
  void reportDelivered(const Key& k, uint32_t dst, uint8_t proof);
  void sendSosNow(uint64_t now);
  void onSos(const Packet& p, uint64_t now);
  void onSosAck(const Packet& p, uint64_t now);
  bool offerSos(uint32_t nbId, const uint8_t* bloom, bool known, bool probe, uint64_t now);
  double rxMarginDb() const;   // the frame being handled: dB above the demodulation floor
  void probeSos(uint16_t nb16, uint64_t at, uint64_t jitterMs);
  void sosTick(uint64_t now);
  void sosResendTick(uint64_t now);
  void onSosCancel(const Packet& p, uint64_t now);
  void sendSosCancel(uint16_t seq, uint64_t now);
  void sosAckRepeatTick(uint64_t now);
  bool storePeer(uint32_t id, const uint8_t xPub[32], bool pinned, uint64_t now);
  void sendIdent(uint32_t dst, uint64_t now);
  void onIdent(const Packet& p, uint64_t now);
  void wantIdent(uint32_t id, uint64_t now);
  void askIdent(uint32_t id, uint64_t now);
  void identTick(uint64_t now);
  void onChannelData(const Packet& p, uint64_t now);

  Config cfg_;
  RadioPort& radio_;
  AppPort& app_;
  Rng rng_;
  RouterStats stats_;
  // msg_ids for sealed DATA: a counter, saved ahead in blocks (DESIGN §9.1)
  uint32_t takeMsgId();
  uint32_t nextMsgId_ = 0;      // 0 = the 32-bit space is used up
  uint32_t msgIdReserved_ = 0;  // ids below this are covered by a saved mark
  struct PingWait {
    uint32_t node, token;
    uint64_t deadline;
  };
  bool pingOn_ = false;
  PingWait ping_{};
  uint64_t lastPingMs_ = 0, lastPingReplyMs_ = 0;
  bool pingEver_ = false, pingReplyEver_ = false;
  void onDiag(const Packet& p, uint64_t now);
  struct TraceWait {
    uint32_t target, token;
    uint64_t deadline;
  };
  bool traceOn_ = false, traceEver_ = false, traceAnswered_ = false;
  TraceWait trace_{};
  uint64_t lastTraceMs_ = 0, lastTraceAnswerMs_ = 0, traceWindowMs_ = 0;
  uint8_t traceRelays_ = 0;
  struct TraceFlood { TxPtr item; uint8_t dups; uint64_t t; };
  std::map<Key, TraceFlood> traceFlood_;   // pending trace relays, for duplicate suppression
  void onTraceFrame(const Packet& p, uint64_t now);
  bool traceRelayAllowed(uint64_t now);
  // Per-originator channel relay budget (Config::chanRelayPerSourcePerMin).
  struct SrcRelay { uint64_t windowMs = 0; uint16_t count = 0; };
  std::map<uint32_t, SrcRelay> srcRelay_;
  bool chanRelayAllowed(uint32_t src, uint64_t now);
  void sendDiag(uint32_t to, const uint8_t* payload, size_t n, uint64_t now);
  bool inRx_ = false, heardAny_ = false;
  int rxDbm_ = 0, lastDbm_ = 0;
  int8_t rxSnrQ_ = -128;   // SNR of the frame being handled, quarter-dB (diag::kSnrUnknown: none)
  uint8_t rxHopsLeft_ = 0;   // hop counter of the frame being handled (see rxRelays)
  bool lastSendHeld_ = false;
  uint64_t lastMs_ = 0;

  bool havePos_ = false;
  Position pos_;

  std::vector<TxPtr> txq_;
  uint64_t txSeq_ = 0;
  uint64_t macBackoffUntil_ = 0;
  double tokensMs_;
  uint64_t tokensT_ = 0;

  std::map<uint32_t, LocEntry> loc_;
  std::map<uint32_t, Neighbor> nb_;
  std::map<Key, Seen> seen_;
  std::map<Key, Pending> pending_;
  std::map<Key, Await> awaiting_;
  std::map<Key, StoreEntry> store_;
  std::map<std::pair<Key, uint16_t>, UniAwait> uni_;

  bool ownTelSet_ = false;
  Telemetry ownTel_;
  uint64_t ownTelAt_ = 0;
  uint64_t nextBeaconCheck_ = 0;
  uint64_t lastBeaconT_ = 0;
  // Until then neighbors may still be answering our last beacon with theirs
  // (0.2-2 s after hearing it; longer for a seek). SOS offers wait for it.
  uint64_t beaconAnswersEnd_ = 0;
  // Until then answers may still be on the air that we may not hear: to the
  // last DATA or ACK we sent or heard (the next hop's LINK_ACK, the
  // destination's ACK, a relay of it), to our last IDENT ask, or to the last
  // beacon we heard. SOS offers wait for it, for at most 10 s each.
  uint64_t answersEnd_ = 0;
  bool beaconed_ = false;
  Position lastBeaconPos_;
  bool velAnchorSet_ = false;
  Position velAnchor_;
  uint64_t velAnchorT_ = 0, velT_ = 0;
  Velocity velSpeed_;
  uint64_t heardAirMs_ = 0, heardMark_ = 0, utilT_ = 0;
  double util_ = 0;
  uint64_t beaconSoonAt_ = 0;   // early beacon so an SOS carrier sees our Bloom filter
  uint64_t seekAt_ = 0;         // next beacon-recovery retry; 0 = none (DESIGN §6.2)
  uint8_t seekTries_ = 0;       // retries this episode
  uint8_t seekTokens_ = 3;      // retries available
  uint64_t seekRefillT_ = 0;
  bool seekBoot_ = false, seekHeard_ = false;
  Position seekPos_;            // where the last check found us, to spot walking
  uint64_t identProbeAt_ = 0;   // beacon asking a peer heard only by IDENT; 0 = none
  uint32_t identProbeId_ = 0;

  bool haveIdKey_ = false, haveChanKey_ = false, haveSigKey_ = false;
  std::array<uint8_t, 32> idKey_{}, chanKey_{};
  struct Peer {
    std::array<uint8_t, 32> xPub;   // X25519, compared on every IDENT (TOFU)
    std::array<uint8_t, 32> dm;     // derived DM key
    std::array<uint8_t, 32> edPub{};   // from a signed IDENT, if hasEdPub
    bool hasEdPub = false;
    bool ackMac = false;            // sent a valid receipt MAC: revision 2, no MAC-less receipts from it
    std::string name;
    bool pinned;                    // from addPeerKey: never evicted
    uint64_t learnedMs;
  };
  std::map<uint32_t, Peer> peers_;
  std::array<uint8_t, 32> sigSeed_{};   // our Ed25519 seed, to sign SOS cancels
  std::map<uint32_t, uint16_t> sosCancelled_;   // verified cancels: source -> seq
  uint64_t sosCancelRepeatAt_ = 0;
  uint16_t sosCancelSeq_ = 0;
  std::vector<uint8_t> identBody_;  // signed once in setSigningKey
  uint64_t nextIdentAt_ = 0;        // periodic broadcast; 0 = not scheduled yet
  uint64_t identRepeatAt_ = 0;      // second copy of an announcement; 0 = none
  uint64_t identReplyAt_ = 0;       // broadcast answering a request; 0 = none
  uint64_t lastIdentT_ = 0;
  bool identSent_ = false;
  std::map<uint32_t, uint64_t> identWant_;    // neighbor -> when to ask for its IDENT
  std::map<uint32_t, uint64_t> identAsked_;   // neighbor -> last time we asked

  struct GroupChan { uint32_t id; std::array<uint8_t, 32> key; };
  std::vector<GroupChan> chans_;
  struct ChanFlood { TxPtr item; uint8_t dups; uint64_t t; };
  std::map<Key, ChanFlood> chanFlood_;   // pending relays of channel frames, for duplicate suppression
  struct ChanOwn { Packet pkt; TxPtr item; uint64_t sentAt; uint8_t resends; bool echoed; uint64_t created; };
  std::map<uint32_t, ChanOwn> chanOwn_;   // our channel frames by msg_id, until a relay is heard
  void chanResendTick(uint64_t now);

  std::map<uint32_t, SosEntry> sos_;   // by originator; newest seq only
  std::map<uint16_t, uint64_t> sosProbe_;   // neighbor we offered to -> when to ask for its beacon
  bool sosOn_ = false, sosEver_ = false;
  uint16_t sosSeq_ = 0;
  uint64_t sosLastTx_ = 0;
  bool sosEcho_ = false;        // heard a neighbor relay (or carry) one of our seqs since startSos
  uint8_t sosResends_ = 0;      // early re-sends of the current seq
  uint64_t sosResendAt_ = 0;    // 0 = none due
  TxPtr sosOwnTx_;              // our latest own SOS frame
  struct SosAckRepeat {
    Packet pkt;                 // same msg_id each time, so a copy that was heard is dropped
    uint16_t seq = 0;
    uint64_t at = 0;
    uint8_t left = 0;
  };
  std::map<uint32_t, SosAckRepeat> sosAckRepeat_;   // by SOS source; at most one per held SOS
  std::string sosText_;
  uint8_t sosBattery_ = 0xFF, sosAccuracy_ = 0xFF;
};

}  // namespace gw
