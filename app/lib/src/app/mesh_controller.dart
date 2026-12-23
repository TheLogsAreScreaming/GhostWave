/// The app's mesh state: contacts, chats, neighbors, SOS. Fed by node events,
/// changed by user actions, saved per node.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/mentions.dart';
import '../data/mesh_store.dart';
import '../data/message_refs.dart';
import '../data/message_split.dart';
import '../data/models.dart';
import '../data/node_journal.dart';
import '../data/path_trace.dart';
import '../data/team_trails.dart';
import '../data/timeline.dart';
import '../data/trip.dart';
import '../data/waypoints.dart';
import '../gen/ghostwave.pb.dart' as pb;
import '../link/contact_card.dart';
import '../link/geo.dart';
import '../link/node_link.dart';
import '../link/session.dart';
import 'mesh_alerts.dart';
import 'node_hygiene.dart';
import 'notification_actions.dart';
import 'preferences.dart';
import 'providers.dart';

/// Largest SOS text the node keeps, in UTF-8 bytes.
const int kMaxSosTextBytes = 60;

/// Everything the screens show about the mesh.
class MeshState {
  /// Creates the state.
  const MeshState({
    this.nodeId,
    this.contacts = const {},
    this.messages = const {},
    this.neighbors = const {},
    this.alerts = const [],
    this.ownSos = const OwnSos(),
    this.ownPos,
    this.unread = const {},
    this.channels = const {},
    this.channelMessages = const {},
    this.channelUnread = const {},
    this.drafts = const {},
    this.trails = const {},
    this.journal = const NodeJournal(),
    this.signalLog = const [],
    this.waypoints = const WaypointBook(),
    this.historyProblem = HistoryProblem.none,
    this.txOff = false,
    this.telemetry = const {},
    this.traces = const [],
  });

  /// The node this history belongs to (null before the first connect).
  final int? nodeId;

  /// Contacts by node ID.
  final Map<int, Contact> contacts;

  /// DMs by peer, oldest first.
  final Map<int, List<ChatMessage>> messages;

  /// Nodes heard nearby (live).
  final Map<int, Neighbor> neighbors;

  /// SOS alerts from others, newest first.
  final List<SosAlertEntry> alerts;

  /// Our SOS.
  final OwnSos ownSos;

  /// Our node's position.
  final LatLon? ownPos;

  /// Unread incoming DMs by peer.
  final Map<int, int> unread;

  /// Group channels joined on the node, by name.
  final Map<String, GroupChannel> channels;

  /// Channel messages by channel, oldest first.
  final Map<String, List<ChannelMessage>> channelMessages;

  /// Unread channel messages by channel.
  final Map<String, int> channelUnread;

  /// Unsent drafts per DM peer.
  final Map<int, String> drafts;

  /// 24-hour trails of trip contacts and this node (see trailsRecorderProvider).
  final Map<int, List<TrailFix>> trails;

  /// Every node heard while connected to this node (the node journal).
  final NodeJournal journal;

  /// Signal changes of heard nodes, oldest first (the timeline's Signal entries).
  final List<SignalShift> signalLog;

  /// Traceroutes run from this radio, oldest first (at most [kTraceHistoryMax]).
  final List<PathTrace> traces;

  /// Waypoints, ours and others' (see waypoint_actions.dart).
  final WaypointBook waypoints;

  /// Why this node's saved history did not load, if it didn't.
  final HistoryProblem historyProblem;

  /// Whether the connected node reports that it is not transmitting.
  final bool txOff;

  /// The latest telemetry heard from each node (protocol 1.12). Live only.
  final Map<int, NodeTelemetry> telemetry;

  /// All unread DMs and channel messages.
  int get totalUnread => unread.values.fold(0, (a, b) => a + b) + channelUnread.values.fold(0, (a, b) => a + b);

  /// Alerts that still want the banner.
  List<SosAlertEntry> get activeAlerts => [
    for (final a in alerts)
      if (!a.acked && !a.dismissed && !(a.cancelled && a.cancelVerified)) a,
  ];

  /// A display name for [id].
  String nameOf(int id) {
    final n = contacts[id]?.name ?? '';
    return n.isEmpty ? nodeIdHex(id) : n;
  }

  /// A copy with some fields changed.
  MeshState copyWith({
    int? nodeId,
    Map<int, Contact>? contacts,
    Map<int, List<ChatMessage>>? messages,
    Map<int, Neighbor>? neighbors,
    List<SosAlertEntry>? alerts,
    OwnSos? ownSos,
    LatLon? ownPos,
    bool clearOwnPos = false,
    Map<int, int>? unread,
    Map<String, GroupChannel>? channels,
    Map<String, List<ChannelMessage>>? channelMessages,
    Map<String, int>? channelUnread,
    Map<int, String>? drafts,
    Map<int, List<TrailFix>>? trails,
    NodeJournal? journal,
    List<SignalShift>? signalLog,
    WaypointBook? waypoints,
    bool? txOff,
    Map<int, NodeTelemetry>? telemetry,
    List<PathTrace>? traces,
    HistoryProblem? historyProblem,
  }) => MeshState(
    nodeId: nodeId ?? this.nodeId,
    contacts: contacts ?? this.contacts,
    messages: messages ?? this.messages,
    neighbors: neighbors ?? this.neighbors,
    alerts: alerts ?? this.alerts,
    ownSos: ownSos ?? this.ownSos,
    ownPos: clearOwnPos ? null : (ownPos ?? this.ownPos),
    unread: unread ?? this.unread,
    channels: channels ?? this.channels,
    channelMessages: channelMessages ?? this.channelMessages,
    channelUnread: channelUnread ?? this.channelUnread,
    drafts: drafts ?? this.drafts,
    trails: trails ?? this.trails,
    journal: journal ?? this.journal,
    signalLog: signalLog ?? this.signalLog,
    waypoints: waypoints ?? this.waypoints,
    historyProblem: historyProblem ?? this.historyProblem,
    txOff: txOff ?? this.txOff,
    telemetry: telemetry ?? this.telemetry,
    traces: traces ?? this.traces,
  );
}

/// Where history files live; overridden in `main` (app support dir) and tests.
final meshStoreProvider = Provider<MeshStore?>((ref) => null);

/// Clock, so tests can pin time.
final clockProvider = Provider<DateTime Function()>((ref) => DateTime.now);

/// How a link ping went: both directions, measured on the radios.
class LinkPingOutcome {
  /// Creates an outcome.
  const LinkPingOutcome({required this.node, required this.answered, this.forwardDbm, this.reverseDbm, this.elapsed});

  /// The node pinged.
  final int node;

  /// Whether it replied within the node's 10 s.
  final bool answered;

  /// How strongly it heard our ping, dBm.
  final int? forwardDbm;

  /// How strongly our radio heard its reply, dBm.
  final int? reverseDbm;

  /// Time from sending the request to the answer, measured on the phone (so it
  /// includes the phone's link to its node). Null when unanswered.
  final Duration? elapsed;
}

/// The mesh state and the actions on it.
final meshProvider = NotifierProvider<MeshController, MeshState>(MeshController.new);

/// Keeps [MeshState] in step with the node.
class MeshController extends Notifier<MeshState> {
  final Random _rng = Random.secure();
  final Set<int> _inFlight = <int>{};
  Timer? _saveTimer;
  bool _syncing = false;
  MeshStore? _store;
  // the latest state, readable in onDispose (where `state` is off limits)
  MeshState _snap = const MeshState();

  NodeLink get _link => ref.read(nodeLinkProvider);
  DateTime _now() => ref.read(clockProvider)();

  @override
  MeshState build() {
    final link = ref.watch(nodeLinkProvider);
    _store = ref.watch(meshStoreProvider);
    listenSelf((_, next) => _snap = next);
    final evSub = link.events.listen(_onEvent);
    final stSub = link.states.listen(_onState);
    final hbSub = link.heartbeats.listen((s) {
      _applyTxOff(s);
      _markListening();
    });
    ref.onDispose(() {
      unawaited(evSub.cancel());
      unawaited(stSub.cancel());
      unawaited(hbSub.cancel());
      _flushSave();
    });
    if (link.state case final LinkUp up) scheduleMicrotask(() => _onState(up));
    return const MeshState();
  }

  // ------------------------------------------------------------ link state --

