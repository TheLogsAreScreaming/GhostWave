// Client link over the USB serial port (docs/CLIENT_PROTOCOL.md "USB serial"):
// the same frames as BLE, on the port the text console uses. pollSerial()
// hands every byte to feed(); the bytes that aren't part of a frame go on to
// the console. No pairing or PIN: a cable is physical access, and the console
// on the same port already controls the node.
#pragma once

#include <Arduino.h>

#include "ghostwave/client_handler.h"
#include "ghostwave/serial_link.h"

namespace gw {
namespace mcu {

class UsbLink : public gw::client::Transport {
 public:
  void attach(gw::client::Handler* h) { h_ = h; }

  // True if `b` is console typing; false if the link took it.
  bool feed(uint8_t b, uint64_t now) {
    using Out = gw::client::SerialSplitter::Out;
    switch (split_.feed(b, now)) {
      case Out::Console: return true;
      case Out::Held: return false;
      case Out::Frame: break;
    }
    if (session_.onFrame(now)) {
      conn_ = gw::client::Conn();
      conn_.peer = "usb";
      in_ = gw::client::FrameReader();
      Serial.println("USB app connected");
    }
    in_.push(split_.frame().data(), split_.frame().size());
    if (h_) h_->receive(conn_, in_, now);
    return false;
  }

  void poll(uint64_t now) {
    if (session_.open() && conn_.closing) {
      session_.close();
      Serial.println("USB app link closed");
    }
    if (session_.expired(now)) Serial.println("USB app quiet for a minute: link closed");
  }

  bool connected() const { return session_.open(); }
  // Mid-frame: the console should not act on what it has so far.
  bool inFrame() const { return split_.inFrame(); }

  // gw::client::Transport
  void write(gw::client::Conn&, const uint8_t* frame, size_t n) override {
    if (session_.open()) Serial.write(frame, n);
  }
  void forEachConn(const std::function<void(gw::client::Conn&)>& fn) override {
    if (session_.open()) fn(conn_);
  }
  // Hold events for the app while none is connected, as BLE does.
  bool holdEvents() const override { return true; }
  void log(const std::string& line) override { Serial.println(line.c_str()); }

 private:
  gw::client::Handler* h_ = nullptr;
  gw::client::SerialSplitter split_;
  gw::client::SerialSession session_;
  gw::client::Conn conn_;
  gw::client::FrameReader in_;
};

}  // namespace mcu
}  // namespace gw
