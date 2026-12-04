// Battery saver: the phone sends its position less often, the radio's screen
// and lights are set to save power and put back afterwards, and a radio that
// connects later is brought in step.
import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ghostwave_app/src/app/battery_saver.dart';
import 'package:ghostwave_app/src/app/location_share.dart';
import 'package:ghostwave_app/src/app/mesh_controller.dart';
import 'package:ghostwave_app/src/app/providers.dart';
import 'package:ghostwave_app/src/data/mesh_store.dart';
import 'package:ghostwave_app/src/gen/ghostwave.pb.dart' as pb;
import 'package:ghostwave_app/src/link/geo.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../link/fake_node.dart';
import '../support/history_keys.dart';
import 'mesh_controller_test.dart' show settle;

/// A radio with a screen and lights whose settings SetSettings changes.
(FakeNode, pb.Settings) radio({int minor = 16, int screenOffS = 300, bool leds = true, bool refuse = false}) {
  final node = FakeNode()..protocolMinor = minor;
  final s = pb.Settings(screenFitted: true, screenOffS: screenOffS, ledsFitted: true, leds: leds);
  node.onRequest.listen((e) {
    final (c, r) = e;
    switch (r.whichRequest()) {
      case pb.ToRadio_Request.getSettings:
        c.send(pb.FromRadio(reqId: r.reqId, settings: s));
      case pb.ToRadio_Request.setSettings:
        if (refuse) {
          c.send(
            pb.FromRadio(
              reqId: r.reqId,
              error: pb.Error(code: pb.Error_Code.BAD_ARGUMENT, detail: 'no'),
            ),
          );
          return;
        }
        final x = r.setSettings;
        if (x.hasScreenOffS()) s.screenOffS = x.screenOffS;
        if (x.hasLeds()) s.leds = x.leds;
        c.send(pb.FromRadio(reqId: r.reqId, ok: pb.Ok()));
      case pb.ToRadio_Request.setOwnPosition:
        c.send(pb.FromRadio(reqId: r.reqId, ok: pb.Ok()));
      case pb.ToRadio_Request.listContacts:
        c.send(pb.FromRadio(reqId: r.reqId, contactsEnd: pb.ContactsEnd()));
      case pb.ToRadio_Request.listChannels:
        c.send(pb.FromRadio(reqId: r.reqId, channelsEnd: pb.ChannelsEnd()));
      case pb.ToRadio_Request.getPosition:
        c.send(pb.FromRadio(reqId: r.reqId, position: pb.OwnPosition()));
      case pb.ToRadio_Request.getStatus:
        c.send(pb.FromRadio(reqId: r.reqId, status: pb.Status()));
      default:
        break;
    }
  });
  return (node, s);
}

class RecordingSource implements PositionSource {
  final StreamController<LatLon> fixes = StreamController<LatLon>.broadcast();
  final List<int> filters = <int>[];

  @override
  Future<LocationAccess> ensureAccess() async => LocationAccess.granted;

  @override
  Stream<LatLon> watch({required int distanceFilterM}) {
    filters.add(distanceFilterM);
    return fixes.stream;
  }

  @override
  Future<void> openSettings(LocationAccess why) async {}
}