  Future<void> _onState(LinkState s) async {
    if (s is! LinkUp) return;
    final id = s.info.nodeId;
    if (state.nodeId != id && !await _loadRadio(id)) return;
    await _sync(s.session);
  }

  // ---------------------------------------------------------- active radio --
  // Each radio's history is its own file; these swap which one is shown.

  int _loadGen = 0;

  /// Saves the shown history and loads [id]'s (empty for null). False if a
  /// newer load replaced this one, or the controller is gone.
  Future<bool> _loadRadio(int? id) async {
    final gen = ++_loadGen;
    _flushSave();
    final store = _store;
    final saved = store == null || id == null ? const StoredMesh() : await store.load(id);
    if (!ref.mounted || gen != _loadGen) return false;
    state = id == null
        ? const MeshState()
        : MeshState(
            nodeId: id,
            contacts: saved.contacts,
            messages: saved.messages,
            alerts: saved.alerts,
            ownSos: saved.ownSos,
            channels: saved.channels,
            channelMessages: saved.channelMessages,
            drafts: saved.drafts,
            trails: pruneTrails(saved.trails, _now()),
            journal: saved.journal.markListening(_now()),
            signalLog: saved.signalLog,
            waypoints: saved.waypoints,
            telemetry: saved.telemetry,
            traces: saved.traces,
            historyProblem: saved.problem,
          );
    return true;
  }

  /// Shows the saved chats, contacts and channels of the radio [nodeId] (null:
  /// a radio that has not answered yet, so nothing) while the app switches to
  /// it, so nothing typed meanwhile lands in the previous radio's history.
  Future<void> showRadio(int? nodeId) async {
    if (nodeId != null && nodeId == state.nodeId) return;
    await _loadRadio(nodeId);
  }

  /// Deletes the radio [nodeId]'s history on this phone (the user forgot it).
  Future<void> deleteRadioHistory(int nodeId) async {
    if (state.nodeId == nodeId) {
      _saveTimer?.cancel();
      _saveTimer = null;
      _loadGen++;
      state = const MeshState();
    }
    await _store?.delete(nodeId);
  }

  /// After every (re)connect: contacts, own position, SOS state, outbox.
  Future<void> _sync(LinkSession session) async {
    if (_syncing) return;
    _syncing = true;
    try {
      await refreshContacts();
      if (!ref.mounted) return;
      await refreshChannels();
      if (!ref.mounted) return;
      try {
        final r = await session.request(pb.ToRadio(getPosition: pb.GetPosition()));
        if (!ref.mounted) return;
        state = r.position.hasPos()
            ? state.copyWith(ownPos: LatLon.fromProto(r.position.pos))
            : state.copyWith(clearOwnPos: true);
      } on Object {
        // not fatal
      }
      try {
        final r = await session.request(pb.ToRadio(getStatus: pb.GetStatus()));
        if (!ref.mounted) return;
        _applyTxOff(r.status);
        if (state.ownSos.active != r.status.sosActive) {
          state = state.copyWith(
            ownSos: OwnSos(
              active: r.status.sosActive,
              text: state.ownSos.text,
              startedAt: state.ownSos.startedAt,
              acks: state.ownSos.acks,
            ),
          );
          _save();
        }
      } on Object {
        // not fatal
      }
      if (!ref.mounted) return;
      if (nodeCanTelemetry) {
        try {
          await requestTelemetry(state.nodeId!);
        } on Object {
          // not fatal
        }
        if (!ref.mounted) return;
      }
      await _flushOutbox(session);
    } finally {
      _syncing = false;
    }
  }

  void _applyTxOff(pb.Status s) {
    if (state.txOff != s.txOff) state = state.copyWith(txOff: s.txOff);
  }

  /// Reloads the node's contact list and merges it with ours.
  Future<void> refreshContacts() async {
    final session = _link.session;
    if (session == null) return;
    final List<pb.Contact> list;
    try {
      list = await session.listContacts();
    } on Object {
      return;
    }
    if (!ref.mounted) return;
    final known = state.contacts.keys.toSet();
    final contacts = Map<int, Contact>.of(state.contacts);
    for (final c in list) {
      final old = contacts[c.nodeId];
      final nodeName = decodeLenient(c.name);
      contacts[c.nodeId] = (old ?? Contact(nodeId: c.nodeId)).copyWith(
        name: (old?.name.isNotEmpty ?? false) ? old!.name : nodeName,
        pinned: c.pinned || (old?.pinned ?? false),
        ed25519Hex: c.ed25519Pub.length == 32 ? hexEncode(c.ed25519Pub) : old?.ed25519Hex,
      );
    }
    state = state.copyWith(contacts: contacts);
    _save();
    _releaseHeld(session, contacts.keys.where((id) => !known.contains(id)));
  }

  // ---------------------------------------------------------------- events --

  void _onEvent(pb.FromRadio e) {
    _logHeard(e);
    switch (e.whichEvent()) {
      case pb.FromRadio_Event.text:
        _onText(e.text, replayed: e.replayed);
      case pb.FromRadio_Event.delivered:
        _onDelivered(e.delivered);
      case pb.FromRadio_Event.sos:
        _onSos(e.sos, replayed: e.replayed);
      case pb.FromRadio_Event.sosAck:
        _onSosAck(e.sosAck);
      case pb.FromRadio_Event.sosCancelled:
        final c = e.sosCancelled;
        // a verified cancel ends the alert; an unverified one is only the sender's claim
        _setAlert(
          c.src,
          (a) => a.seq > c.seq
              ? a
              : a.copyWith(cancelled: true, cancelVerified: c.verified, dismissed: c.verified ? true : null),
        );
      case pb.FromRadio_Event.neighbor:
        _onNeighbor(e.neighbor);
      case pb.FromRadio_Event.nodeTelemetry:
        _onTelemetry(e.nodeTelemetry);
      case pb.FromRadio_Event.linkPingResult:
        final r = e.linkPingResult;
        final waiting = _pingWaits.remove(r.nodeId);
        if (waiting != null && !waiting.isCompleted) {
          waiting.complete(
            LinkPingOutcome(
              node: r.nodeId,
              answered: r.answered,
              forwardDbm: r.hasForwardRssiDbm() ? r.forwardRssiDbm : null,
              reverseDbm: r.hasReverseRssiDbm() ? r.reverseRssiDbm : null,
            ),
          );
        }
      case pb.FromRadio_Event.traceResult:
        _onTraceResult(e.traceResult);
      case pb.FromRadio_Event.peerIdent:
        _onPeerIdent(e.peerIdent);
      case pb.FromRadio_Event.keyChange:
        _onKeyChange(e.keyChange);
      case pb.FromRadio_Event.channelMessage:
        _onChannelMessage(e.channelMessage, replayed: e.replayed);
      case pb.FromRadio_Event.position:
        state = e.position.hasPos()
            ? state.copyWith(ownPos: LatLon.fromProto(e.position.pos))
            : state.copyWith(clearOwnPos: true);
      default:
        break;
    }
  }

  // ------------------------------------------------------------- journal --

  /// Counts this hour as one the app was listening in (heartbeats arrive
  /// while the link is up).
  void _markListening() {
    if (state.nodeId == null) return;
    final next = state.journal.markListening(_now());
    if (identical(next, state.journal)) return;
    state = state.copyWith(journal: next);
    _save();
  }

