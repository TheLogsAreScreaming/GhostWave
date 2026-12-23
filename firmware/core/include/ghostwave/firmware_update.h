// Receiving a firmware image over the client link (docs/CLIENT_PROTOCOL.md
// §11, protocol 1.21): the session, the order of the bytes, and every check
// made before the new image may be selected. Where the bytes go is the
// board's business (UpdateSink): on ESP32 the spare firmware slot.
//
// Portable: no I/O and no OS calls, so the host tests cover all of it.
#pragma once

#include <array>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <string>

namespace gw {
namespace client {

// Where an image is written. Nothing here may touch the running firmware:
// commit() only selects the new image for the next start.
class UpdateSink {
 public:
  virtual ~UpdateSink() = default;
  // The largest image that fits, in bytes.
  virtual uint32_t maxBytes() const = 0;
  // Starts a new image of `size` bytes, dropping any earlier one.
  virtual bool begin(uint32_t size, std::string& err) = 0;
  // The next bytes, in order.
  virtual bool write(const uint8_t* p, size_t n, std::string& err) = 0;
  // Every byte is written: checks the stored image as the boot loader would
  // and selects it for the next start.
  virtual bool commit(std::string& err) = 0;
  // Drops what was written.
  virtual void abort() = 0;
};

enum class UpdateState : uint32_t { Idle = 0, Receiving = 1, Done = 2, Failed = 3 };

struct UpdateReport {
  UpdateState state = UpdateState::Idle;
  uint32_t nextOffset = 0, size = 0;
  std::string detail;   // Failed: why
};

class UpdateReceiver {
 public:
  // One UpdateData carries at most this much. With the frame header, the
  // request ID and the offset it stays under the 180-byte frame (§2).
  static constexpr uint32_t kMaxData = 144;
  // UpdateData frames between two answers. Eight full frames are 1.4 KB, under
  // the 2 KB a BLE node buffers before it parses (§9).
  static constexpr uint32_t kWindow = 8;
  // A session with no frame for this long is dropped.
  static constexpr uint64_t kIdleMs = 60000;
  // Smaller than any real firmware; stops a stray request erasing a slot.
  static constexpr uint32_t kMinBytes = 64 * 1024;
  static constexpr size_t kHashSize = 64, kSigSize = 64, kKeySize = 32;

  // `marker` must appear in the image: "ghostwave-<board> ", so an image
  // built for another board is refused. `releaseKey` (32 bytes, Ed25519) makes
  // a signature compulsory; null accepts any image that passes the other
  // checks from an app that is already trusted with this link.
  UpdateReceiver(UpdateSink& sink, std::string marker, const uint8_t* releaseKey = nullptr);
  ~UpdateReceiver();
  UpdateReceiver(const UpdateReceiver&) = delete;
  UpdateReceiver& operator=(const UpdateReceiver&) = delete;

  uint32_t maxBytes() const { return sink_.maxBytes(); }
  bool signatureRequired() const { return hasKey_; }
  // Receiving, and not idle for too long.
  bool active(uint64_t nowMs) const;
  // Whose session it is (the connection that sent UpdateBegin), or null.
  const void* owner() const { return owner_; }

  // False (and `err` set) if the request itself is wrong and no session
  // starts. A running session of the same owner is replaced.
  bool begin(const void* owner, uint32_t size, const uint8_t* sha512, size_t shaLen, const uint8_t* sig,
             size_t sigLen, uint64_t nowMs, std::string& err);
  // False if the bytes were not written (wrong owner, wrong offset, bad
  // length, no session); report() then says where to resume or why it failed.
  bool data(const void* owner, uint32_t offset, const uint8_t* p, size_t n, uint64_t nowMs);
  // True once the image is checked and selected. False: report() says why.
  bool end(const void* owner, uint64_t nowMs);
  // Drops the session, whoever owns it.
  void abort();

  UpdateReport report() const { return rep_; }

  // What a release signature covers: "ghostwave-fw-v1" || marker || size (4
  // bytes, little endian) || SHA-512 of the image.
  static std::string signedMessage(const std::string& marker, uint32_t size, const uint8_t sha512[kHashSize]);

 private:
  void fail(const std::string& why);
  void scan(const uint8_t* p, size_t n);

  UpdateSink& sink_;
  std::string marker_;
  bool hasKey_ = false;
  std::array<uint8_t, kKeySize> key_{};
  const void* owner_ = nullptr;
  uint64_t lastMs_ = 0;
  std::array<uint8_t, kHashSize> want_{};
  struct Hash;                // the running SHA-512, kept out of this header
  std::unique_ptr<Hash> hash_;
  std::string tail_;          // the last bytes seen, for a marker split over two frames
  bool markerSeen_ = false;
  UpdateReport rep_;
};

}  // namespace client
}  // namespace gw
