/// Updating the connected radio's firmware from the app: find the newest
/// release for its board, download and check it, send it, and see which
/// firmware the radio comes back running.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/firmware_update.dart';
import '../data/zip_reader.dart';
import '../gen/ghostwave.pb.dart' as pb;
import '../link/firmware_transfer.dart';
import '../link/node_link.dart';
import 'providers.dart';

/// Where firmware releases come from.
abstract interface class FirmwareSource {
  /// Published releases, newest first, as decoded JSON.
  Future<List<Object?>> releases();

  /// The installer file of [release]. [onProgress] gets (bytes so far, total).
  Future<Uint8List> download(FirmwareRelease release, void Function(int got, int total) onProgress);
}

/// [FirmwareSource] over HTTPS from the public releases repository.
class GithubFirmwareSource implements FirmwareSource {
  /// Creates the source.
  const GithubFirmwareSource();

  static const _api = 'https://api.github.com/repos/TheLogsAreScreaming/GhostWave-Releases/releases';
  static const _agent = 'GhostWave-app (+https://github.com/TheLogsAreScreaming/GhostWave-Releases)';

  /// Pages of 100 releases to look through. Every board gets a release per
  /// firmware version, so the newest for one board is always near the top.
  static const _pages = 3;

  @override
  Future<List<Object?>> releases() async {
    final client = HttpClient()..userAgent = _agent;
    try {
      final all = <Object?>[];
      for (var page = 1; page <= _pages; page++) {
        final req = await client
            .getUrl(Uri.parse('$_api?per_page=100&page=$page'))
            .timeout(const Duration(seconds: 20));
        req.headers.set(HttpHeaders.acceptHeader, 'application/vnd.github+json');
        final res = await req.close().timeout(const Duration(seconds: 20));
        final body = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 40));
        if (res.statusCode == 403 || res.statusCode == 429) {
          throw const HttpException('The release server is busy. Try again in an hour.');
        }
        if (res.statusCode != 200) throw HttpException('The release server answered ${res.statusCode}.');
        final list = jsonDecode(body);
        if (list is! List) throw const HttpException('The release server sent something unexpected.');
        all.addAll(list);
        if (list.length < 100) break;
      }
      return all;
    } finally {
      client.close();
    }
  }

  @override
  Future<Uint8List> download(FirmwareRelease release, void Function(int got, int total) onProgress) async {
    final client = HttpClient()..userAgent = _agent;
    try {
      final req = await client.getUrl(release.url).timeout(const Duration(seconds: 20));
      final res = await req.close().timeout(const Duration(seconds: 30));
      if (res.statusCode != 200) throw HttpException('The download answered ${res.statusCode}.');
      final out = BytesBuilder(copy: false);
      await for (final chunk in res.timeout(const Duration(seconds: 30))) {
        out.add(chunk);
        if (out.length > kMaxInstallerBytes) throw const HttpException('The download is larger than any firmware.');
        onProgress(out.length, release.size);
      }
      return out.takeBytes();
    } finally {
      client.close();
    }
  }
}

/// No installer file is this big; a download past it is stopped.
const int kMaxInstallerBytes = 16 * 1024 * 1024;

/// How long the app waits for the radio to come back after an update.
const Duration kUpdateReturnWait = Duration(minutes: 2);

/// The source of releases. Tests override it.
final firmwareSourceProvider = Provider<FirmwareSource>((ref) => const GithubFirmwareSource());

/// Where an update stands.
sealed class FirmwareUpdateState {
  const FirmwareUpdateState();
}

/// Nothing looked up yet.
final class FirmwareIdle extends FirmwareUpdateState {
  /// Creates the state.
  const FirmwareIdle();
}

/// Asking the release server.
final class FirmwareChecking extends FirmwareUpdateState {
  /// Creates the state.
  const FirmwareChecking();
}

/// The radio already runs the newest release (or a newer build).
final class FirmwareUpToDate extends FirmwareUpdateState {
  /// Creates the state.
  const FirmwareUpToDate(this.running, this.newest);

  /// The version on the radio.
  final String running;

  /// The newest published release for its board.
  final FirmwareRelease newest;
}

/// A newer release exists.
final class FirmwareAvailable extends FirmwareUpdateState {
  /// Creates the state.
  const FirmwareAvailable(this.running, this.release);

  /// The version on the radio.
  final String running;

  /// The release to install.
  final FirmwareRelease release;
}

/// Downloading the release file to the phone.
final class FirmwareDownloading extends FirmwareUpdateState {
  /// Creates the state.
  const FirmwareDownloading(this.release, this.got, this.total);

  /// The release.
  final FirmwareRelease release;

  /// Bytes so far and in all.
  final int got, total;
}

/// Sending the firmware to the radio.
final class FirmwareSending extends FirmwareUpdateState {
  /// Creates the state.
  const FirmwareSending(this.release, this.sent, this.total, this.elapsed);

  /// The release.
  final FirmwareRelease release;

  /// Bytes the radio has, and in all.
  final int sent, total;

  /// Time since sending began.
  final Duration elapsed;
}