  /// Adds the sender of [e], if it has one, to the node journal.
  void _logHeard(pb.FromRadio e) {
    final own = state.nodeId;
    if (own == null) return;
    final timed = !e.replayed;
    void log(int id, HeardVia via, {LatLon? pos, int? rssi, String? name}) {
      if (id == 0 || id == 0xFFFFFFFF || id == own) return;
      final now = _now();
      final before = state.journal.entries[id]?.lastRssi;
      state = state.copyWith(
        journal: state.journal.record(id, now, via, pos: pos, rssiDbm: rssi, name: name, timed: timed),
        // replayed events are old: their signal says nothing about now
        signalLog: rssi == null || !timed ? null : recordSignal(state.signalLog, id, before, rssi, now),
      );
      _save();
    }

    switch (e.whichEvent()) {
      case pb.FromRadio_Event.neighbor:
        final n = e.neighbor;
        log(
          n.nodeId,
          HeardVia.beacon,
          pos: n.hasPos() ? LatLon.fromProto(n.pos) : null,
          rssi: n.hasRssiDbm() ? n.rssiDbm : null,
        );
      case pb.FromRadio_Event.text:
        final t = e.text;
        // a replayed message may already be in the chat: count it once
        if ((state.messages[t.src] ?? const <ChatMessage>[]).any((m) => !m.outgoing && m.msgId == t.msgId)) return;
        log(t.src, HeardVia.direct, rssi: t.hasRssiDbm() ? t.rssiDbm : null);
      case pb.FromRadio_Event.channelMessage:
        final c = e.channelMessage;
        final thread = state.channelMessages[c.channel] ?? const <ChannelMessage>[];
        if (thread.any((m) => !m.outgoing && m.src == c.src && m.msgId == c.msgId)) return;
        log(c.src, HeardVia.channel, rssi: c.hasRssiDbm() ? c.rssiDbm : null);
      case pb.FromRadio_Event.sos:
        final a = e.sos;
        final known = state.alerts.where((x) => x.src == a.src).firstOrNull;
        if (known != null && known.seq >= a.seq) return;
        log(a.src, HeardVia.sos, pos: a.hasPos() ? LatLon.fromProto(a.pos) : null);
      case pb.FromRadio_Event.peerIdent:
        log(e.peerIdent.nodeId, HeardVia.ident, name: decodeLenient(e.peerIdent.name));
      case pb.FromRadio_Event.delivered:
        final d = e.delivered;
        // receipts can repeat: count only the one that marks a message delivered
        if (!(state.messages[d.dest] ?? const <ChatMessage>[]).any((m) => _receiptFor(d, m))) return;
        log(d.dest, HeardVia.receipt, rssi: d.hasRssiDbm() ? d.rssiDbm : null);
        if (timed) _touchContact(d.dest);
      case pb.FromRadio_Event.linkPingResult:
        final r = e.linkPingResult;
        if (!r.answered) return;
        // reverse: how strongly our node heard its reply
        log(r.nodeId, HeardVia.ping, rssi: r.hasReverseRssiDbm() ? r.reverseRssiDbm : null);
        if (timed) _touchContact(r.nodeId);
      default:
        break;
    }
  }

  /// Whether receipt [d] marks outgoing message [m] delivered now, or proves
  /// an earlier receipt better (protocol 1.18).
  static bool _receiptFor(pb.Delivered d, ChatMessage m) =>
      m.outgoing &&
      (m.state != MsgState.delivered || d.proof > m.proof) &&
      ((d.clientMsgId != 0 && m.clientMsgId == d.clientMsgId) || (d.msgId != 0 && m.msgId == d.msgId));

  /// Notes that contact [id] was just heard from (the "seen" time in its chat).
  void _touchContact(int id) {
    final c = state.contacts[id];
    if (c == null) return;
    state = state.copyWith(
      contacts: {
        ...state.contacts,
        id: c.copyWith(lastSeen: _now()),
      },
    );
    _save();
  }

  /// Replaces the user's tags on [nodeId]'s journal entry.
  void setJournalTags(int nodeId, Iterable<String> tags) {
    state = state.copyWith(journal: state.journal.withTags(nodeId, tags));
    _save();
  }

  /// Replaces the user's note on [nodeId]'s journal entry.
  void setJournalNote(int nodeId, String note) {
    state = state.copyWith(journal: state.journal.withNote(nodeId, note));
    _save();
  }

  /// Removes [nodeId] from the journal (it is logged again if heard again).
  void forgetJournalEntry(int nodeId) {
    state = state.copyWith(journal: state.journal.forget(nodeId));
    _save();
  }

  void _onText(pb.TextMessage t, {required bool replayed}) {
    final thread = state.messages[t.src] ?? const <ChatMessage>[];
    // de-duplicate by (src, msg_id): a replayed message may already be here
    if (thread.any((m) => !m.outgoing && m.msgId == t.msgId)) return;
    final msg = ChatMessage(
      peer: t.src,
      outgoing: false,
      text: decodeLenient(t.text),
      at: _now(),
      msgId: t.msgId,
      replayed: replayed,
      rssiDbm: t.hasRssiDbm() ? t.rssiDbm : null,
      relays: t.hasRelays() ? t.relays : null,
    );
    final contacts = Map<int, Contact>.of(state.contacts);
    contacts[t.src] = (contacts[t.src] ?? Contact(nodeId: t.src)).copyWith(lastSeen: _now());
    // a coverage walk's ping or a reaction: kept in the chat, but no unread
    // count or notification (reactions must never make a notification storm)
    // an ignored node's messages are kept, but never counted or notified
    final quiet =
        msg.text.startsWith('[Coverage] ') ||
        parseMeshText(msg.text) is ReactionText ||
        ref.read(ignoredNodesProvider).contains(t.src);
    state = state.copyWith(
      messages: {
        ...state.messages,
        t.src: [...thread, msg],
      },
      contacts: contacts,
      unread: quiet ? null : {...state.unread, t.src: (state.unread[t.src] ?? 0) + 1},
    );
    _takeWaypoint(msg.text, t.src, peer: t.src);
    _save();
    if (!quiet && !ref.read(appForegroundProvider)) {
      unawaited(
        ref
            .read(meshAlertsProvider)
            .textReceived(
              peer: t.src,
              from: state.nameOf(t.src),
              text: _notificationText(msg.text),
              thread: _thread(DmThread(t.src)),
            )
            .catchError((Object _) {}),
      );
    }
  }

  void _onDelivered(pb.Delivered d) {
    final thread = state.messages[d.dest];
    if (thread == null) return;
    var changed = false;
    final updated = [
      for (final m in thread)
        if (_receiptFor(d, m))
          () {
            changed = true;
            return _logged(
              m,
              m.copyWith(
                state: MsgState.delivered,
                msgId: d.msgId == 0 ? null : d.msgId,
                rssiDbm: d.hasRssiDbm() ? d.rssiDbm : null,
                proof: d.proof,
              ),
            );
          }()
        else
          m,
    ];
    if (!changed) return; // receipts can repeat: idempotent
    // A DM that waited for the other node to be heard: say when it gets there.
    final waited = thread.where((m) => _receiptFor(d, m) && m.state == MsgState.sent && m.held).firstOrNull;
    state = state.copyWith(messages: {...state.messages, d.dest: updated});
    _save();
    if (waited != null && !ref.read(appForegroundProvider)) {
      unawaited(
        ref
            .read(meshAlertsProvider)
            .radioAlert(
              id: waited.clientMsgId,
              title: 'Delivered to ${state.nameOf(d.dest)}',
              body: _notificationText(waited.text),
            )
            .catchError((Object _) {}),
      );
    }
  }

  void _onSos(pb.SosAlert a, {required bool replayed}) {
    final existing = state.alerts.where((x) => x.src == a.src).firstOrNull;
    if (existing != null && existing.seq >= a.seq) return;
    // a new SOS from this node (re-sends with a higher seq update it quietly)
    if (existing == null && !ref.read(appForegroundProvider)) {
      unawaited(
        ref
            .read(meshAlertsProvider)
            .sosReceived(src: a.src, from: state.nameOf(a.src), text: decodeLenient(a.text))
            .catchError((Object _) {}),
      );
    }
    final entry = SosAlertEntry(
      src: a.src,
      seq: a.seq,
      receivedAt: _now(),
      pos: a.hasPos() ? LatLon.fromProto(a.pos) : null,
      accuracyM: a.hasAccuracyM() ? a.accuracyM : null,
      batteryPct: a.hasBatteryPct() ? a.batteryPct : null,
      text: decodeLenient(a.text),
      replayed: replayed,
    );
    state = state.copyWith(
      alerts: [
        entry,
        for (final x in state.alerts)
          if (x.src != a.src) x,
      ],
    );
    _save();
  }

  void _onSosAck(pb.SosAckReceived a) {
    final own = state.ownSos;
    final same = own.acks.where((x) => x.responder == a.responder && x.seq == a.seq).firstOrNull;
    if (same != null && same.proof >= a.proof) return; // a repeat, no better proven
    state = state.copyWith(
      ownSos: OwnSos(
        active: own.active,
        text: own.text,
        startedAt: own.startedAt,
        acks: [
          for (final x in own.acks)
            if (!identical(x, same)) x,
          SosAck(responder: a.responder, seq: a.seq, at: same?.at ?? _now(), proof: a.proof),
        ],
      ),
    );
    _save();
  }

