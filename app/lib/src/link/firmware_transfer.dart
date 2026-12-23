/// Sends a firmware image to the connected radio (node protocol 1.21,
/// docs/CLIENT_PROTOCOL.md §11): UpdateBegin, the image in acknowledged
/// windows of UpdateData, then UpdateEnd.
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha512;

import '../data/firmware_update.dart';
import '../gen/ghostwave.pb.dart' as pb;
import 'session.dart';

/// The update did not go through. The radio keeps the firmware it had.
class FirmwareTransferException implements Exception {
  /// Creates the exception.
  const FirmwareTransferException(this.message, {this.cancelled = false});

  /// Why, in words a user can read.
  final String message;

  /// The user stopped it.
  final bool cancelled;

  @override
  String toString() => 'FirmwareTransferException: $message';
}

/// One transfer over one [LinkSession].
class FirmwareTransfer {
  /// Sends [image] as [version] over [session]. [signature] is the release's
  /// Ed25519 signature, for radios that only take signed firmware.
  FirmwareTransfer(
    this.session,
    this.image, {
    required this.version,
    this.signature,
    this.ackTimeout = const Duration(seconds: 15),
    this.endTimeout = const Duration(seconds: 45),
  });

  /// The link to the radio.
  final LinkSession session;

  /// The firmware, exactly as it goes into the radio's spare slot.
  final Uint8List image;

  /// Its version, for the radio's log.
  final String version;

  /// The release signature, if there is one.
  final List<int>? signature;

  /// How long one window may wait for its acknowledgement.
  final Duration ackTimeout;

  /// How long the radio may take to check the whole image at the end.
  final Duration endTimeout;

  /// The largest part this app sends, whatever the radio offers: with the
  /// frame header and request ID it stays inside one 180-byte frame.
  static const int kMaxPart = 144;

  /// Windows in a row that made no progress before the transfer gives up.
  static const int kMaxStalls = 4;

  bool _cancel = false;

  /// Stops the transfer at the next window. The radio drops what it has and
  /// keeps running its current firmware.
  void cancel() => _cancel = true;

  /// Runs the transfer. [onProgress] gets (bytes the radio has, total) after
  /// every window. Returns once the radio has checked the image and said it
  /// will restart into it. Throws [FirmwareTransferException] otherwise.
  Future<void> run({void Function(int sent, int total)? onProgress}) async {
    final size = image.length;
    try {
      final pb.UpdateStatus begun;
      try {
        final r = await session.request(
          pb.ToRadio(
            updateBegin: pb.UpdateBegin(
              size: size,
              sha512: sha512.convert(image).bytes,
              version: version.length > 16 ? version.substring(0, 16) : version,
              signature: signature,
            ),
          ),
          timeout: ackTimeout,
        );
        if (!r.hasUpdateStatus()) throw const FirmwareTransferException('The radio gave an unexpected answer.');
        begun = r.updateStatus;
      } on NodeError catch (e) {
        throw FirmwareTransferException(_refusal(e));
      }
      _check(begun);
      final maxData = begun.maxData <= 0 || begun.maxData > kMaxPart ? kMaxPart : begun.maxData;
      final window = begun.window <= 0 ? 1 : (begun.window > 32 ? 32 : begun.window);
      var next = begun.nextOffset;
      var stalls = 0;
      onProgress?.call(next, size);
      while (next < size) {
        if (_cancel) {
          await _abort();
          throw const FirmwareTransferException(
            'Update stopped. The radio keeps its current firmware.',
            cancelled: true,
          );
        }
        final parts = updateWindow(from: next, size: size, maxData: maxData, window: window);
        pb.ToRadio part((int, int) p) => pb.ToRadio(
          updateData: pb.UpdateData(offset: p.$1, data: Uint8List.sublistView(image, p.$1, p.$1 + p.$2)),
        );
        for (final p in parts.take(parts.length - 1)) {
          session.post(part(p));
        }
        pb.UpdateStatus? st;
        try {
          final r = await session.request(part(parts.last), timeout: ackTimeout);
          if (r.hasUpdateStatus()) st = r.updateStatus;
        } on ReplyTimeoutException {
          st = null; // counted as a stall below; the same window is tried again
        }
        if (st != null) _check(st);
        final got = st?.nextOffset ?? next;
        if (got > next && got <= size) {
          next = got;
          stalls = 0;
          onProgress?.call(next, size);
        } else if (++stalls >= kMaxStalls) {
          await _abort();
          throw const FirmwareTransferException(
            'The radio stopped answering. Move the phone closer and try again. It keeps its current firmware.',
          );
        }
      }
      final pb.FromRadio end;
      try {
        end = await session.request(pb.ToRadio(updateEnd: pb.UpdateEnd()), timeout: endTimeout);
      } on NodeError catch (e) {
        throw FirmwareTransferException(_refusal(e));
      }
      if (!end.hasUpdateStatus() || end.updateStatus.state != pb.UpdateStatus_State.DONE) {
        if (end.hasUpdateStatus()) _check(end.updateStatus);
        throw const FirmwareTransferException('The radio did not accept the update. It keeps its current firmware.');
      }
    } on LinkClosedException {
      throw const FirmwareTransferException(
        'The connection to the radio dropped during the update. It keeps its current firmware: reconnect and try again.',
      );
    } on ReplyTimeoutException {
      throw const FirmwareTransferException(
        'The radio stopped answering. Move the phone closer and try again. It keeps its current firmware.',
      );
    }
  }

  Future<void> _abort() async {
    try {
      await session.request(pb.ToRadio(updateAbort: pb.UpdateAbort()), timeout: const Duration(seconds: 5));
    } on Object {
      // the radio drops an update nobody feeds after a minute anyway
    }
  }

  static void _check(pb.UpdateStatus st) {
    switch (st.state) {
      case pb.UpdateStatus_State.RECEIVING:
      case pb.UpdateStatus_State.DONE:
        return;
      case pb.UpdateStatus_State.FAILED:
        throw FirmwareTransferException(
          'The radio refused the update: ${st.detail.isEmpty ? 'no reason given' : st.detail}. It keeps its current firmware.',
        );
      default:
        throw const FirmwareTransferException(
          'The radio dropped the update. It keeps its current firmware: try again.',
        );
    }
  }

  static String _refusal(NodeError e) => switch (e.code.value) {
    3 => 'This radio can\'t be updated from the app. Use a USB cable and the web flasher.',
    _ => 'The radio refused the update: ${e.detail.isEmpty ? e.message : e.detail}.',
  };
}
