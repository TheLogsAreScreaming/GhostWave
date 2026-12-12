// Client link over a USB serial port (docs/CLIENT_PROTOCOL.md "USB serial").
//
// The port is shared with the text console, so incoming bytes are split: a
// frame starts with the magic 0x94 0xC3, which no console line contains, and
// its length prefix says where it ends; everything else is console typing.
// Outgoing frames and log lines share the port too: the app's FrameReader
// skips the text between frames.
//
// TransportMux lets one Handler serve several transports (BLE and USB at once).
//
// Portable: no I/O. Header only.
#pragma once

#include <cstddef>
#include <cstdint>
#include <functional>
#include <string>
#include <vector>

#include "ghostwave/client_handler.h"
#include "ghostwave/client_proto.h"

namespace gw {
namespace client {

// Splits one incoming byte stream into console bytes and whole frames.
class SerialSplitter {
 public:
  // The longest body a frame may announce: a sealed frame (§7) reaches 192.
  static constexpr size_t kMaxLen = 192;
  // A frame that stops arriving for this long is dropped, so the console
  // isn't stuck behind a half frame.
  static constexpr uint64_t kStallMs = 1000;

  enum class Out { Console, Held, Frame };

  // Feeds one byte. Console: pass `b` to the console. Held: part of a frame,
  // nothing to do yet. Frame: a whole frame (header included) is in frame().
  Out feed(uint8_t b, uint64_t nowMs) {
    if (state_ != State::Idle && nowMs > lastMs_ && nowMs - lastMs_ > kStallMs) state_ = State::Idle;
    lastMs_ = nowMs;
    switch (state_) {
      case State::Idle:
        if (b != kMagic0) return Out::Console;
        buf_.assign(1, b);
        state_ = State::Magic;
        return Out::Held;
      case State::Magic:
        if (b != kMagic1) {
          // 0x94 alone is never console text (not ASCII): drop it, then
          // treat this byte afresh.
          state_ = State::Idle;
          return feed(b, nowMs);
        }
        buf_.push_back(b);
        state_ = State::Len0;
        return Out::Held;
      case State::Len0:
        buf_.push_back(b);
        len_ = b;
        state_ = State::Len1;
        return Out::Held;
      case State::Len1:
        buf_.push_back(b);
        len_ |= static_cast<size_t>(b) << 8;
        if (len_ == 0 || len_ > kMaxLen) {
          ++bad_;
          state_ = State::Idle;
          return Out::Held;   // a bad header is swallowed, not typed
        }
        state_ = State::Body;
        return Out::Held;
      case State::Body:
        buf_.push_back(b);
        if (buf_.size() < kFrameHeader + len_) return Out::Held;
        state_ = State::Idle;
        return Out::Frame;
    }
    return Out::Console;
  }

  // The frame from the last Out::Frame.
  const Bytes& frame() const { return buf_; }
  // Frames dropped for a bad length.
  size_t badHeaders() const { return bad_; }
  // In the middle of a frame (the console should not echo or act yet).
  bool inFrame() const { return state_ != State::Idle; }

 private:
  enum class State { Idle, Magic, Len0, Len1, Body };
  State state_ = State::Idle;
  Bytes buf_;
  size_t len_ = 0;
  size_t bad_ = 0;
  uint64_t lastMs_ = 0;
};

// The app side of a serial port has no connect or disconnect the node can
// see, so a session starts with the first frame and ends after kIdleMs with
// none (the app pings every 15 s) or when the handler closes it.
class SerialSession {
 public:
  static constexpr uint64_t kIdleMs = 60000;

  // Feeds a whole frame. True if this frame opened a new session (the caller
  // resets the connection state first).
  bool onFrame(uint64_t nowMs) {
    lastRx_ = nowMs;
    if (open_) return false;
    open_ = true;
    return true;
  }
  // True once if the session just timed out. `nowMs` may be a little behind
  // the time of the last frame (the main loop reads the clock before the
  // serial port does): that is not idle.
  bool expired(uint64_t nowMs) {
    if (!open_ || nowMs < lastRx_ || nowMs - lastRx_ < kIdleMs) return false;
    open_ = false;
    return true;
  }
  void close() { open_ = false; }
  bool open() const { return open_; }

 private:
  bool open_ = false;
  uint64_t lastRx_ = 0;
};

// Several transports behind one Handler. A write goes to the transport that
// owns the connection.
class TransportMux : public Transport {
 public:
  void add(Transport* t) {
    if (t) parts_.push_back(t);
  }

  void write(Conn& c, const uint8_t* frame, size_t n) override {
    for (Transport* t : parts_) {
      bool mine = false;
      t->forEachConn([&](Conn& x) { mine = mine || &x == &c; });
      if (mine) {
        t->write(c, frame, n);
        return;
      }
    }
  }
  void forEachConn(const std::function<void(Conn&)>& fn) override {
    for (Transport* t : parts_) t->forEachConn(fn);
  }
  bool holdEvents() const override {
    for (Transport* t : parts_)
      if (t->holdEvents()) return true;
    return false;
  }
  void log(const std::string& line) override {
    if (!parts_.empty()) parts_.front()->log(line);
  }

 private:
  std::vector<Transport*> parts_;
};

}  // namespace client
}  // namespace gw