  void _onNeighbor(pb.Neighbor n) {
    final pos = n.hasPos() ? LatLon.fromProto(n.pos) : null;
    final now = _now();
    state = state.copyWith(
      neighbors: {
        ...state.neighbors,
        n.nodeId: Neighbor(
          nodeId: n.nodeId,
          lastSeen: now,
          pos: pos ?? state.neighbors[n.nodeId]?.pos,
          rssiDbm: n.hasRssiDbm() ? n.rssiDbm : state.neighbors[n.nodeId]?.rssiDbm,
        ),
      },
      contacts: state.contacts.containsKey(n.nodeId)
          ? {...state.contacts, n.nodeId: state.contacts[n.nodeId]!.copyWith(lastSeen: now, pos: pos)}
          : null,
    );
    if (state.contacts.containsKey(n.nodeId)) _save();
  }

  NodeTelemetry _onTelemetry(pb.NodeTelemetry t) {
    final reading = NodeTelemetry(
      nodeId: t.nodeId,
      heardAt: _now().subtract(Duration(seconds: t.ageS)),
      batteryPct: t.hasBatteryPct() && t.batteryPct <= 100 ? t.batteryPct : null,
      batteryMv: t.hasBatteryMv() ? t.batteryMv : null,
      uptime: t.hasUptimeS() ? Duration(seconds: t.uptimeS) : null,
    );
    state = state.copyWith(telemetry: {...state.telemetry, t.nodeId: reading});
    return reading;
  }

  /// Whether the connected node reports neighbors' telemetry (protocol 1.12).
  bool get nodeCanTelemetry {
    final s = _link.state;
    return s is LinkUp && s.info.protocolMinor >= 12;
  }

  /// Asks the connected node for the latest telemetry it holds for [node] (a
  /// neighbor, or the node itself) and keeps it in [MeshState.telemetry].
  /// Null when it holds none (older firmware on that node, not heard
  /// directly, or it shares none) or this node cannot say (before 1.12).
  Future<NodeTelemetry?> requestTelemetry(int node) async {
    final session = _link.session;
    if (session == null || !nodeCanTelemetry) return null;
    try {
      final r = await session.request(pb.ToRadio(getTelemetry: pb.GetTelemetry(nodeId: node)));
      return r.hasNodeTelemetry() ? _onTelemetry(r.nodeTelemetry) : null;
    } on NodeError catch (e) {
      if (e.code == pb.Error_Code.NOT_FOUND) return null;
      rethrow;
    }
  }

  void _onPeerIdent(pb.PeerIdent p) {
    final old = state.contacts[p.nodeId];
    final name = decodeLenient(p.name);
    state = state.copyWith(
      contacts: {
        ...state.contacts,
        p.nodeId: (old ?? Contact(nodeId: p.nodeId)).copyWith(
          name: (old?.name.isNotEmpty ?? false) ? old!.name : name,
          lastSeen: _now(),
          ed25519Hex: p.ed25519Pub.length == 32 ? hexEncode(p.ed25519Pub) : old?.ed25519Hex,
        ),
      },
    );
    _save();
    // The node now holds this peer's key: send what waited for it. That covers a
    // contact the phone already knew whose key the node had lost (NO_KEY).
    final session = _link.session;
    if (session != null) _releaseHeld(session, [p.nodeId]);
  }

  void _onKeyChange(pb.KeyChange k) {
    final old = state.contacts[k.nodeId] ?? Contact(nodeId: k.nodeId, name: decodeLenient(k.name));
    state = state.copyWith(
      contacts: {
        ...state.contacts,
        k.nodeId: old.copyWith(
          keyChanged: true,
          pendingKeyHex: k.ed25519Pub.length == 32 ? hexEncode(k.ed25519Pub) : null,
        ),
      },
    );
    _save();
  }

  void _onChannelMessage(pb.ChannelMessage c, {required bool replayed}) {
    final thread = state.channelMessages[c.channel] ?? const <ChannelMessage>[];
    if (thread.any((m) => !m.outgoing && m.src == c.src && m.msgId == c.msgId)) return;
    final msg = ChannelMessage(
      channel: c.channel,
      outgoing: false,
      src: c.src,
      text: decodeLenient(c.text),
      at: _now(),
      msgId: c.msgId,
      replayed: replayed,
      rssiDbm: c.hasRssiDbm() ? c.rssiDbm : null,
    );
    // reactions are folded into their message: no unread count, no notification
    final reaction = parseMeshText(msg.text) is ReactionText;
    state = state.copyWith(
      channelMessages: {
        ...state.channelMessages,
        c.channel: [...thread, msg],
      },
      channelUnread: reaction ? null : {...state.channelUnread, c.channel: (state.channelUnread[c.channel] ?? 0) + 1},
    );
    _takeWaypoint(msg.text, c.src, channel: c.channel);
    _save();
    if (!reaction &&
        !ref.read(appForegroundProvider) &&
        !ref.read(ignoredNodesProvider).contains(c.src) &&
        _channelMayNotify(c.channel, msg.text, thread)) {
      unawaited(
        ref
            .read(meshAlertsProvider)
            .textReceived(
              // one notification per channel, kept apart from the sender's DMs
              peer: c.channel.hashCode | 0x20000000,
              from: '#${c.channel} · ${state.nameOf(c.src)}',
              text: _notificationText(msg.text),
              thread: _thread(ChannelThread(c.channel)),
            )
            .catchError((Object _) {}),
      );
    }
  }

  /// Whether a message in [channel] passes that channel's notification mode.
  bool _channelMayNotify(String channel, String text, List<ChannelMessage> thread) {
    switch (ref.read(channelNotifProvider.notifier).modeOf(channel)) {
      case ChannelNotifMode.all:
        return true;
      case ChannelNotifMode.muted:
        return false;
      case ChannelNotifMode.mentions:
        final own = state.nodeId;
        final s = _link.state;
        return mentionsMe(
          text,
          ownName: s is LinkUp ? decodeLenient(s.info.name) : '',
          ownRefs: {
            if (own != null)
              for (final m in thread)
                if (m.outgoing) ?messageRef(own, m.msgId),
          },
        );
    }
  }

  // --------------------------------------------------------------- actions --

  /// Adds a contact from a card. Throws [NodeError] (e.g. `KEY_REJECTED`) or
  /// [StateError] when not connected.
  Future<void> addContact(ContactCard card) async {
    final session = _link.session;
    if (session == null) throw StateError('Not connected to a node');
    await session.request(
      pb.ToRadio(
        addContact: pb.AddContact(nodeId: card.nodeId, ed25519Pub: card.ed25519Pub, name: card.name),
      ),
    );
    if (!ref.mounted) return;
    final old = state.contacts[card.nodeId];
    state = state.copyWith(
      contacts: {
        ...state.contacts,
        card.nodeId: (old ?? Contact(nodeId: card.nodeId)).copyWith(
          name: card.name.isNotEmpty ? card.name : old?.name,
          ed25519Hex: hexEncode(card.ed25519Pub),
          pinned: true,
          keyChanged: false,
          clearPendingKey: true,
        ),
      },
    );
    _save();
    unawaited(refreshContacts());
  }

  /// Queues a DM to [peer]. It is sent now if the link is up, else on the next
  /// connect. Returns its client message ID, to follow its delivery.
  Future<int> sendText(int peer, String text) async {
    final cmid = 1 + _rng.nextInt(0x7FFFFFFE);
    final msg = ChatMessage(
      peer: peer,
      outgoing: true,
      text: text,
      at: _now(),
      state: MsgState.pending,
      clientMsgId: cmid,
      awaitingKey: !_hasKey(peer),
    );
    state = state.copyWith(
      messages: {
        ...state.messages,
        peer: [...?state.messages[peer], msg],
      },
    );
    _save();
    final session = _link.session;
    if (session == null) return cmid;
    if (!_hasKey(peer)) {
      // never hand it to the node: with no key it would not be sealed for this peer
      unawaited(requestKey(peer).then<void>((_) {}, onError: (Object _) {}));
      return cmid;
    }
    await _deliver(session, msg);
    return cmid;
  }

  bool _hasKey(int peer) => state.contacts.containsKey(peer);