void main() {
  late Directory dir;
  late ProviderContainer c;
  late SharedPreferences prefs;
  late RecordingSource source;
  var now = DateTime.utc(2026, 12, 3, 12);

  Future<void> make({Map<String, Object> saved = const {}}) async {
    SharedPreferences.setMockInitialValues(saved);
    prefs = await SharedPreferences.getInstance();
    source = RecordingSource();
    c = ProviderContainer(
      overrides: [
        sharedPrefsProvider.overrideWithValue(prefs),
        meshStoreProvider.overrideWithValue(MeshStore(dir, testHistoryKeys)),
        positionSourceProvider.overrideWithValue(source),
        clockProvider.overrideWithValue(() => now),
      ],
    );
    c.listen(meshProvider, (_, _) {});
    c.listen(locationShareProvider, (_, _) {});
    c.listen(batterySaverProvider, (_, _) {});
  }

  setUp(() async {
    now = DateTime.utc(2026, 12, 3, 12);
    dir = await Directory.systemTemp.createTemp('gwapp-saver.');
    await make();
  });
  tearDown(() async {
    c.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 50));
    if (dir.existsSync()) await dir.delete(recursive: true);
  });

  BatterySaverController saver() => c.read(batterySaverProvider.notifier);

  test('what the saver changes on a radio, and what it leaves alone', () {
    final (change, before) = saverChangeFor(
      pb.Settings(screenFitted: true, screenOffS: 0, ledsFitted: true, leds: true),
      7,
    );
    expect(change!.screenOffS, kSaverScreenOffS);
    expect(change.leds, isFalse);
    expect((before.nodeId, before.screenOffS, before.leds), (7, 0, true));
    expect(SaverRadioBackup.fromJson(before.toJson())!.screenOffS, 0);

    final (none, _) = saverChangeFor(pb.Settings(screenFitted: true, screenOffS: 30, ledsFitted: true), 7);
    expect(none, isNull, reason: 'already frugal');
    final (bare, _) = saverChangeFor(pb.Settings(screenOffS: 600, leds: true), 7);
    expect(bare, isNull, reason: 'no screen and no lights fitted');
    expect(SaverRadioBackup.fromJson('junk'), isNull);
    for (final on in [true, false]) {
      for (final r in SaverRadioResult.values) {
        expect(batterySaverMessage(r, on: on), startsWith('Battery saver ${on ? 'on' : 'off'}'));
      }
    }
  });

  test('on sets the radio to save power; off puts it back exactly', () async {
    final (node, s) = radio(screenOffS: 600);
    c.read(nodeLinkProvider).connect(node);
    await settle();
    expect(await saver().set(on: true), SaverRadioResult.done);
    expect((s.screenOffS, s.leds), (30, false));
    expect(prefs.getBool(BatterySaverController.key), isTrue);
    expect(await saver().syncRadio(), SaverRadioResult.nothingToDo, reason: 'each radio once');

    expect(await saver().set(on: false), SaverRadioResult.done);
    expect((s.screenOffS, s.leds), (600, true));
    expect(await saver().set(on: false), SaverRadioResult.nothingToDo);
  });

  test('a setting the saver did not change is not touched on the way back', () async {
    final (node, s) = radio(screenOffS: 30, leds: true);
    c.read(nodeLinkProvider).connect(node);
    await settle();
    await saver().set(on: true);
    expect((s.screenOffS, s.leds), (30, false));
    s.screenOffS = 60; // the user changed it meanwhile
    await saver().set(on: false);
    expect((s.screenOffS, s.leds), (60, true));
  });

  test('switched while no radio is connected: done when one connects', () async {
    expect(await saver().set(on: true), SaverRadioResult.whenConnected);
    final (node, s) = radio();
    c.read(nodeLinkProvider).connect(node);
    await settle();
    expect((s.screenOffS, s.leds), (30, false));

    c.read(nodeLinkProvider).disconnect();
    await settle();
    expect(await saver().set(on: false), SaverRadioResult.whenConnected);
    c.read(nodeLinkProvider).connect(node);
    await settle();
    expect((s.screenOffS, s.leds), (300, true));
  });

  test('an old or refusing radio leaves the phone part on', () async {
    final (old, s) = radio(minor: 10);
    c.read(nodeLinkProvider).connect(old);
    await settle();
    expect(await saver().set(on: true), SaverRadioResult.failed);
    expect(s.leds, isTrue);
    expect(c.read(batterySaverProvider), isTrue);
    c.dispose();
    await make();
    final (stubborn, _) = radio(refuse: true);
    c.read(nodeLinkProvider).connect(stubborn);
    await settle();
    expect(await saver().set(on: true), SaverRadioResult.failed);
  });

  test('the phone asks for and sends positions less often while saving', () async {
    LatLon north(LatLon p, double m) => LatLon(p.lat + m / 111195.0, p.lon);
    const home = LatLon(46.8721, -113.994);
    final (node, _) = radio();
    List<pb.SetOwnPosition> sent() => [
      for (final r in node.requests)
        if (r.hasSetOwnPosition()) r.setOwnPosition,
    ];
    c.read(nodeLinkProvider).connect(node);
    await settle();
    await c.read(locationShareProvider.notifier).setEnabled(enabled: true);
    await settle();
    expect(source.filters, [LocationShareController.distanceFilterM]);

    await saver().set(on: true);
    await settle();
    expect(source.filters.last, LocationShareController.saverDistanceFilterM);
    source.fixes.add(home);
    await settle();
    expect(sent(), hasLength(1));

    now = now.add(const Duration(minutes: 10));
    source.fixes.add(north(home, 100)); // far enough normally, not while saving
    await settle();
    expect(sent(), hasLength(1));

    source.fixes.add(north(home, 400));
    await settle();
    expect(sent(), hasLength(2));

    await saver().set(on: false);
    await settle();
    expect(source.filters.last, LocationShareController.distanceFilterM);
  });

  test('the choice is remembered', () async {
    await settle();
    c.dispose();
    await make(saved: {BatterySaverController.key: true});
    expect(c.read(batterySaverProvider), isTrue);
  });
}
