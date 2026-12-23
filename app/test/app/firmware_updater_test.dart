// The whole update from the app's side: find the release, download and check
// it, send it, and judge which firmware the radio comes back running.
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/app/firmware_updater.dart';
import 'package:ghostwave_app/src/app/mesh_controller.dart';
import 'package:ghostwave_app/src/app/providers.dart';
import 'package:ghostwave_app/src/data/firmware_update.dart';
import 'package:ghostwave_app/src/data/mesh_store.dart';
import 'package:ghostwave_app/src/gen/ghostwave.pb.dart' as pb;
import 'package:shared_preferences/shared_preferences.dart';

import '../data/firmware_update_test.dart' show flashImage, release;
import '../data/zip_reader_test.dart' show zipOf;
import '../link/fake_node.dart';
import '../support/history_keys.dart';
import '../support/updating_node.dart';
import '../support/wait.dart';
import 'mesh_controller_test.dart' show settle;

const tag = 'fw-heltec_v3-v0.1.0-dev.23+build.bbbbbbbbbbbb';

/// A whole-flash image whose firmware names [board], as a real build does.
Uint8List mergedFor(String board, {String version = '0.1.0-dev.23'}) {
  final m = flashImage(segments: const [70000, 37]);
  m.setAll(0x10000 + 24 + 8 + 100, 'ghostwave-$board $version\u0000'.codeUnits);
  return m;
}

/// An installer ZIP for [merged]; [sums] replaces the checksum list.
Uint8List installer(Uint8List merged, {String? sums}) => zipOf({
  'SHA256SUMS': (sums ?? '${sha256.convert(merged)}  firmware-merged.bin\n').codeUnits,
  'firmware-merged.bin': merged,
  'install.json': '{}'.codeUnits,
});

class FakeSource implements FirmwareSource {
  FakeSource(this.zip, {this.list});

  Uint8List zip;
  List<Object?>? list;
  Object? fail;
  int downloads = 0;

  @override
  Future<List<Object?>> releases() async {
    if (fail != null) throw fail!;
    return list ?? [release(tag, size: zip.length, digest: 'sha256:${sha256.convert(zip)}')];
  }

  @override
  Future<Uint8List> download(FirmwareRelease r, void Function(int, int) onProgress) async {
    downloads++;
    if (fail != null) throw fail!;
    onProgress(zip.length ~/ 2, zip.length);
    onProgress(zip.length, zip.length);
    return zip;
  }
}