  /// Whether the connected node can ask a heard node for its key (protocol 1.4).
  bool get nodeCanRequestKey {
    final s = _link.state;
    return s is LinkUp && s.info.protocolMinor >= 4 && !s.info.legacy;
  }

  final Map<int, Completer<LinkPingOutcome>> _pingWaits = {};

  /// Whether the connected node can ping a neighbor both ways (protocol 1.9).
  bool get nodeCanLinkPing {
    final s = _link.state;
    return s is LinkUp && s.info.protocolMinor >= 9;
  }

  /// Pings [node], which our radio must hear directly, and returns how strongly
  /// each side heard the other. Throws [NodeError] (NOT_FOUND: not heard
  /// directly; RATE_LIMITED: one ping at a time, 5 s apart) or [StateError].
  Future<LinkPingOutcome> linkPing(int node) async {
    final session = _link.session;
    if (session == null || !nodeCanLinkPing) throw StateError('This node cannot ping from the app.');
    final done = Completer<LinkPingOutcome>();
    _pingWaits[node] = done;
    final clock = Stopwatch()..start();
    try {
      await session.request(pb.ToRadio(linkPing: pb.LinkPing(nodeId: node)));
    } on Object {
      _pingWaits.remove(node);
      rethrow;
    }
    // the node gives up after 10 s and says so; this only covers a lost link
    final o = await done.future.timeout(
      const Duration(seconds: 15),
      onTimeout: () {
        _pingWaits.remove(node);
        return LinkPingOutcome(node: node, answered: false);
      },
    );
    if (!o.answered) return o;
    return LinkPingOutcome(
      node: o.node,
      answered: true,
      forwardDbm: o.forwardDbm,
      reverseDbm: o.reverseDbm,
      elapsed: clock.elapsed,
    );
  }

  /// A hop's SNR when its radio gave none (TraceResult, protocol 1.20).
  static const kTraceSnrUnknown = -128;

  final Map<int, Completer<PathTrace>> _traceWaits = {};

  /// Whether the connected node can trace a path through relays (protocol 1.10).
  bool get nodeCanTrace {
    final s = _link.state;
    return s is LinkUp && s.info.protocolMinor >= 10;
  }

  /// Traces the path to [node] and back, through up to [maxHops] relays each
  /// way (1-8; 0 = the node's default, 5). Throws [NodeError] (RATE_LIMITED:
  /// one trace at a time, 30 s apart; BAD_ARGUMENT) or [StateError].
  Future<PathTrace> traceroute(int node, {int maxHops = 0}) async {
    final session = _link.session;
    if (session == null || !nodeCanTrace) throw StateError('This node cannot trace a route from the app.');
    final done = Completer<PathTrace>();
    _traceWaits[node] = done;
    try {
      await session.request(
        pb.ToRadio(
          traceroute: pb.Traceroute(nodeId: node, maxHops: maxHops),
        ),
      );
    } on Object {
      _traceWaits.remove(node);
      rethrow;
    }
    // the node gives up after 45 s and says so; this only covers a lost link
    return done.future.timeout(
      const Duration(seconds: 55),
      onTimeout: () {
        _traceWaits.remove(node);
        final t = PathTrace.unanswered(target: node, at: _now());
        _recordTrace(t);
        return t;
      },
    );
  }

  void _onTraceResult(pb.TraceResult r) {
    final waiting = _traceWaits.remove(r.nodeId);
    if (waiting == null || waiting.isCompleted) return;
    final at = _now();
    // 1.20: an SNR per hop, -128 where that radio gave none; lists of another
    // length (or none, from older nodes) carry no SNR at all
    List<TraceStep> steps(List<int> nodes, List<int> rssi, List<int> snr) => [
      for (var i = 0; i < nodes.length && i < rssi.length; i++)
        TraceStep(
          node: nodes[i],
          rssiDbm: rssi[i],
          snrQdb: snr.length == nodes.length && snr[i] != kTraceSnrUnknown ? snr[i] : null,
        ),
    ];
    final t = r.answered
        ? PathTrace(
            target: r.nodeId,
            answered: true,
            at: at,
            out: steps(r.forwardNodes, r.forwardRssiDbm, r.forwardSnrQdb),
            back: steps(r.backNodes, r.backRssiDbm, r.backSnrQdb),
          )
        : PathTrace.unanswered(target: r.nodeId, at: at);
    _recordTrace(t);
    waiting.complete(t);
  }

  void _recordTrace(PathTrace t) {
    if (!ref.mounted || state.nodeId == null) return;
    state = state.copyWith(traces: recordTrace(state.traces, t));
    _save();
  }

  /// Forgets the saved traceroutes of this radio.
  void clearTraces() {
    if (state.traces.isEmpty) return;
    state = state.copyWith(traces: const []);
    _save();
  }

  /// Whether the connected node's transmitter can be switched from the app
  /// (SetTx, protocol 1.8). Older firmware needs `tx on` on its serial console.
  bool get nodeCanSetTx {
    final s = _link.state;
    return s is LinkUp && s.info.protocolMinor >= 8;
  }

  /// Turns the node's transmitter on or off (saved on the node), then reads
  /// back its status. Turning it on sends what was waiting. Throws [NodeError]
  /// (for example SEND_FAILED: switched, but not saved) or [StateError].
  Future<void> setTransmit(bool on) async {
    final session = _link.session;
    if (session == null || !nodeCanSetTx) throw StateError('This node cannot switch transmit from the app.');
    await session.request(pb.ToRadio(setTx: pb.SetTx(on: on)));
    final reply = await session.request(pb.ToRadio(getStatus: pb.GetStatus()));
    if (reply.hasStatus()) _applyTxOff(reply.status);
    if (on && !state.txOff) unawaited(_flushOutbox(session).catchError((Object _) {}));
  }

  /// Whether the connected node can be restarted from the app (Restart,
  /// protocol 1.13). Only radio boards restart themselves: a Pi node
  /// (ghostwaved, no `ghostwave-<board>` firmware name) answers UNKNOWN_REQUEST.
  bool get nodeCanRestart {
    final s = _link.state;
    return s is LinkUp && s.info.protocolMinor >= 13 && s.info.firmware.startsWith('ghostwave-');
  }

  /// Asks the node to restart. It answers first, then restarts about 1.5 s
  /// later: the link drops and reconnects by itself. Throws [NodeError] or
  /// [StateError].
  Future<void> restartNode() async {
    final session = _link.session;
    if (session == null || !nodeCanRestart) throw StateError('This node cannot restart from the app.');
    await session.request(pb.ToRadio(restart: pb.Restart()));
  }

  /// Whether to offer firmware updates for the connected node: every radio
  /// board gets the entry, and the update screen says why when a board can't
  /// take one over the link (too old, or a board with a single firmware slot).
  bool get nodeIsRadioBoard {
    final s = _link.state;
    return s is LinkUp && s.info.firmware.startsWith('ghostwave-');
  }

  /// Whether the connected node can be powered off from the app (PowerOff,
  /// protocol 1.16). Only radio boards: a Pi node answers UNKNOWN_REQUEST.
  bool get nodeCanPowerOff {
    final s = _link.state;
    return s is LinkUp && s.info.protocolMinor >= 16 && s.info.firmware.startsWith('ghostwave-');
  }

  /// Asks the node to power off. It answers first, then powers off about
  /// 1.5 s later, and stays off until someone wakes the board. Refused while
  /// an SOS runs. Throws [NodeError] or [StateError].
  Future<void> powerOffNode() async {
    final session = _link.session;
    if (session == null || !nodeCanPowerOff) throw StateError('This node cannot power off from the app.');
    await session.request(pb.ToRadio(powerOff: pb.PowerOff()));
  }

  /// Whether the connected node takes radio and device settings from the app
  /// (GetSettings / SetSettings, protocol 1.11).
  bool get nodeCanSettings {
    final s = _link.state;
    return s is LinkUp && s.info.protocolMinor >= 11;
  }

  /// Reads the node's settings and limits. Throws [NodeError] or [StateError].
  Future<pb.Settings> readNodeSettings() async {
    final session = _link.session;
    if (session == null || !nodeCanSettings) throw StateError('This node cannot change settings from the app.');
    final reply = await session.request(pb.ToRadio(getSettings: pb.GetSettings()));
    if (!reply.hasSettings()) throw StateError('The node answered without its settings.');
    return reply.settings;
  }