/// The radio accepted the firmware and is restarting into it.
final class FirmwareRestarting extends FirmwareUpdateState {
  /// Creates the state.
  const FirmwareRestarting(this.release);

  /// The release.
  final FirmwareRelease release;
}

/// The radio is back and runs the new firmware.
final class FirmwareUpdated extends FirmwareUpdateState {
  /// Creates the state.
  const FirmwareUpdated(this.version);

  /// The version it now reports.
  final String version;
}

/// The radio is back on the firmware it had: the new one did not start
/// properly, so the radio returned to the old one by itself.
final class FirmwareWentBack extends FirmwareUpdateState {
  /// Creates the state.
  const FirmwareWentBack(this.running, this.release);

  /// The version it reports now.
  final String running;

  /// The release that was sent.
  final FirmwareRelease release;
}

/// Something stopped it. The radio keeps the firmware it had unless
/// [afterSend] is true, in which case it has not been heard from since.
final class FirmwareUpdateFailed extends FirmwareUpdateState {
  /// Creates the state.
  const FirmwareUpdateFailed(this.message, {this.release, this.cancelled = false, this.afterSend = false});

  /// Why, in words a user can read.
  final String message;

  /// The release that was being installed, to offer it again.
  final FirmwareRelease? release;

  /// The user stopped it.
  final bool cancelled;

  /// The firmware was accepted, but the radio has not reconnected.
  final bool afterSend;
}

/// Why this radio can't be updated from the app, or null if it can.
String? firmwareUpdateBlocker(pb.NodeInfo? info) {
  if (info == null) return 'Connect to a radio first.';
  final name = FirmwareName.parse(info.firmware);
  if (name == null) return 'This node is not a radio board. Update it the way it was installed.';
  if (info.protocolMinor < 21) {
    return 'This radio\'s firmware is too old to be updated from the app. Update it once over USB with the web flasher; after that, updates work from here.';
  }
  if (info.updateMaxBytes <= 0) {
    return 'This kind of board has room for only one firmware, so it can\'t fall back if an update goes wrong. Update it over USB with the web flasher.';
  }
  return null;
}

/// Runs firmware updates for the connected radio.
class FirmwareUpdateController extends Notifier<FirmwareUpdateState> {
  FirmwareTransfer? _transfer;
  bool _cancelled = false;
  bool _sawDrop = false;
  Timer? _returnTimer;
  int _run = 0;

  @override
  FirmwareUpdateState build() {
    final sub = ref.watch(nodeLinkProvider).states.listen((s) => _onNodeInfo(s is LinkUp ? s.info : null));
    ref.onDispose(() {
      unawaited(sub.cancel());
      _returnTimer?.cancel();
    });
    return const FirmwareIdle();
  }

  LinkUp? get _up {
    final s = ref.read(nodeLinkProvider).state;
    return s is LinkUp ? s : null;
  }

  bool get _busy =>
      state is FirmwareChecking ||
      state is FirmwareDownloading ||
      state is FirmwareSending ||
      state is FirmwareRestarting;

  /// Looks up the newest release for the connected radio's board.
  Future<void> check() async {
    if (_busy) return;
    final info = _up?.info;
    final blocker = firmwareUpdateBlocker(info);
    if (blocker != null) {
      state = FirmwareUpdateFailed(blocker);
      return;
    }
    final name = FirmwareName.parse(info!.firmware)!;
    final run = ++_run;
    state = const FirmwareChecking();
    try {
      final newest = newestFirmwareFor(name.board, await ref.read(firmwareSourceProvider).releases());
      if (run != _run) return;
      if (newest == null) {
        state = const FirmwareUpdateFailed('No firmware has been published for this board yet.');
      } else if (compareFirmwareVersions(newest.version, name.version) > 0) {
        state = FirmwareAvailable(name.version, newest);
      } else {
        state = FirmwareUpToDate(name.version, newest);
      }
    } on Object catch (e) {
      if (run != _run) return;
      state = FirmwareUpdateFailed('Could not look for updates. ${_netReason(e)}');
    }
  }