void main() {
  late Directory dir;
  late ProviderContainer c;
  late FakeSource source;

  Future<void> start(FakeNode node, {Uint8List? zip}) async {
    dir = await Directory.systemTemp.createTemp('gwapp-fwupdate.');
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    source = FakeSource(zip ?? installer(mergedFor('heltec_v3')));
    c = ProviderContainer(
      overrides: [
        sharedPrefsProvider.overrideWithValue(prefs),
        meshStoreProvider.overrideWithValue(MeshStore(dir, testHistoryKeys)),
        firmwareSourceProvider.overrideWithValue(source),
      ],
    );
    c.listen(meshProvider, (_, _) {});
    c.listen(firmwareUpdateProvider, (_, _) {});
    c.listen(nodeInfoProvider, (_, _) {});
    c.read(nodeLinkProvider).connect(node);
    await settle();
  }

  tearDown(() async {
    c.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    if (dir.existsSync()) await dir.delete(recursive: true);
  });

  FirmwareUpdateState state() => c.read(firmwareUpdateProvider);
  FirmwareUpdateController ctl() => c.read(firmwareUpdateProvider.notifier);

  test('finds a newer release, installs it, and reports the radio came back on it', () async {
    final u = UpdatingNode();
    await start(u.node);
    await ctl().check();
    final found = state() as FirmwareAvailable;
    expect(found.running, '0.1.0-dev.22');
    expect(found.release.version, '0.1.0-dev.23');

    await ctl().install(found.release);
    expect(state(), isA<FirmwareRestarting>());
    // exactly the firmware part of the release went over, nothing else of the flash image
    expect(u.accepted, firmwareFromFlashImage(mergedFor('heltec_v3')));
    expect(u.begun!.version, '0.1.0-dev.23');

    // the radio restarts into the new firmware and the app reconnects
    u.node.firmware = 'ghostwave-heltec_v3 0.1.0-dev.23';
    await u.node.last.drop();
    await settleUntil(() => state() is FirmwareUpdated, timeout: const Duration(seconds: 15));
    expect((state() as FirmwareUpdated).version, '0.1.0-dev.23');
  });

  test('says so when the radio comes back on its old firmware', () async {
    final u = UpdatingNode();
    await start(u.node);
    await ctl().check();
    await ctl().install((state() as FirmwareAvailable).release);
    expect(state(), isA<FirmwareRestarting>());
    await u.node.last.drop(); // restarts, new firmware fails, old one runs again
    await settleUntil(() => state() is FirmwareWentBack, timeout: const Duration(seconds: 15));
    expect((state() as FirmwareWentBack).running, '0.1.0-dev.22');
  });

  test('a radio already on the newest release is told so', () async {
    final u = UpdatingNode(firmware: 'ghostwave-heltec_v3 0.1.0-dev.23');
    await start(u.node);
    await ctl().check();
    expect(state(), isA<FirmwareUpToDate>());
    // and one on a newer build than anything published is not offered an older one
    await ctl().check();
    expect(u.begins, 0);
  });

  test('boards that can\'t take an update are told why, and nothing is downloaded', () async {
    final old = FakeNode()
      ..protocolMinor = 20
      ..firmware = 'ghostwave-heltec_v3 0.1.0-dev.20';
    await start(old);
    await ctl().check();
    expect((state() as FirmwareUpdateFailed).message, contains('too old'));
    expect(
      firmwareUpdateBlocker(pb.NodeInfo(firmware: 'ghostwave-rak4631 0.1.0-dev.23', protocolMinor: 21)),
      contains('USB'),
    );
    expect(
      firmwareUpdateBlocker(pb.NodeInfo(firmware: 'ghostwaved 0.3', protocolMinor: 21)),
      contains('not a radio board'),
    );
    expect(firmwareUpdateBlocker(null), isNotNull);
    expect(
      firmwareUpdateBlocker(
        pb.NodeInfo(firmware: 'ghostwave-heltec_v3 0.1.0-dev.22', protocolMinor: 21, updateMaxBytes: 1 << 20),
      ),
      isNull,
    );
    expect(source.downloads, 0);
  });

  test('a download that does not match the published checksum is never sent', () async {
    final u = UpdatingNode();
    await start(u.node);
    await ctl().check();
    final r = (state() as FirmwareAvailable).release;
    source.zip = installer(mergedFor('heltec_v3', version: '0.1.0-dev.99')); // not the file the release names
    await ctl().install(r);
    expect((state() as FirmwareUpdateFailed).message, contains('does not match the published file'));
    expect(u.begins, 0);
  });

  test('firmware for another board, a wrong inner checksum, or a damaged file is never sent', () async {
    final u = UpdatingNode();
    await start(u.node);
    FirmwareRelease rel(Uint8List zip) => newestFirmwareFor('heltec_v3', [release(tag, size: zip.length)])!;
    Future<String> tryZip(Uint8List zip) async {
      source.zip = zip;
      await ctl().install(rel(zip));
      final s = state() as FirmwareUpdateFailed;
      return s.message;
    }

    expect(await tryZip(installer(mergedFor('heltec_v4'))), contains('different board'));
    expect(
      await tryZip(installer(mergedFor('heltec_v3'), sums: '${'0' * 64}  firmware-merged.bin\n')),
      contains('checksum'),
    );
    expect(await tryZip(Uint8List.fromList(List.filled(5000, 7))), contains('damaged'));
    expect(await tryZip(zipOf({'readme.txt': 'hi'.codeUnits})), contains('no firmware'));
    u.node.updateMaxBytes = 1000;
    expect(u.begins, 0);
  });

  test('firmware bigger than the radio\'s spare slot is refused on the phone', () {
    final zip = installer(mergedFor('heltec_v3'));
    final r = newestFirmwareFor('heltec_v3', [release(tag, size: zip.length)])!;
    expect(
      () => firmwareImageFromInstaller(zip, r, maxBytes: 4096),
      throwsA(isA<FirmwareFileException>().having((e) => e.message, 'message', contains('too big'))),
    );
    expect(firmwareImageFromInstaller(zip, r, maxBytes: 1 << 20).length, greaterThan(70000));
  });

  test('no network: says so, and the radio is not touched', () async {
    final u = UpdatingNode();
    await start(u.node);
    source.fail = const SocketException('offline');
    await ctl().check();
    expect((state() as FirmwareUpdateFailed).message, contains('Check the phone is online'));
    expect(u.begins, 0);
  });

  test('a refusal from the radio is shown and the release can be tried again', () async {
    final u = UpdatingNode()..refuseBegin = pb.Error(code: pb.Error_Code.SEND_FAILED, detail: 'an SOS is running');
    await start(u.node);
    await ctl().check();
    final r = (state() as FirmwareAvailable).release;
    await ctl().install(r);
    final failed = state() as FirmwareUpdateFailed;
    expect(failed.message, contains('an SOS is running'));
    expect(failed.release, isNotNull);
    u.refuseBegin = null;
    await ctl().install(failed.release!);
    expect(state(), isA<FirmwareRestarting>());
  });
}
