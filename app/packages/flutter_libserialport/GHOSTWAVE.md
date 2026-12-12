# Desktop-only copy of flutter_libserialport 0.6.0

From pub.dev (MIT, J-P Nurmi), unchanged except:

- the `android/` plugin is removed, with its entry in `pubspec.yaml`. Its Gradle build uses
  `jcenter()`, which Gradle 9 no longer has, and Android reaches USB radios through `usb_serial`
  instead (Android apps can't open serial device files).
- `example/` and `doc/` are left out.
- macOS: libserialport is compiled into this plugin's own framework from `macos/libserialport/`
  (`serialport.c`, `timing.c`, `macosx.c`, the two headers, copied from `third_party/`, plus a
  hand-written `config.h`), instead of the upstream `libserialport` CocoaPod, which clones a git
  server during `pod install` and broke there. The Swift plugin points `LIBSERIALPORT_PATH` at
  `flutter_libserialport.framework/flutter_libserialport`.

The bundled `third_party/libserialport` is LGPL-3.0 (see its `COPYING`). It is built as a separate
shared library (inside the plugin's framework on macOS, a DLL on Windows, a `.so` on Linux) and loaded at run time, as
the LGPL allows; replacing that file replaces the library.

Used by `lib/src/link/usb_serial_platform.dart` on macOS, Windows and Linux.