  /// Downloads, checks and installs [release] on the connected radio.
  Future<void> install(FirmwareRelease release) async {
    if (_busy) return;
    final info = _up?.info;
    final session = _up?.session;
    final blocker = firmwareUpdateBlocker(info);
    if (blocker != null || session == null) {
      state = FirmwareUpdateFailed(blocker ?? 'Connect to a radio first.', release: release);
      return;
    }
    final name = FirmwareName.parse(info!.firmware)!;
    if (release.board != name.board) {
      state = FirmwareUpdateFailed('That firmware is for a different board (${release.board}).');
      return;
    }
    final run = ++_run;
    _cancelled = false;
    _sawDrop = false;
    state = FirmwareDownloading(release, 0, release.size);
    final Uint8List image;
    try {
      final zip = await ref.read(firmwareSourceProvider).download(release, (got, total) {
        if (run == _run && state is FirmwareDownloading) state = FirmwareDownloading(release, got, total);
      });
      if (run != _run) return;
      image = firmwareImageFromInstaller(zip, release, maxBytes: info.updateMaxBytes);
    } on FirmwareFileException catch (e) {
      if (run == _run) state = FirmwareUpdateFailed(e.message, release: release);
      return;
    } on Object catch (e) {
      if (run == _run) {
        state = FirmwareUpdateFailed('Could not download the firmware. ${_netReason(e)}', release: release);
      }
      return;
    }
    if (_cancelled) {
      state = FirmwareUpdateFailed(
        'Update stopped. The radio keeps its current firmware.',
        release: release,
        cancelled: true,
      );
      return;
    }
    final started = DateTime.now();
    final transfer = _transfer = FirmwareTransfer(session, image, version: release.version);
    state = FirmwareSending(release, 0, image.length, Duration.zero);
    try {
      await transfer.run(
        onProgress: (sent, total) {
          if (run == _run) state = FirmwareSending(release, sent, total, DateTime.now().difference(started));
        },
      );
    } on FirmwareTransferException catch (e) {
      _transfer = null;
      if (run == _run) state = FirmwareUpdateFailed(e.message, release: release, cancelled: e.cancelled);
      return;
    }
    _transfer = null;
    if (run != _run) return;
    state = FirmwareRestarting(release);
    _returnTimer?.cancel();
    _returnTimer = Timer(kUpdateReturnWait, () {
      if (run == _run && state is FirmwareRestarting) {
        state = FirmwareUpdateFailed(
          'The radio took the update but has not reconnected yet. Check it is powered and in range, then connect to it again. '
          'If the new firmware did not start, the radio goes back to the old one by itself.',
          release: release,
          afterSend: true,
        );
      }
    });
  }

  /// Stops a download or a transfer in progress. Too late once the radio is
  /// restarting.
  void cancel() {
    _cancelled = true;
    _transfer?.cancel();
  }

  /// Back to the start, to check again.
  void reset() {
    if (_busy) return;
    _run++;
    state = const FirmwareIdle();
  }

  void _onNodeInfo(pb.NodeInfo? info) {
    final s = state;
    if (s is! FirmwareRestarting) return;
    if (info == null) {
      _sawDrop = true; // the restart: the next NodeInfo is the verdict
      return;
    }
    if (!_sawDrop) return; // still the link from before the restart
    final name = FirmwareName.parse(info.firmware);
    if (name == null || name.board != s.release.board) return; // a different node was connected
    _returnTimer?.cancel();
    state = name.version == s.release.version
        ? FirmwareUpdated(name.version)
        : FirmwareWentBack(name.version, s.release);
  }

  static String _netReason(Object e) => switch (e) {
    HttpException(:final message) => message,
    SocketException() || HandshakeException() => 'Check the phone is online.',
    TimeoutException() => 'The server took too long. Check the phone is online.',
    _ => 'Try again.',
  };
}

/// The firmware inside a release's installer [zip], after every check the
/// phone can make: the download's SHA-256 where the release host reports one,
/// the archive's own checksum list, that it holds firmware for this board,
/// and that it fits ([maxBytes], the radio's spare slot).
/// Throws [FirmwareFileException].
Uint8List firmwareImageFromInstaller(Uint8List zip, FirmwareRelease release, {required int maxBytes}) {
  final want = release.sha256;
  if (want != null && sha256.convert(zip).toString() != want) {
    throw const FirmwareFileException('The download does not match the published file. Try again.');
  }
  final Uint8List? merged, sums;
  try {
    merged = readZipEntry(zip, 'firmware-merged.bin');
    sums = readZipEntry(zip, 'SHA256SUMS', maxBytes: 4096);
  } on ZipException {
    throw const FirmwareFileException('The downloaded file is damaged. Try again.');
  }
  if (merged == null || sums == null) {
    throw const FirmwareFileException('The release file holds no firmware for updating over the air.');
  }
  final digest = sha256.convert(merged).toString();
  final listed = const LineSplitter()
      .convert(String.fromCharCodes(sums))
      .any((l) => l.trim() == '$digest  firmware-merged.bin');
  if (!listed) throw const FirmwareFileException('The firmware does not match its checksum. Try again.');
  final image = firmwareFromFlashImage(merged);
  if (!_contains(image, 'ghostwave-${release.board} '.codeUnits)) {
    throw const FirmwareFileException('The release file holds firmware for a different board.');
  }
  if (image.length > maxBytes) {
    throw const FirmwareFileException('This firmware is too big for the radio\'s spare slot.');
  }
  return image;
}

bool _contains(Uint8List hay, List<int> needle) {
  final first = needle.first;
  outer:
  for (var i = hay.indexOf(first); i >= 0 && i + needle.length <= hay.length; i = hay.indexOf(first, i + 1)) {
    for (var j = 1; j < needle.length; j++) {
      if (hay[i + j] != needle[j]) continue outer;
    }
    return true;
  }
  return false;
}

/// The update controller for the connected radio.
final firmwareUpdateProvider = NotifierProvider<FirmwareUpdateController, FirmwareUpdateState>(
  FirmwareUpdateController.new,
);