  /// Changes the fields set in [change] on the node (all or none) and returns
  /// the settings as they are now. Throws [NodeError] (BAD_ARGUMENT names the
  /// field) or [StateError].
  Future<pb.Settings> changeNodeSettings(pb.Settings change) async {
    final session = _link.session;
    if (session == null || !nodeCanSettings) throw StateError('This node cannot change settings from the app.');
    await session.request(pb.ToRadio(setSettings: change));
    if (change.hasName()) await _link.rehello(); // NodeInfo carries the name
    return readNodeSettings();
  }

  /// Asks a node in radio range for its key now. Returning means the node asked,
  /// not that the key came: it arrives later as a contact. Throws [NodeError].
  Future<void> requestKey(int peer) async {
    final session = _link.session;
    if (session == null || !nodeCanRequestKey) return;
    await session.request(pb.ToRadio(requestKey: pb.RequestKey(nodeId: peer)));
  }

  /// Sends what was held for [peers], whose keys the node now has.
  void _releaseHeld(LinkSession session, Iterable<int> peers) {
    for (final peer in peers) {
      for (final m in state.messages[peer] ?? const <ChatMessage>[]) {
        if (m.outgoing && m.state == MsgState.pending) unawaited(_deliver(session, m));
      }
    }
  }

  /// A received part's text without its "(2/3#a7) " label, for a notification.
  static String _notificationText(String text) {
    if (parseCheckIn(text) case final c?) return 'Check-in: ${c.kind.label}';
    switch (parseWaypoint(text)) {
      case WaypointPut(:final kind, :final name):
        return 'Waypoint: ${kind.label} · $name';
      case WaypointRemoval(:final name):
        return name.isEmpty ? 'Waypoint removed' : 'Waypoint removed: $name';
      case null:
        break;
    }
    final p = parsePart(text);
    return p == null ? friendlyText(text) : 'Part ${p.index} of ${p.total}: ${friendlyText(p.body)}';
  }

  /// Sends [text], in labelled parts if it is too long for one radio message.
  /// Each part is its own message, with its own delivery state and retry.
  Future<void> sendMessage(int peer, String text, int maxBytes) async {
    for (final part in splitMessage(text, maxBytes)) {
      await sendText(peer, part);
    }
  }

  /// Whether the connected node can take back a held DM (protocol 1.15).
  bool get nodeCanCancelSend {
    final s = _link.state;
    return s is LinkUp && s.info.protocolMinor >= 15;
  }

  /// Takes back [m], a DM the node still holds for a node it has not heard
  /// ([ChatMessage.held]). It is then marked failed, so Send again works.
  /// Returns whether copies the node had already passed to other nodes may
  /// still arrive (a receipt then still marks it delivered). Throws
  /// [NodeError] (NOT_FOUND: already passed on or delivered) or [StateError]
  /// when not connected.
  Future<bool> cancelHeld(ChatMessage m) async {
    final session = _link.session;
    if (session == null) throw StateError('not connected to a node');
    final r = await session.request(pb.ToRadio(cancelSend: pb.CancelSend(msgId: m.msgId)));
    final copiesOut = r.sendCancelled.copiesOut;
    _update(
      m,
      (cur) => cur.state == MsgState.delivered
          ? cur
          : cur.copyWith(
              state: MsgState.failed,
              held: false,
              error: copiesOut ? 'Cancelled here; copies already passed on may still arrive' : 'Cancelled: not sent',
            ),
    );
    return copiesOut;
  }

  /// Sends a failed message again.
  Future<void> retry(ChatMessage m) async {
    _replace(m, m.copyWith(state: MsgState.pending, clearError: true));
    final session = _link.session;
    if (session != null && _hasKey(m.peer)) await _deliver(session, m);
  }

  Future<void> _flushOutbox(LinkSession session) async {
    final pending = [
      for (final l in state.messages.values)
        for (final m in l)
          if (m.outgoing && m.state == MsgState.pending && _hasKey(m.peer)) m,
    ]..sort((a, b) => a.at.compareTo(b.at));
    for (final m in pending) {
      if (session.isClosed || !ref.mounted) return;
      await _deliver(session, m);
    }
    final pendingChannel = [
      for (final l in state.channelMessages.values)
        for (final m in l)
          if (m.outgoing && m.state == MsgState.pending) m,
    ]..sort((a, b) => a.at.compareTo(b.at));
    for (final m in pendingChannel) {
      if (session.isClosed || !ref.mounted) return;
      await _deliverChannel(session, m);
    }
  }

  Future<void> _deliver(LinkSession session, ChatMessage m) async {
    if (!_inFlight.add(m.clientMsgId)) return;
    try {
      final r = await session.request(
        pb.ToRadio(
          sendText: pb.SendText(dest: m.peer, text: utf8.encode(m.text), clientMsgId: m.clientMsgId),
        ),
      );
      _update(
        m,
        (cur) => cur.state == MsgState.delivered
            ? cur
            : cur.copyWith(
                state: MsgState.sent,
                msgId: r.sendQueued.msgId,
                held: r.sendQueued.held,
                awaitingKey: false,
              ),
      );
    } on NodeError catch (e) {
      if (e.code == pb.Error_Code.NO_KEY) {
        // The node asked the peer for its key; this goes out once it arrives.
        _update(m, (cur) => cur.copyWith(state: MsgState.pending, awaitingKey: true, clearError: true));
      } else {
        _update(m, (cur) => cur.copyWith(state: MsgState.failed, error: e.message));
      }
    } on Object {
      // link dropped or timed out: stays pending, sent again on reconnect
    } finally {
      _inFlight.remove(m.clientMsgId);
    }
  }

  void _update(ChatMessage m, ChatMessage Function(ChatMessage) f) {
    if (!ref.mounted) return;
    final thread = state.messages[m.peer];
    if (thread == null) return;
    final updated = [for (final x in thread) x.clientMsgId == m.clientMsgId && x.outgoing ? _logged(x, f(x)) : x];
    state = state.copyWith(messages: {...state.messages, m.peer: updated});
    _save();
  }

  /// [after] with what changed since [before] added to its journey.
  ChatMessage _logged(ChatMessage before, ChatMessage after) {
    final journey = journeyAfter(before, after, _now());
    return identical(journey, before.journey) && identical(after.journey, before.journey)
        ? after
        : after.copyWith(journey: journey);
  }

  void _replace(ChatMessage old, ChatMessage now) => _update(old, (_) => now);

  /// Removes one DM from the history (on this phone only).
  void deleteMessage(ChatMessage m) {
    final thread = state.messages[m.peer];
    if (thread == null) return;
    state = state.copyWith(
      messages: {
        ...state.messages,
        m.peer: [
          for (final x in thread)
            if (!identical(x, m)) x,
        ],
      },
    );
    _save();
  }

  /// Adds a real position to [id]'s 24-hour trail (thinned, capped). Saved
  /// with the encrypted history. No-op before a node is connected.
  void recordTrail(int id, LatLon pos, DateTime at) => recordTrailAt(id, pos.lat, pos.lon, at);

  /// [recordTrail] with plain coordinates.
  void recordTrailAt(int id, double lat, double lon, DateTime at) {
    if (state.nodeId == null) return;
    final before = state.trails[id] ?? const <TrailFix>[];
    final after = addTrailFix(before, TrailFix(latitude: lat, longitude: lon, at: at), _now());
    if (identical(before, after)) return;
    state = state.copyWith(trails: {...state.trails, id: after});
    _save();
  }

  /// Forgets every trail on this phone.
  void clearTrails() {
    state = state.copyWith(trails: const {});
    _flushSave();
  }

  /// Saves an unsent draft in the encrypted node history.
  void setDraft(int peer, String text) {
    if (state.nodeId == null || state.drafts[peer] == text) return;
    final drafts = Map<int, String>.of(state.drafts);
    if (text.isEmpty) {
      drafts.remove(peer);
    } else {
      drafts[peer] = text;
    }
    state = state.copyWith(drafts: drafts);
    _save();
  }

  /// Deletes every DM and channel message, and unsent drafts, on this phone.
  /// Contacts, channels and SOS records stay; the node keeps its own data.
  void deleteAllMessages() {
    state = state.copyWith(
      messages: const {},
      unread: const {},
      channelMessages: const {},
      channelUnread: const {},
      drafts: const {},
    );
    _flushSave();
  }

