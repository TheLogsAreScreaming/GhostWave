/// Battery saver: one switch that makes the phone and the radio use less power.
///
/// Phone: its position is sent to the radio less often, and its GPS rests
/// while it is still (see `LocationShareController` and `GpsRest`). Radio: the screen turns off sooner and the
/// status lights go off, and both go back to what they were when the saver is
/// switched off. Messages, SOS and how far the radio reaches are not changed.
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../gen/ghostwave.pb.dart' as pb;
import '../link/node_link.dart';
import 'mesh_controller.dart';
import 'providers.dart';

/// The radio's screen timeout while saving, seconds (its shortest).
const int kSaverScreenOffS = 30;

/// What the radio's settings were before the saver changed them.
class SaverRadioBackup {
  /// Creates the record.
  const SaverRadioBackup({required this.nodeId, this.screenOffS, this.leds});

  /// From [toJson]; null if it is not a record.
  static SaverRadioBackup? fromJson(Object? j) {
    if (j is! Map<String, Object?> || j['node'] is! int) return null;
    return SaverRadioBackup(nodeId: j['node']! as int, screenOffS: j['screen'] as int?, leds: j['leds'] as bool?);
  }

  /// The radio it belongs to.
  final int nodeId;

  /// The screen timeout to put back; null if the saver did not change it.
  final int? screenOffS;

  /// The lights setting to put back; null if the saver did not change it.
  final bool? leds;

  /// JSON form.
  Map<String, Object?> toJson() => {'node': nodeId, 'screen': ?screenOffS, 'leds': ?leds};
}

/// What the saver changes on a radio whose settings are [s], with what to put
/// back later. Null change when the radio is already as frugal as the saver
/// would make it (or has neither a screen nor lights).
(pb.Settings?, SaverRadioBackup) saverChangeFor(pb.Settings s, int nodeId) {
  final shortenScreen = s.screenFitted && (s.screenOffS == 0 || s.screenOffS > kSaverScreenOffS);
  final lightsOff = s.ledsFitted && s.leds;
  final backup = SaverRadioBackup(
    nodeId: nodeId,
    screenOffS: shortenScreen ? s.screenOffS : null,
    leds: lightsOff ? true : null,
  );
  if (!shortenScreen && !lightsOff) return (null, backup);
  final change = pb.Settings();
  if (shortenScreen) change.screenOffS = kSaverScreenOffS;
  if (lightsOff) change.leds = false;
  return (change, backup);
}

/// How switching the saver went on the radio.
enum SaverRadioResult {
  /// The radio's screen and lights were changed, or put back.
  done,

  /// Nothing on the radio needed changing.
  nothingToDo,

  /// No radio is connected: it is done when one connects.
  whenConnected,

  /// The radio could not be changed (old software, or it refused).
  failed,
}

/// Whether battery saver is on (saved). Keeps the radio in step.
class BatterySaverController extends Notifier<bool> {
  /// Preference key; travels with backups.
  static const key = 'battery_saver';
  static const _backupKey = 'battery_saver_radio';

  bool _busy = false;

  @override
  bool build() {
    // Straight from the link: a radio that connects later is brought in step.
    final link = ref.watch(nodeLinkProvider);
    var wasUp = link.state is LinkUp;
    final sub = link.states.listen((s) {
      final up = s is LinkUp;
      if (up && !wasUp) unawaited(syncRadio());
      wasUp = up;
    });
    ref.onDispose(() => unawaited(sub.cancel()));
    if (wasUp) Future.microtask(syncRadio);
    return ref.read(sharedPrefsProvider).getBool(key) ?? false;
  }

  /// Switches the saver on or off and brings the radio in step.
  Future<SaverRadioResult> set({required bool on}) async {
    state = on;
    await ref.read(sharedPrefsProvider).setBool(key, on);
    if (!ref.mounted) return SaverRadioResult.whenConnected;
    return syncRadio();
  }

  SaverRadioBackup? get _backup {
    final raw = ref.read(sharedPrefsProvider).getString(_backupKey);
    if (raw == null) return null;
    try {
      return SaverRadioBackup.fromJson(jsonDecode(raw));
    } on FormatException {
      return null;
    }
  }

  /// Applies the saver to the connected radio, or puts its settings back.
  /// Safe to call at any time; does each radio once.
  Future<SaverRadioResult> syncRadio() async {
    if (_busy || !ref.mounted) return SaverRadioResult.whenConnected;
    final link = ref.read(nodeLinkProvider).state;
    if (link is! LinkUp) return SaverRadioResult.whenConnected;
    final ctl = ref.read(meshProvider.notifier);
    if (!ctl.nodeCanSettings) return SaverRadioResult.failed;
    final prefs = ref.read(sharedPrefsProvider);
    final nodeId = link.info.nodeId;
    final backup = _backup;
    _busy = true;
    try {
      if (state) {
        if (backup != null && backup.nodeId == nodeId) return SaverRadioResult.nothingToDo; // already done
        final (change, before) = saverChangeFor(await ctl.readNodeSettings(), nodeId);
        if (change == null) return SaverRadioResult.nothingToDo;
        await ctl.changeNodeSettings(change);
        await prefs.setString(_backupKey, jsonEncode(before.toJson()));
        return SaverRadioResult.done;
      }
      if (backup == null || backup.nodeId != nodeId) return SaverRadioResult.nothingToDo;
      final restore = pb.Settings();
      if (backup.screenOffS case final s?) restore.screenOffS = s;
      if (backup.leds case final l?) restore.leds = l;
      if (restore.hasScreenOffS() || restore.hasLeds()) await ctl.changeNodeSettings(restore);
      await prefs.remove(_backupKey);
      return SaverRadioResult.done;
    } on Object {
      return SaverRadioResult.failed;
    } finally {
      _busy = false;
    }
  }
}

/// Whether battery saver is on.
final batterySaverProvider = NotifierProvider<BatterySaverController, bool>(BatterySaverController.new);

/// What to tell the user after switching the saver [on], given how the radio took it.
String batterySaverMessage(SaverRadioResult r, {required bool on}) => switch ((on, r)) {
  (true, SaverRadioResult.done) =>
    'Battery saver on. Your radio\'s screen now turns off after 30 seconds and its lights are off.',
  (true, SaverRadioResult.nothingToDo) => 'Battery saver on. Your radio was already set to save power.',
  (true, SaverRadioResult.whenConnected) => 'Battery saver on for this phone. Your radio is set when it connects.',
  (true, SaverRadioResult.failed) => 'Battery saver on for this phone. Your radio could not be changed.',
  (false, SaverRadioResult.done) => 'Battery saver off. Your radio\'s screen and lights are back as they were.',
  (false, SaverRadioResult.nothingToDo) => 'Battery saver off.',
  (false, SaverRadioResult.whenConnected) => 'Battery saver off. Your radio is put back when it connects.',
  (false, SaverRadioResult.failed) =>
    'Battery saver off for this phone. Your radio could not be put back; check Radio settings.',
};
