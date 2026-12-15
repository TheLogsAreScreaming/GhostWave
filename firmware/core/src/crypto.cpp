#include "ghostwave/crypto.h"

#include <cstring>

#include "monocypher-ed25519.h"
#include "monocypher.h"

namespace gw {
namespace {

const char kIdentCtx[] = "ghostwave-ident-v1";
constexpr size_t kIdentCtxLen = sizeof kIdentCtx - 1;

// "ghostwave-ident-v1" || pub || name: what an IDENT signature covers
size_t identMsg(const uint8_t* pub, const uint8_t* name, size_t nameLen, uint8_t* out) {
  std::memcpy(out, kIdentCtx, kIdentCtxLen);
  std::memcpy(out + kIdentCtxLen, pub, kKeySize);
  if (nameLen) std::memcpy(out + kIdentCtxLen + kKeySize, name, nameLen);
  return kIdentCtxLen + kKeySize + nameLen;
}
constexpr size_t kIdentMsgMax = kIdentCtxLen + kKeySize + kIdentNameMax;

}  // namespace

void x25519Public(const uint8_t secret[kKeySize], uint8_t pub[kKeySize]) {
  crypto_x25519_public_key(pub, secret);
}

void ed25519Public(const uint8_t seed[kKeySize], uint8_t pub[kKeySize]) {
  uint8_t s[kKeySize], sk[64];
  std::memcpy(s, seed, kKeySize);   // crypto_ed25519_key_pair wipes its seed
  crypto_ed25519_key_pair(sk, pub, s);
  crypto_wipe(sk, sizeof sk);
}

void ed25519ToX25519(const uint8_t edPub[kKeySize], uint8_t xPub[kKeySize]) {
  crypto_eddsa_to_x25519(xPub, edPub);
}

void ed25519SecretToX25519(const uint8_t seed[kKeySize], uint8_t xSecret[kKeySize]) {
  uint8_t h[64];
  crypto_sha512(h, seed, kKeySize);
  std::memcpy(xSecret, h, kKeySize);   // X25519 clamps it the same way Ed25519 does
  crypto_wipe(h, sizeof h);
}

uint32_t nodeIdOf(const uint8_t edPub[kKeySize]) {
  uint8_t h[64];
  crypto_sha512(h, edPub, kKeySize);
  return h[0] | (h[1] << 8) | (h[2] << 16) | (static_cast<uint32_t>(h[3]) << 24);
}

// The PIN's generator: Elligator 2 on a hash of the PIN and this handshake's nonce.
static void linkGenerator(const std::string& pin, const uint8_t nonce[kPinNonceSize], uint8_t g[kKeySize]) {
  static const char kTag[] = "ghostwave-pake-v1";
  uint8_t len = static_cast<uint8_t>(pin.size()), h[64];
  crypto_sha512_ctx ctx;
  crypto_sha512_init(&ctx);
  crypto_sha512_update(&ctx, reinterpret_cast<const uint8_t*>(kTag), sizeof kTag - 1);
  crypto_sha512_update(&ctx, &len, 1);
  crypto_sha512_update(&ctx, reinterpret_cast<const uint8_t*>(pin.data()), pin.size());
  crypto_sha512_update(&ctx, nonce, kPinNonceSize);
  crypto_sha512_final(&ctx, h);
  crypto_elligator_map(g, h);
  crypto_wipe(h, sizeof h);
}

void linkShare(const std::string& pin, const uint8_t nonce[kPinNonceSize], const uint8_t secret[kKeySize],
               uint8_t share[kKeySize]) {
  uint8_t g[kKeySize];
  linkGenerator(pin, nonce, g);
  crypto_x25519(share, secret, g);
  crypto_wipe(g, sizeof g);
}

bool linkKeys(const uint8_t secret[kKeySize], const uint8_t theirShare[kKeySize], const uint8_t nonce[kPinNonceSize],
              const uint8_t serverShare[kKeySize], const uint8_t clientShare[kKeySize], LinkKeys& out) {
  static const char kInfo[] = "ghostwave-link-v1";
  static const char kConfirm[] = "ghostwave-link-confirm";
  static const uint8_t kZero[kKeySize] = {0};
  uint8_t shared[kKeySize], okm[64], tag[64];
  crypto_x25519(shared, secret, theirShare);
  if (crypto_verify32(shared, kZero) == 0) return false;
  uint8_t msg[sizeof kInfo - 1 + kPinNonceSize + 2 * kKeySize];
  std::memcpy(msg, kInfo, sizeof kInfo - 1);
  std::memcpy(msg + sizeof kInfo - 1, nonce, kPinNonceSize);
  std::memcpy(msg + sizeof kInfo - 1 + kPinNonceSize, serverShare, kKeySize);
  std::memcpy(msg + sizeof kInfo - 1 + kPinNonceSize + kKeySize, clientShare, kKeySize);
  crypto_sha512_hmac(okm, shared, kKeySize, msg, sizeof msg);
  crypto_sha512_hmac(tag, okm, sizeof okm, reinterpret_cast<const uint8_t*>(kConfirm), sizeof kConfirm - 1);
  std::memcpy(out.clientToNode, okm, kKeySize);
  std::memcpy(out.nodeToClient, okm + kKeySize, kKeySize);
  std::memcpy(out.confirm, tag, kPinProofSize);
  crypto_wipe(shared, sizeof shared);
  crypto_wipe(okm, sizeof okm);
  crypto_wipe(tag, sizeof tag);
  return true;
}

static void linkNonce(uint64_t seq, uint8_t nonce[12]) {
  std::memset(nonce, 0, 4);
  for (int i = 0; i < 8; ++i) nonce[4 + i] = static_cast<uint8_t>(seq >> (8 * i));
}

void linkSeal(const uint8_t key[kKeySize], uint64_t seq, const uint8_t* plain, size_t n, uint8_t* out) {
  uint8_t nonce[12];
  linkNonce(seq, nonce);
  crypto_aead_ctx ctx;
  crypto_aead_init_ietf(&ctx, key, nonce);
  crypto_aead_write(&ctx, out, out + n, nullptr, 0, plain, n);
  crypto_wipe(&ctx, sizeof ctx);
}

bool linkOpen(const uint8_t key[kKeySize], uint64_t seq, const uint8_t* sealed, size_t n, uint8_t* plain) {
  if (n < kLinkTagSize) return false;
  uint8_t nonce[12];
  linkNonce(seq, nonce);
  crypto_aead_ctx ctx;
  crypto_aead_init_ietf(&ctx, key, nonce);
  int bad = crypto_aead_read(&ctx, plain, sealed + n - kLinkTagSize, nullptr, 0, sealed, n - kLinkTagSize);
  crypto_wipe(&ctx, sizeof ctx);
  return !bad;
}

bool pinProofEqual(const uint8_t a[kPinProofSize], const uint8_t b[kPinProofSize]) {
  return crypto_verify32(a, b) == 0;
}

void beaconMac(const uint8_t key[kKeySize], const uint8_t* msg, size_t len, uint8_t out[kBeaconMacSize]) {
  uint8_t h[kBeaconMacSize];
  crypto_blake2b_keyed(h, sizeof h, key, kKeySize, msg, len);
  std::memcpy(out, h, sizeof h);
}

uint32_t groupChannelId(const uint8_t key[kKeySize]) {
  static const char kTag[] = "ghostwave-chan-v1";
  uint8_t msg[sizeof kTag - 1 + kKeySize], h[64];
  std::memcpy(msg, kTag, sizeof kTag - 1);
  std::memcpy(msg + sizeof kTag - 1, key, kKeySize);
  crypto_sha512(h, msg, sizeof msg);
  uint32_t id = h[0] | (h[1] << 8) | (h[2] << 16) | (static_cast<uint32_t>(h[3]) << 24);
  crypto_wipe(msg, sizeof msg);
  return id ? id : 1;
}

bool nodeIdUsable(uint32_t id) { return id != 0 && id != 0xFFFFFFFFu && (id & 0xFFFF) != 0; }

bool identBody(const uint8_t seed[kKeySize], const std::string& name, std::vector<uint8_t>& out) {
  if (name.size() > kIdentNameMax) return false;
  uint8_t s[kKeySize], sk[64], pub[kKeySize], msg[kIdentMsgMax], sig[kSigSize];
  std::memcpy(s, seed, kKeySize);
  crypto_ed25519_key_pair(sk, pub, s);
  size_t n = identMsg(pub, reinterpret_cast<const uint8_t*>(name.data()), name.size(), msg);
  crypto_ed25519_sign(sig, sk, msg, n);
  crypto_wipe(sk, sizeof sk);
  out.assign(pub, pub + kKeySize);
  out.insert(out.end(), sig, sig + kSigSize);
  out.insert(out.end(), name.begin(), name.end());
  return true;
}

bool identCheck(const std::vector<uint8_t>& body, uint32_t src, uint8_t edPub[kKeySize], std::string& name) {
  if (body.size() < kIdentFixed || body.size() > kIdentFixed + kIdentNameMax) return false;
  const uint8_t* pub = body.data();
  if (nodeIdOf(pub) != src || !nodeIdUsable(src)) return false;
  uint8_t msg[kIdentMsgMax];
  size_t nameLen = body.size() - kIdentFixed;
  size_t n = identMsg(pub, body.data() + kIdentFixed, nameLen, msg);
  if (crypto_ed25519_check(body.data() + kKeySize, pub, msg, n) != 0) return false;
  std::memcpy(edPub, pub, kKeySize);
  name.assign(body.begin() + kIdentFixed, body.end());
  return true;
}

namespace {
constexpr char kCancelCtx[] = "ghostwave-soscancel-v1";
constexpr size_t kCancelCtxLen = sizeof kCancelCtx - 1;
size_t cancelMsg(uint32_t src, uint16_t seq, uint8_t* out) {
  std::memcpy(out, kCancelCtx, kCancelCtxLen);
  for (int i = 0; i < 4; ++i) out[kCancelCtxLen + i] = static_cast<uint8_t>(src >> (8 * i));
  out[kCancelCtxLen + 4] = static_cast<uint8_t>(seq);
  out[kCancelCtxLen + 5] = static_cast<uint8_t>(seq >> 8);
  return kCancelCtxLen + 6;
}
}  // namespace

void sosCancelSign(const uint8_t seed[kKeySize], uint32_t src, uint16_t seq, uint8_t sig[kSigSize]) {
  uint8_t s[kKeySize], sk[64], pub[kKeySize], msg[kCancelCtxLen + 6];
  std::memcpy(s, seed, kKeySize);
  crypto_ed25519_key_pair(sk, pub, s);
  size_t n = cancelMsg(src, seq, msg);
  crypto_ed25519_sign(sig, sk, msg, n);
  crypto_wipe(sk, sizeof sk);
}

bool sosCancelCheck(const uint8_t edPub[kKeySize], uint32_t src, uint16_t seq, const uint8_t sig[kSigSize]) {
  uint8_t msg[kCancelCtxLen + 6];
  size_t n = cancelMsg(src, seq, msg);
  return crypto_ed25519_check(sig, edPub, msg, n) == 0;
}

namespace {
void le32(uint8_t* o, uint32_t v) {
  for (int i = 0; i < 4; ++i) o[i] = static_cast<uint8_t>(v >> (8 * i));
}
constexpr char kAckKeyCtx[] = "ghostwave-ack-key-v2";
constexpr char kAckCtx[] = "ghostwave-ack-v2";
constexpr size_t kAckCtxLen = sizeof kAckCtx - 1;
constexpr char kSosAckCtx[] = "ghostwave-sosack-v2";
constexpr size_t kSosAckCtxLen = sizeof kSosAckCtx - 1;
size_t sosAckMsg(uint32_t responder, uint32_t sosSrc, uint16_t seq, uint8_t* out) {
  std::memcpy(out, kSosAckCtx, kSosAckCtxLen);
  le32(out + kSosAckCtxLen, responder);
  le32(out + kSosAckCtxLen + 4, sosSrc);
  out[kSosAckCtxLen + 8] = static_cast<uint8_t>(seq);
  out[kSosAckCtxLen + 9] = static_cast<uint8_t>(seq >> 8);
  return kSosAckCtxLen + 10;
}
}  // namespace

void ackMac(const uint8_t key[kKeySize], uint32_t acker, uint32_t originator, uint32_t msgId,
            uint8_t out[kAckMacSize]) {
  // a subkey, so the DM / channel key itself only ever keys the AEAD
  uint8_t sub[kKeySize], msg[kAckCtxLen + 12];
  crypto_blake2b_keyed(sub, sizeof sub, key, kKeySize, reinterpret_cast<const uint8_t*>(kAckKeyCtx),
                       sizeof kAckKeyCtx - 1);
  std::memcpy(msg, kAckCtx, kAckCtxLen);
  le32(msg + kAckCtxLen, acker);
  le32(msg + kAckCtxLen + 4, originator);
  le32(msg + kAckCtxLen + 8, msgId);
  crypto_blake2b_keyed(out, kAckMacSize, sub, sizeof sub, msg, sizeof msg);
  crypto_wipe(sub, sizeof sub);
}

bool ackMacCheck(const uint8_t key[kKeySize], uint32_t acker, uint32_t originator, uint32_t msgId,
                 const uint8_t mac[kAckMacSize]) {
  uint8_t want[kAckMacSize];
  ackMac(key, acker, originator, msgId, want);
  uint8_t diff = 0;   // constant time
  for (size_t i = 0; i < kAckMacSize; ++i) diff |= static_cast<uint8_t>(want[i] ^ mac[i]);
  return diff == 0;
}

void sosAckSign(const uint8_t seed[kKeySize], uint32_t responder, uint32_t sosSrc, uint16_t seq,
                uint8_t sig[kSigSize]) {
  uint8_t s[kKeySize], sk[64], pub[kKeySize], msg[kSosAckCtxLen + 10];
  std::memcpy(s, seed, kKeySize);
  crypto_ed25519_key_pair(sk, pub, s);
  size_t n = sosAckMsg(responder, sosSrc, seq, msg);
  crypto_ed25519_sign(sig, sk, msg, n);
  crypto_wipe(sk, sizeof sk);
}

bool sosAckCheck(const uint8_t edPub[kKeySize], uint32_t responder, uint32_t sosSrc, uint16_t seq,
                 const uint8_t sig[kSigSize]) {
  uint8_t msg[kSosAckCtxLen + 10];
  size_t n = sosAckMsg(responder, sosSrc, seq, msg);
  return crypto_ed25519_check(sig, edPub, msg, n) == 0;
}

bool dmKey(const uint8_t mySecret[kKeySize], const uint8_t theirPub[kKeySize], uint8_t out[kKeySize]) {
  static const char kInfo[] = "ghostwave-dm-v1";
  constexpr size_t kInfoLen = sizeof kInfo - 1;
  uint8_t mine[kKeySize];
  x25519Public(mySecret, mine);
  uint8_t buf[3 * kKeySize + kInfoLen];
  crypto_x25519(buf, mySecret, theirPub);
  static const uint8_t kZero[kKeySize] = {0};
  bool ok = crypto_verify32(buf, kZero) != 0;
  bool mineFirst = std::memcmp(mine, theirPub, kKeySize) < 0;
  std::memcpy(buf + kKeySize, mineFirst ? mine : theirPub, kKeySize);
  std::memcpy(buf + 2 * kKeySize, mineFirst ? theirPub : mine, kKeySize);
  std::memcpy(buf + 3 * kKeySize, kInfo, kInfoLen);
  crypto_blake2b(out, kKeySize, buf, sizeof buf);
  crypto_wipe(buf, sizeof buf);
  if (!ok) crypto_wipe(out, kKeySize);
  return ok;
}

void wipe(void* p, size_t n) { crypto_wipe(p, n); }

}  // namespace gw