  /// Deletes the whole conversation with [peer] (on this phone only).
  void deleteThread(int peer) {
    state = state.copyWith(
      messages: {...state.messages}..remove(peer),
      unread: {...state.unread}..remove(peer),
      drafts: {...state.drafts}..remove(peer),
    );
    _save();
  }

  /// Accepts the new key a contact announced (KeyChange): the node pins it.
  /// Throws [NodeError] or [StateError] when not connected.
  Future<void> acceptKeyChange(int peer) async {
    final c = state.contacts[peer];
    final key = c?.pendingKeyHex == null ? null : hexDecode(c!.pendingKeyHex!);
    if (c == null || key == null || key.length != 32) throw StateError('No new key to accept');
    await addContact(ContactCard(nodeId: peer, ed25519Pub: key, name: c.name));
  }

  /// Keeps the old key (the node already does) and hides the warning. The
  /// contact stays unverified until its QR code is scanned again.
  void rejectKeyChange(int peer) {
    final c = state.contacts[peer];
    if (c == null) return;
    state = state.copyWith(
      contacts: {...state.contacts, peer: c.copyWith(keyChanged: false, pinned: false, clearPendingKey: true)},
    );
    _save();
  }

  // -------------------------------------------------------------- channels --

  /// Whether the connected node speaks protocol 1.1 (channels, SetName).
  bool get nodeSupportsChannels {
    final s = _link.state;
    return s is LinkUp && s.info.protocolMinor >= 1 && s.info.maxChannelTextBytes > 0;
  }

  /// Reloads the node's channel list (protocol 1.1 nodes only).
  Future<void> refreshChannels() async {
    final session = _link.session;
    if (session == null || !nodeSupportsChannels) return;
    final List<pb.Channel> list;
    try {
      list = await session.listChannels();
      // radio firmware keeps channels in RAM: after a reboot, join them again
      final firmware = (_link.state as LinkUp).info.firmware;
      if (firmware.startsWith('ghostwave-')) {
        final held = {for (final c in list) c.name};
        for (final c in state.channels.values) {
          if (held.contains(c.name)) continue;
          final psk = hexDecode(c.pskHex);
          if (psk == null) continue;
          await session.request(
            pb.ToRadio(
              addChannel: pb.AddChannel(name: c.name, psk: psk),
            ),
          );
          list.add(pb.Channel(name: c.name, psk: psk));
        }
      }
    } on Object {
      return;
    }
    if (!ref.mounted) return;
    state = state.copyWith(
      channels: {for (final c in list) c.name: GroupChannel(name: c.name, pskHex: hexEncode(c.psk))},
    );
    _save();
  }

  /// Joins [card]'s channel on the node. Throws [NodeError] / [StateError].
  Future<void> joinChannel(ChannelCard card) async {
    final session = _link.session;
    if (session == null) throw StateError('Not connected to a node');
    if (!nodeSupportsChannels) throw StateError('Group channels are not available on this node.');
    await session.request(
      pb.ToRadio(
        addChannel: pb.AddChannel(name: card.name, psk: card.psk),
      ),
    );
    if (!ref.mounted) return;
    state = state.copyWith(
      channels: {
        ...state.channels,
        card.name: GroupChannel(name: card.name, pskHex: hexEncode(card.psk)),
      },
    );
    _save();
    unawaited(refreshChannels());
  }

  /// Makes a new channel with a random key and joins it.
  Future<ChannelCard> createChannel(String name) async {
    final psk = Uint8List.fromList(List<int>.generate(32, (_) => _rng.nextInt(256)));
    final card = ChannelCard(name: name, psk: psk);
    await joinChannel(card);
    return card;
  }

  /// Leaves [name] on the node; the history on this phone is deleted too.
  Future<void> leaveChannel(String name) async {
    final session = _link.session;
    if (session == null) throw StateError('Not connected to a node');
    try {
      await session.request(pb.ToRadio(removeChannel: pb.RemoveChannel(name: name)));
    } on NodeError catch (e) {
      if (e.code != pb.Error_Code.NOT_FOUND) rethrow;
    }
    if (!ref.mounted) return;
    state = state.copyWith(
      channels: {...state.channels}..remove(name),
      channelMessages: {...state.channelMessages}..remove(name),
      channelUnread: {...state.channelUnread}..remove(name),
    );
    _save();
  }

  /// Queues a channel message; sent now if the link is up, else on reconnect.
  Future<void> sendChannelText(String channel, String text) async {
    final msg = ChannelMessage(
      channel: channel,
      outgoing: true,
      text: text,
      at: _now(),
      state: MsgState.pending,
      clientMsgId: 1 + _rng.nextInt(0x7FFFFFFE),
    );
    state = state.copyWith(
      channelMessages: {
        ...state.channelMessages,
        channel: [...?state.channelMessages[channel], msg],
      },
    );
    _save();
    final session = _link.session;
    if (session != null) await _deliverChannel(session, msg);
  }

  /// Sends [text] to [channel], in labelled parts (`message_split.dart`) if
  /// it is too long for one radio message. Each part floods on its own, with
  /// no receipts, so a part can be lost; the channel view joins what arrives.
  Future<void> sendChannelMessage(String channel, String text, int maxBytes) async {
    for (final part in splitMessage(text, maxBytes)) {
      await sendChannelText(channel, part);
    }
  }

  /// Sends a failed channel message again.
  Future<void> retryChannel(ChannelMessage m) async {
    _updateChannel(m, (cur) => cur.copyWith(state: MsgState.pending, clearError: true));
    final session = _link.session;
    if (session != null) await _deliverChannel(session, m);
  }

  Future<void> _deliverChannel(LinkSession session, ChannelMessage m) async {
    if (!_inFlight.add(m.clientMsgId)) return;
    try {
      final r = await session.request(
        pb.ToRadio(
          sendChannelText: pb.SendChannelText(
            channel: m.channel,
            text: utf8.encode(m.text),
            clientMsgId: m.clientMsgId,
          ),
        ),
      );
      _updateChannel(m, (cur) => cur.copyWith(state: MsgState.sent, msgId: r.sendQueued.msgId));
    } on NodeError catch (e) {
      _updateChannel(m, (cur) => cur.copyWith(state: MsgState.failed, error: e.message));
    } on Object {
      // link dropped or timed out: stays pending, sent again on reconnect
    } finally {
      _inFlight.remove(m.clientMsgId);
    }
  }

  void _updateChannel(ChannelMessage m, ChannelMessage Function(ChannelMessage) f) {
    if (!ref.mounted) return;
    final thread = state.channelMessages[m.channel];
    if (thread == null) return;
    final updated = [for (final x in thread) x.clientMsgId == m.clientMsgId && x.outgoing ? f(x) : x];
    state = state.copyWith(channelMessages: {...state.channelMessages, m.channel: updated});
    _save();
  }

  /// Clears [channel]'s unread count.
  void markChannelRead(String channel) {
    if ((state.channelUnread[channel] ?? 0) == 0) return;
    state = state.copyWith(channelUnread: {...state.channelUnread, channel: 0});
  }

  /// Removes one channel message from the history (on this phone only).
  void deleteChannelMessage(ChannelMessage m) {
    final thread = state.channelMessages[m.channel];
    if (thread == null) return;
    state = state.copyWith(
      channelMessages: {
        ...state.channelMessages,
        m.channel: [
          for (final x in thread)
            if (!identical(x, m)) x,
        ],
      },
    );
    _save();
  }

  /// Deletes [channel]'s history on this phone (stays joined).
  void clearChannelHistory(String channel) {
    state = state.copyWith(
      channelMessages: {...state.channelMessages}..remove(channel),
      channelUnread: {...state.channelUnread}..remove(channel),
    );
    _save();
  }

  // ------------------------------------------------------------ node name --

  /// Renames the node (`SetName`, protocol 1.1) and refreshes its `NodeInfo`.
  Future<void> setNodeName(String name) async {
    final session = _link.session;
    if (session == null) throw StateError('Not connected to a node');
    final s = _link.state;
    if (s is! LinkUp || s.info.protocolMinor < 1 || s.info.legacy) {
      throw StateError('This node cannot be renamed from the app.');
    }
    await session.request(pb.ToRadio(setName: pb.SetName(name: name)));
    await _link.rehello();
  }

