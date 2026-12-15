// GhostWave diagnostic payload codec (packet type Diag): the one-hop link
// ping (Probe / Hop) and the multi-hop traceroute (Trace / TraceBack, see
// docs/TRACEROUTE.md). Independent of transport and radio driver.
#pragma once
#include <cstddef>
#include <cstdint>
#include <vector>
namespace gw { namespace diag {
constexpr uint8_t kVersion = 1;
constexpr size_t kProbeBytes = 14;
constexpr size_t kHopBytes = 20;
constexpr uint8_t kMaxTtl = 15;
enum class Kind : uint8_t { Probe = 1, Reply = 2, Hop = 3, Trace = 4, TraceBack = 5 };
struct Probe {
  Kind kind = Kind::Probe;
  uint32_t token = 0;
  uint32_t origin = 0;
  uint32_t target = 0;
  uint8_t ttl = 1;
};
struct Hop {
  uint32_t token = 0;
  uint32_t node = 0;
  uint32_t previous = 0;
  int16_t rxRssiDbm = 0;
  int16_t rxSnrQuarterDb = 0;
  uint8_t direction = 0; // 0 forward, 1 reverse
  uint8_t hop = 0;
};
inline void put32(uint8_t* b, uint32_t x) { for(int i=0;i<4;++i)b[i]=static_cast<uint8_t>(x>>(8*i)); }
inline uint32_t get32(const uint8_t* b) { return uint32_t(b[0])|(uint32_t(b[1])<<8)|(uint32_t(b[2])<<16)|(uint32_t(b[3])<<24); }
inline void put16(uint8_t* b, int16_t x) { uint16_t u=static_cast<uint16_t>(x); b[0]=uint8_t(u); b[1]=uint8_t(u>>8); }
inline int16_t get16(const uint8_t* b) { return static_cast<int16_t>(uint16_t(b[0])|(uint16_t(b[1])<<8)); }
inline bool encodeProbe(const Probe& p, uint8_t* b, size_t n) {
  if (!b || n<kProbeBytes || !p.token || !p.origin || !p.target || !p.ttl || p.ttl>kMaxTtl ||
      (p.kind!=Kind::Probe && p.kind!=Kind::Reply)) return false;
  b[0]=kVersion; b[1]=static_cast<uint8_t>(p.kind); put32(b+2,p.token);
  put32(b+6,p.origin); put32(b+10,p.target); return true;
}
// TTL travels in the existing packet header (hopsLeft), not the probe payload.
inline bool decodeProbe(const uint8_t* b, size_t n, Probe& p) {
  if (!b || n!=kProbeBytes || b[0]!=kVersion || (b[1]!=1 && b[1]!=2)) return false;
  Probe v; v.kind=static_cast<Kind>(b[1]); v.token=get32(b+2);
  v.origin=get32(b+6); v.target=get32(b+10);
  if (!v.token || !v.origin || !v.target) return false;
  p=v; return true;
}
inline bool encodeHop(const Hop& h, uint8_t* b, size_t n) {
  if (!b || n<kHopBytes || !h.token || !h.node || h.direction>1 || h.hop>kMaxTtl) return false;
  b[0]=kVersion; b[1]=static_cast<uint8_t>(Kind::Hop);
  put32(b+2,h.token); put32(b+6,h.node); put32(b+10,h.previous);
  put16(b+14,h.rxRssiDbm); put16(b+16,h.rxSnrQuarterDb);
  b[18]=h.direction; b[19]=h.hop; return true;
}
inline bool decodeHop(const uint8_t* b, size_t n, Hop& h) {
  if (!b || n!=kHopBytes || b[0]!=kVersion || b[1]!=3 || b[18]>1 || b[19]>kMaxTtl) return false;
  Hop v; v.token=get32(b+2); v.node=get32(b+6); v.previous=get32(b+10);
  v.rxRssiDbm=get16(b+14); v.rxSnrQuarterDb=get16(b+16);
  v.direction=b[18]; v.hop=b[19];
  if (!v.token || !v.node) return false;
  h=v; return true;
}

// ---------------------------------------------------------------- traceroute --
// The probe collects the path as it goes: each relay appends its node ID and
// how well it heard the previous transmitter. The target appends its own
// record and answers once with a TraceBack carrying that forward list; the
// TraceBack collects the way back the same way. Every reading is taken by the
// node that received the frame; nothing is inferred.
//
//   0 version | 1 kind | 2 token(4) | 6 origin(4) | 10 target(4)
//   14 forward count | forward records...
//   TraceBack only: back count | back records...
//
// Version 1 records: id 4 | rssi int8 dBm (5 bytes).
// Version 2 records: id 4 | rssi int8 dBm | snr int8 quarter-dB (6 bytes);
// kSnrUnknown when that radio gave no SNR. Relays and targets keep the
// version of the frame they received, so a version 1 trace from older
// firmware is still relayed and answered. An older target cannot decode a
// version 2 probe: that trace goes unanswered.
constexpr size_t kTraceHeader = 14;
constexpr uint8_t kTraceV1 = 1, kTraceV2 = 2;
constexpr int8_t kSnrUnknown = -128;
inline size_t traceRecord(uint8_t version) { return version == kTraceV2 ? 6 : 5; }
// Forward records (relays + the target) and back records (relays) together
// fit a 128-byte frame's 105 payload bytes:
//   version 1: 14 + 2 + 5 * (8 + 7) = 91;  version 2: 14 + 2 + 6 * (8 + 6) = 100.
constexpr uint8_t kMaxTraceHops = 8;
// Relays on the way back; the origin adds its own reading locally.
inline size_t maxTraceBack(uint8_t version) { return version == kTraceV2 ? kMaxTraceHops - 2 : kMaxTraceHops - 1; }

struct TraceHop {
  uint32_t node = 0;
  int8_t rssiDbm = 0;              // how strongly `node` heard the frame it received
  int8_t snrQdb = kSnrUnknown;     // and its SNR, quarter-dB (version 2 only)
};
struct Trace {
  uint8_t version = kTraceV2;
  Kind kind = Kind::Trace;
  uint32_t token = 0, origin = 0, target = 0;
  std::vector<TraceHop> forward, back;
};

inline int8_t clampDbm(int dbm) { return static_cast<int8_t>(dbm < -128 ? -128 : dbm > 127 ? 127 : dbm); }
// SNR in dB to quarter-dB, -31.75..+31.75; NaN (no reading) is kSnrUnknown.
inline int8_t snrQuarterDb(float db) {
  if (!(db == db)) return kSnrUnknown;
  const float q = db * 4.f;
  return static_cast<int8_t>(q <= -127.f ? -127 : q >= 127.f ? 127 : static_cast<int>(q + (q < 0 ? -0.5f : 0.5f)));
}

inline size_t traceSize(const Trace& t) {
  const size_t r = traceRecord(t.version);
  return kTraceHeader + 1 + r * t.forward.size() + (t.kind == Kind::TraceBack ? 1 + r * t.back.size() : 0);
}

// Returns the encoded length, 0 if invalid or too big for `n`.
inline size_t encodeTrace(const Trace& t, uint8_t* b, size_t n) {
  if (!b || !t.token || !t.origin || !t.target || t.origin == t.target) return 0;
  if (t.version != kTraceV1 && t.version != kTraceV2) return 0;
  if (t.kind != Kind::Trace && t.kind != Kind::TraceBack) return 0;
  if (t.forward.size() > kMaxTraceHops || t.back.size() > maxTraceBack(t.version)) return 0;
  if (t.kind == Kind::Trace && !t.back.empty()) return 0;
  if (t.kind == Kind::TraceBack && t.forward.empty()) return 0;   // the target's own record at least
  const size_t len = traceSize(t);
  if (n < len) return 0;
  const size_t rec = traceRecord(t.version);
  b[0] = t.version;
  b[1] = static_cast<uint8_t>(t.kind);
  put32(b + 2, t.token);
  put32(b + 6, t.origin);
  put32(b + 10, t.target);
  size_t o = kTraceHeader;
  auto list = [&](const std::vector<TraceHop>& v) {
    b[o++] = static_cast<uint8_t>(v.size());
    for (const TraceHop& h : v) {
      put32(b + o, h.node);
      b[o + 4] = static_cast<uint8_t>(h.rssiDbm);
      if (rec == 6) b[o + 5] = static_cast<uint8_t>(h.snrQdb);
      o += rec;
    }
  };
  list(t.forward);
  if (t.kind == Kind::TraceBack) list(t.back);
  return o;
}

inline bool decodeTrace(const uint8_t* b, size_t n, Trace& t) {
  if (!b || n < kTraceHeader + 1 || (b[0] != kTraceV1 && b[0] != kTraceV2) || (b[1] != 4 && b[1] != 5)) return false;
  Trace v;
  v.version = b[0];
  v.kind = static_cast<Kind>(b[1]);
  v.token = get32(b + 2);
  v.origin = get32(b + 6);
  v.target = get32(b + 10);
  if (!v.token || !v.origin || !v.target || v.origin == v.target) return false;
  const size_t rec = traceRecord(v.version);
  size_t o = kTraceHeader;
  auto list = [&](std::vector<TraceHop>& out, size_t max) {
    if (o >= n) return false;
    const size_t c = b[o++];
    if (c > max || n - o < c * rec) return false;
    for (size_t i = 0; i < c; ++i, o += rec) {
      TraceHop h;
      h.node = get32(b + o);
      h.rssiDbm = static_cast<int8_t>(b[o + 4]);
      if (rec == 6) h.snrQdb = static_cast<int8_t>(b[o + 5]);
      if (!h.node) return false;
      out.push_back(h);
    }
    return true;
  };
  if (!list(v.forward, kMaxTraceHops)) return false;
  if (v.kind == Kind::TraceBack && (v.forward.empty() || !list(v.back, maxTraceBack(v.version)))) return false;
  if (o != n) return false;
  t = v;
  return true;
}
}} // namespace gw::diag
