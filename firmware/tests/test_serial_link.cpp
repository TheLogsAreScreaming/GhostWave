// Host tests for the USB serial client link (core/include/ghostwave/serial_link.h):
// console text and frames split apart on one port, sessions that start on the
// first frame and end when idle, and one handler serving two transports.
#include <cstdio>
#include <string>
#include <vector>

#include "ghostwave/client_proto.h"
#include "ghostwave/serial_link.h"

using namespace gw::client;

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

namespace {

Bytes helloFrame() {
  ToRadio m;
  m.reqId = 1;
  m.kind = ToKind::Hello;
  m.protocolVersion = 1;
  m.clientName = "app";
  Bytes f;
  frameTo(m, f);
  return f;
}

// Runs `in` through a splitter: the console text and the frames it gave.
struct Split {
  std::string console;
  std::vector<Bytes> frames;
};
Split run(SerialSplitter& s, const Bytes& in, uint64_t now = 0) {
  Split out;
  for (uint8_t b : in) {
    switch (s.feed(b, now)) {
      case SerialSplitter::Out::Console: out.console += static_cast<char>(b); break;
      case SerialSplitter::Out::Frame: out.frames.push_back(s.frame()); break;
      case SerialSplitter::Out::Held: break;
    }
  }
  return out;
}
Bytes bytes(const std::string& s) { return Bytes(s.begin(), s.end()); }
Bytes cat(std::initializer_list<Bytes> parts) {
  Bytes v;
  for (const auto& p : parts) v.insert(v.end(), p.begin(), p.end());
  return v;
}

void testConsoleAndFramesApart() {
  SerialSplitter s;
  const Bytes f = helloFrame();
  auto r = run(s, cat({bytes("status\n"), f, bytes("nodes\n"), f}));
  CHECK(r.console == "status\nnodes\n");
  CHECK(r.frames.size() == 2 && r.frames[0] == f && r.frames[1] == f);
  // the frame decodes as the Hello it was
  FrameReader in;
  in.push(r.frames[0].data(), r.frames[0].size());
  uint8_t ver;
  Bytes body;
  ToRadio m;
  CHECK(in.next(ver, body) == FrameReader::Result::Frame && decodeTo(body.data(), body.size(), m) &&
        m.kind == ToKind::Hello && m.clientName == "app");
}

void testFrameWithNewlinesInside() {
  // a body byte of '\n' must not end a console line or leak out
  ToRadio m;
  m.reqId = 10;   // 0x0A on the wire
  m.kind = ToKind::GetStatus;
  Bytes f;
  frameTo(m, f);
  bool hasNl = false;
  for (size_t i = 4; i < f.size(); ++i) hasNl = hasNl || f[i] == '\n';
  CHECK(hasNl);
  SerialSplitter s;
  auto r = run(s, f);
  CHECK(r.console.empty() && r.frames.size() == 1);
}

void testStrayMagicAndBadLength() {
  SerialSplitter s;
  // 0x94 then a console byte: the 0x94 goes, the byte is typed
  auto r = run(s, Bytes{0x94, 'h', 'i', '\n'});
  CHECK(r.console == "hi\n" && r.frames.empty());
  // a header announcing 0 or too long is swallowed; the console carries on
  r = run(s, cat({Bytes{0x94, 0xC3, 0x00, 0x00}, bytes("ok\n")}));
  CHECK(r.console == "ok\n" && r.frames.empty() && s.badHeaders() == 1);
  r = run(s, cat({Bytes{0x94, 0xC3, 0xC1, 0x00}, bytes("ok\n")}));   // 193
  CHECK(r.console == "ok\n" && s.badHeaders() == 2);
  // 192 (a sealed frame's limit) is allowed
  Bytes big{0x94, 0xC3, 0xC0, 0x00};
  big.resize(4 + 192, 0x41);
  r = run(s, big);
  CHECK(r.frames.size() == 1 && r.frames[0].size() == 196);
}

void testStalledFrameReleasesConsole() {
  SerialSplitter s;
  const Bytes f = helloFrame();
  run(s, Bytes(f.begin(), f.begin() + 6), 1000);   // half a frame, then nothing
  CHECK(s.inFrame());
  auto r = run(s, bytes("help\n"), 1000 + SerialSplitter::kStallMs + 1);
  CHECK(r.console == "help\n" && !s.inFrame());
  // and a whole frame still works after
  r = run(s, f, 5000);
  CHECK(r.frames.size() == 1);
}

void testSession() {
  SerialSession s;
  CHECK(!s.open());
  CHECK(s.onFrame(1000));     // first frame opens it
  CHECK(!s.onFrame(2000));    // later ones don't
  CHECK(!s.expired(2000 + SerialSession::kIdleMs - 1));
  CHECK(s.expired(2000 + SerialSession::kIdleMs));
  CHECK(!s.open() && !s.expired(999999));
  CHECK(s.onFrame(999999));   // the app came back: a new session
  s.close();
  CHECK(!s.open());
  // the loop's clock reading can be a little older than the frame's: not idle
  SerialSession t;
  CHECK(t.onFrame(5000));
  CHECK(!t.expired(4990));
  CHECK(t.open());
  // nor does an older reading stall a frame in progress
  SerialSplitter sp;
  const Bytes f = helloFrame();
  run(sp, Bytes(f.begin(), f.begin() + 6), 5000);
  CHECK(run(sp, Bytes(f.begin() + 6, f.end()), 4990).frames.size() == 1);
}

struct Part : Transport {
  Conn conn;
  bool open = false, hold = false;
  Bytes out;
  void write(Conn& c, const uint8_t* f, size_t n) override {
    if (&c == &conn) out.insert(out.end(), f, f + n);
  }
  void forEachConn(const std::function<void(Conn&)>& fn) override {
    if (open) fn(conn);
  }
  bool holdEvents() const override { return hold; }
};

void testMux() {
  Part ble, usb;
  TransportMux mux;
  mux.add(&ble);
  mux.add(&usb);
  mux.add(nullptr);
  int n = 0;
  mux.forEachConn([&](Conn&) { ++n; });
  CHECK(n == 0);
  ble.open = usb.open = true;
  mux.forEachConn([&](Conn&) { ++n; });
  CHECK(n == 2);
  const uint8_t a[] = {1, 2}, b[] = {3};
  mux.write(usb.conn, b, 1);
  mux.write(ble.conn, a, 2);
  CHECK(ble.out == Bytes({1, 2}) && usb.out == Bytes({3}));
  usb.open = false;   // a closed connection gets nothing
  mux.write(usb.conn, b, 1);
  CHECK(usb.out.size() == 1);
  CHECK(!mux.holdEvents());
  usb.hold = true;
  CHECK(mux.holdEvents());
}

}  // namespace

int main() {
  testConsoleAndFramesApart();
  testFrameWithNewlinesInside();
  testStrayMagicAndBadLength();
  testStalledFrameReleasesConsole();
  testSession();
  testMux();
  std::printf("serial link: %d passed, %d failed\n", g_pass, g_fail);
  return g_fail ? 1 : 0;
}