  /// Records our own position after the app sent it (`SetOwnPosition`).
  void noteOwnPosition(LatLon p) => state = state.copyWith(ownPos: p);

  /// Clears [peer]'s unread count.
  void markRead(int peer) {
    if ((state.unread[peer] ?? 0) == 0) return;
    state = state.copyWith(unread: {...state.unread, peer: 0});
  }

  /// Raises (or updates) our SOS. Throws [NodeError] (e.g. `RATE_LIMITED`).
  Future<void> startSos(String text) async {
    final session = _link.session;
    if (session == null) throw StateError('Not connected to a node');
    final t = truncateUtf8(text.trim(), kMaxSosTextBytes);
    await session.request(pb.ToRadio(sosStart: pb.SosStart(text: utf8.encode(t))));
    if (!ref.mounted) return;
    final own = state.ownSos;
    state = state.copyWith(
      ownSos: OwnSos(
        active: true,
        text: t,
        startedAt: own.active ? own.startedAt : _now(),
        acks: own.active ? own.acks : const [],
      ),
    );
    _save();
  }

  /// Stops our SOS.
  Future<void> stopSos() async {
    final session = _link.session;
    if (session == null) throw StateError('Not connected to a node');
    await session.request(pb.ToRadio(sosStop: pb.SosStop()));
    if (!ref.mounted) return;
    final own = state.ownSos;
    state = state.copyWith(
      ownSos: OwnSos(text: own.text, startedAt: own.startedAt, acks: own.acks),
    );
    _save();
  }

  /// Acknowledges [src]'s SOS. Throws [NodeError] (`NOT_FOUND`).
  Future<void> ackSos(int src) async {
    final session = _link.session;
    if (session == null) throw StateError('Not connected to a node');
    await session.request(pb.ToRadio(sosAck: pb.SosAck(nodeId: src)));
    if (!ref.mounted) return;
    _setAlert(src, (a) => a.copyWith(acked: true));
  }

  /// Hides [src]'s banner (the alert stays on the SOS screen).
  void dismissAlert(int src) => _setAlert(src, (a) => a.copyWith(dismissed: true));

  void _setAlert(int src, SosAlertEntry Function(SosAlertEntry) f) {
    state = state.copyWith(alerts: [for (final a in state.alerts) a.src == src ? f(a) : a]);
    _save();
  }

  // ------------------------------------------------------------- waypoints --

  /// Applies a received waypoint message (a DM from [peer] or a post in
  /// [channel]) to the book. Ordinary text is left alone.
  void _takeWaypoint(String text, int src, {int? peer, String? channel}) {
    final wp = parseWaypoint(text);
    if (wp == null || src == state.nodeId) return;
    state = state.copyWith(
      waypoints: state.waypoints.receive(src, wp, _now(), peer: peer, channel: channel),
    );
  }

  /// Replaces the waypoint book with [f] of it (the actions in
  /// waypoint_actions.dart send the messages).
  void updateWaypoints(WaypointBook Function(WaypointBook) f) {
    state = state.copyWith(waypoints: f(state.waypoints));
    _save();
  }

  // ------------------------------------------------ replies and reactions --

  /// Where a notification's Reply and Mark read actions go, with this node's
  /// ID so a reply saved while the app was closed reaches the right history.
  NotificationThread? _thread(ChatTarget target) {
    final own = state.nodeId;
    if (own == null) return null;
    // a locked app offers "Open to reply" instead of replying from the shade
    return NotificationThread(node: own, target: target, inlineReply: !ref.read(appLockedProvider));
  }

  /// Replies to the DM with reference [ref] (see `messageRef`). Long replies
  /// are split like any message; throws [ArgumentError] for an empty reply.
  Future<void> sendReply(int peer, String ref, String text, int maxBytes) =>
      sendMessage(peer, encodeReply(ref, text), maxBytes);

  /// Sets our reaction to [peer]'s thread message [ref]; [emoji] null takes it
  /// back. An earlier reaction of ours to the same message that has not left
  /// the phone yet is replaced, so changing one's mind costs no airtime.
  Future<void> react(int peer, String ref, String? emoji) async {
    final text = encodeReaction(ref, emoji);
    final thread = state.messages[peer] ?? const <ChatMessage>[];
    final stale = [
      for (final m in thread)
        if (_unsentReactionTo(m.outgoing, m.state, m.clientMsgId, m.text, ref)) m,
    ];
    for (final m in stale) {
      deleteMessage(m);
    }
    await sendText(peer, text);
  }

  /// Replies to the channel message [ref]. Throws [ArgumentError] when the
  /// reply is empty or does not fit [maxBytes] (channel messages are not split).
  Future<void> sendChannelReply(String channel, String ref, String text, int maxBytes) async {
    final encoded = encodeReply(ref, text);
    if (utf8.encode(encoded).length > maxBytes) throw ArgumentError.value(text, 'text', 'too long for one message');
    await sendChannelText(channel, encoded);
  }

  /// [react] for a channel message.
  Future<void> reactInChannel(String channel, String ref, String? emoji) async {
    final text = encodeReaction(ref, emoji);
    final thread = state.channelMessages[channel] ?? const <ChannelMessage>[];
    for (final m in thread.toList()) {
      if (_unsentReactionTo(m.outgoing, m.state, m.clientMsgId, m.text, ref)) deleteChannelMessage(m);
    }
    await sendChannelText(channel, text);
  }

  bool _unsentReactionTo(bool outgoing, MsgState s, int cmid, String text, String ref) =>
      outgoing &&
      (s == MsgState.pending || s == MsgState.failed) &&
      !_inFlight.contains(cmid) &&
      switch (parseMeshText(text)) {
        ReactionText(ref: final r) => r == ref,
        _ => false,
      };

  // ----------------------------------------------------------- persistence --

  void _save() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 400), _flushSave);
  }

  void _flushSave() {
    _saveTimer?.cancel();
    _saveTimer = null;
    final id = _snap.nodeId;
    final store = _store;
    if (id == null || store == null) return;
    final data = StoredMesh(
      contacts: _snap.contacts,
      messages: _snap.messages,
      alerts: _snap.alerts,
      ownSos: _snap.ownSos,
      channels: _snap.channels,
      channelMessages: _snap.channelMessages,
      drafts: _snap.drafts,
      trails: _snap.trails,
      journal: _snap.journal,
      signalLog: _snap.signalLog,
      waypoints: _snap.waypoints,
      telemetry: _snap.telemetry,
      traces: _snap.traces,
    );
    // a failed write (disk full, app dir gone) must not crash the app; the
    // next change tries again, and the user hears about it if it keeps failing
    unawaited(store.save(id, data).then((_) => _saveWorked(id), onError: (Object _) => _saveFailed(id)));
  }

  /// Saves that failed in a row; at [kSaveFailuresBeforeNotice] the chats
  /// list says chats are not being saved.
  int _saveFailures = 0;

  /// How many saves in a row must fail before the user is told.
  static const kSaveFailuresBeforeNotice = 2;

  void _saveWorked(int nodeId) {
    _saveFailures = 0;
    if (ref.mounted && state.nodeId == nodeId && state.historyProblem == HistoryProblem.notSaving) {
      state = state.copyWith(historyProblem: HistoryProblem.none);
    }
  }

  void _saveFailed(int nodeId) {
    _saveFailures++;
    if (_saveFailures < kSaveFailuresBeforeNotice || !ref.mounted || state.nodeId != nodeId) return;
    // a load problem says more about why chats are missing: keep it
    if (state.historyProblem == HistoryProblem.none) {
      state = state.copyWith(historyProblem: HistoryProblem.notSaving);
    }
  }

  /// Writes pending changes now (app going to background).
  void flush() => _flushSave();

  /// Forgets everything on this phone (app data reset): saved histories are
  /// deleted and the state is emptied. The node keeps its own data.
  Future<void> resetLocalData() async {
    _saveTimer?.cancel();
    _saveTimer = null;
    await _store?.deleteAll();
    if (!ref.mounted) return;
    state = const MeshState();
  }

  /// Replaces all saved history with [nodes] (restore). The link must be down;
  /// the matching history loads on the next connect.
  Future<void> replaceLocalData(Map<String, Map<String, Object?>> nodes) async {
    _saveTimer?.cancel();
    _saveTimer = null;
    await _store?.replaceAll(nodes);
    if (!ref.mounted) return;
    state = const MeshState();
  }
}
