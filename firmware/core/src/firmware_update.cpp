#include "ghostwave/firmware_update.h"

#include <cstring>

#include "monocypher-ed25519.h"
#include "monocypher.h"

namespace gw {
namespace client {

namespace {
const char kSigTag[] = "ghostwave-fw-v1";
}

struct UpdateReceiver::Hash {
  crypto_sha512_ctx ctx;
};

UpdateReceiver::~UpdateReceiver() = default;

UpdateReceiver::UpdateReceiver(UpdateSink& sink, std::string marker, const uint8_t* releaseKey)
    : sink_(sink), marker_(std::move(marker)), hash_(new Hash) {
  if (releaseKey) {
    hasKey_ = true;
    std::memcpy(key_.data(), releaseKey, kKeySize);
  }
}

std::string UpdateReceiver::signedMessage(const std::string& marker, uint32_t size, const uint8_t sha512[kHashSize]) {
  std::string m(kSigTag);
  m += marker;
  for (int i = 0; i < 4; ++i) m.push_back(static_cast<char>(size >> (8 * i)));
  m.append(reinterpret_cast<const char*>(sha512), kHashSize);
  return m;
}

bool UpdateReceiver::active(uint64_t nowMs) const {
  return rep_.state == UpdateState::Receiving && nowMs - lastMs_ < kIdleMs;
}

void UpdateReceiver::fail(const std::string& why) {
  if (rep_.state == UpdateState::Receiving) sink_.abort();
  rep_.state = UpdateState::Failed;
  rep_.detail = why;
  owner_ = nullptr;
}

void UpdateReceiver::abort() {
  if (rep_.state == UpdateState::Receiving) sink_.abort();
  rep_ = UpdateReport{};
  owner_ = nullptr;
}

bool UpdateReceiver::begin(const void* owner, uint32_t size, const uint8_t* sha512, size_t shaLen,
                           const uint8_t* sig, size_t sigLen, uint64_t nowMs, std::string& err) {
  if (marker_.empty()) {
    err = "this node does not know its own board";
    return false;
  }
  if (rep_.state == UpdateState::Receiving && owner_ != owner && active(nowMs)) {
    err = "another app is sending an update";
    return false;
  }
  if (size < kMinBytes || size > sink_.maxBytes()) {
    err = size < kMinBytes ? "too small to be firmware" : "the image does not fit this board";
    return false;
  }
  if (shaLen != kHashSize) {
    err = "sha512 must be 64 bytes";
    return false;
  }
  if (hasKey_) {
    if (sigLen != kSigSize) {
      err = "this node only takes signed firmware";
      return false;
    }
    const std::string m = signedMessage(marker_, size, sha512);
    if (crypto_ed25519_check(sig, key_.data(), reinterpret_cast<const uint8_t*>(m.data()), m.size()) != 0) {
      err = "the firmware signature is not valid";
      return false;
    }
  }
  if (rep_.state == UpdateState::Receiving) sink_.abort();
  rep_ = UpdateReport{};
  owner_ = nullptr;
  if (!sink_.begin(size, err)) {
    if (err.empty()) err = "could not start writing";
    return false;
  }
  std::memcpy(want_.data(), sha512, kHashSize);
  crypto_sha512_init(&hash_->ctx);
  tail_.clear();
  markerSeen_ = false;
  owner_ = owner;
  lastMs_ = nowMs;
  rep_.state = UpdateState::Receiving;
  rep_.size = size;
  return true;
}

void UpdateReceiver::scan(const uint8_t* p, size_t n) {
  if (markerSeen_) return;
  tail_.append(reinterpret_cast<const char*>(p), n);
  if (tail_.find(marker_) != std::string::npos) {
    markerSeen_ = true;
    tail_.clear();
    return;
  }
  // Keep only what could still start a match.
  const size_t keep = marker_.size() - 1;
  if (tail_.size() > keep) tail_.erase(0, tail_.size() - keep);
}

bool UpdateReceiver::data(const void* owner, uint32_t offset, const uint8_t* p, size_t n, uint64_t nowMs) {
  if (rep_.state != UpdateState::Receiving) return false;
  if (!active(nowMs)) {
    fail("the update stopped arriving");
    return false;
  }
  if (owner != owner_) return false;
  if (offset != rep_.nextOffset) return false;   // the report says where to resume
  if (n == 0 || n > kMaxData || n > rep_.size - rep_.nextOffset) {
    fail("a part of the update had the wrong length");
    return false;
  }
  std::string err;
  if (!sink_.write(p, n, err)) {
    fail(err.empty() ? "writing to flash failed" : err);
    return false;
  }
  crypto_sha512_update(&hash_->ctx, p, n);
  scan(p, n);
  rep_.nextOffset += static_cast<uint32_t>(n);
  lastMs_ = nowMs;
  return true;
}

bool UpdateReceiver::end(const void* owner, uint64_t nowMs) {
  if (rep_.state != UpdateState::Receiving) return false;
  if (!active(nowMs)) {
    fail("the update stopped arriving");
    return false;
  }
  if (owner != owner_) return false;
  if (rep_.nextOffset != rep_.size) {
    fail("the update is incomplete");
    return false;
  }
  uint8_t got[kHashSize];
  crypto_sha512_final(&hash_->ctx, got);
  if (crypto_verify64(got, want_.data()) != 0) {
    fail("the firmware arrived damaged");
    return false;
  }
  if (!markerSeen_) {
    fail("this firmware is for a different board");
    return false;
  }
  std::string err;
  if (!sink_.commit(err)) {
    // commit() has already let go of the image; do not abort it twice.
    rep_.state = UpdateState::Failed;
    rep_.detail = err.empty() ? "the board refused the firmware" : err;
    owner_ = nullptr;
    return false;
  }
  rep_.state = UpdateState::Done;
  owner_ = nullptr;
  return true;
}

}  // namespace client
}  // namespace gw
