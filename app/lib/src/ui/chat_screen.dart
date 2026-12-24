import 'dart:async';
import 'dart:math' show min;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../app/mesh_controller.dart';
import '../app/preferences.dart';
import '../app/providers.dart';
import '../data/chat_export.dart';
import '../data/message_groups.dart';
import '../data/message_refs.dart';
import '../data/message_split.dart';
import '../data/models.dart';
import '../link/contact_card.dart';
import '../gen/ghostwave.pb.dart' as pb;
import '../link/geo.dart';
import '../link/session.dart';
import 'chat_export_sheet.dart';
import 'connection_strip.dart';
import 'format.dart';
import 'node_details_screen.dart';
import 'link_ping.dart';
import 'message_bubble.dart';
import 'message_journey_sheet.dart';
import 'sarneg_screen.dart';
import 'trace_route.dart';
import 'theme.dart';
import 'thread_view.dart';
import 'widgets.dart';

/// Default DM limit if the node has not said (`NodeInfo.max_text_bytes`).
const int kDefaultMaxTextBytes = 73;

/// A DM thread with one contact.
/// Takes back a DM the node still holds, and says how it went.
Future<void> cancelHeldDm(BuildContext context, MeshController ctl, ChatMessage m) => cancelHeldDms(context, ctl, [m]);

/// Takes back every part of a DM the node still holds (a long message is sent
/// as several), and says how it went in one line.
Future<void> cancelHeldDms(BuildContext context, MeshController ctl, List<ChatMessage> parts) async {
  final messenger = ScaffoldMessenger.of(context);
  void say(String text) => messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text)));
  final held = [
    for (final p in parts)
      if (p.outgoing && p.state == MsgState.sent && p.held) p,
  ];
  var cancelled = 0, tooLate = 0;
  var copiesOut = false;
  Object? failure;
  for (final p in held) {
    try {
      copiesOut |= await ctl.cancelHeld(p);
      cancelled++;
    } on NodeError catch (e) {
      if (e.code == pb.Error_Code.NOT_FOUND) {
        tooLate++;
      } else {
        failure ??= e.message;
      }
    } on Object catch (e) {
      failure ??= 'Could not cancel: $e';
    }
  }
  if (failure != null && cancelled == 0) {
    say('$failure');
  } else if (cancelled == 0) {
    say('Too late: it was already passed on or delivered.');
  } else if (tooLate > 0 || cancelled < held.length) {
    say('Cancelled $cancelled of ${held.length} parts. The rest were already passed on or delivered.');
  } else {
    say(copiesOut ? 'Cancelled here. Copies already passed on may still arrive.' : 'Cancelled. It was not sent.');
  }
}

class ChatScreen extends ConsumerStatefulWidget {
  /// Creates the screen for [peer].
  const ChatScreen({required this.peer, super.key});

  /// The other node.
  final int peer;

  /// How long typing must pause before the draft is saved. Saving rewrites
  /// the encrypted history and updates the shared mesh state, so it must not
  /// happen on every keystroke.
  static const draftSaveDelay = Duration(milliseconds: 1500);

  @override
  ConsumerState<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends ConsumerState<ChatScreen> with ThreadJumper, WidgetsBindingObserver {
  Timer? _draftTimer;
  // read once here: ref may not be used in dispose, where the last save happens
  late final MeshController _meshCtl;

  final TextEditingController _text = TextEditingController();
  final TextEditingController _search = TextEditingController();
  bool _searching = false;
  int? _loadedNode;
  bool _restoringDraft = false;
  ReplyDraft? _replyTo;
  final FocusNode _composer = FocusNode();
  static const _quickReplies = ['Received', 'On my way', 'I’m OK', 'Need assistance'];

  @override
  void initState() {
    super.initState();
    _meshCtl = ref.read(meshProvider.notifier);
    _text.addListener(_onDraftChanged);
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ref.read(meshProvider.notifier).markRead(widget.peer);
    });
  }

  void _onDraftChanged() {
    if (!mounted || _restoringDraft) return;
    setState(() {});
    if (_loadedNode == null) return;
    _draftTimer?.cancel();
    _draftTimer = Timer(ChatScreen.draftSaveDelay, _saveDraft);
  }

  /// Saves the draft if a save is waiting. With [now], also writes the
  /// history at once (leaving the chat, app going to the background).
  void _saveDraft({bool now = false}) {
    final waiting = _draftTimer != null;
    _draftTimer?.cancel();
    _draftTimer = null;
    if (!waiting || _loadedNode == null) return;
    _meshCtl.setDraft(widget.peer, _text.text);
    if (now) _meshCtl.flush();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // the app may be stopped while in the background: keep what was typed
    if (state != AppLifecycleState.resumed) _saveDraft(now: true);
  }

  void _restoreDraft(MeshState mesh) {
    if (mesh.nodeId == null || _loadedNode == mesh.nodeId) return;
    _loadedNode = mesh.nodeId;
    _restoringDraft = true;
    _text.text = mesh.drafts[widget.peer] ?? '';
    _text.selection = TextSelection.collapsed(offset: _text.text.length);
    _restoringDraft = false;
  }

  @override
  void dispose() {
    _saveDraft(now: true);
    WidgetsBinding.instance.removeObserver(this);
    _composer.dispose();
    _search.dispose();
    _text.removeListener(_onDraftChanged);
    _text.dispose();
    super.dispose();
  }

  int get _max {
    final m = ref.read(nodeInfoProvider)?.maxTextBytes ?? 0;
    return m == 0 ? kDefaultMaxTextBytes : m;
  }

  /// What goes on the air for the typed text: itself, or a reply to [_replyTo].
  String _composed(String t) => _replyTo == null || t.isEmpty ? t : encodeReply(_replyTo!.ref, t);

  Future<void> _send() async {
    final t = _text.text.trim();
    final max = _max;
    final reply = _replyTo;
    if (t.isEmpty || splitMessage(_composed(t), max).length > kMaxMessageParts) return;
    try {
      final ctl = ref.read(meshProvider.notifier);
      if (reply == null) {
        await ctl.sendMessage(widget.peer, t, max);
      } else {
        await ctl.sendReply(widget.peer, reply.ref, t, max);
      }
      if (!mounted) return;
      if (identical(_replyTo, reply)) setState(() => _replyTo = null);
      if (_text.text.trim() == t) _text.clear();
    } on Object catch (e) {
      if (mounted) showSnack(context, 'Could not queue message: $e');
    }
  }

  void _startReply(ReplyDraft d) {
    setState(() => _replyTo = d);
    _composer.requestFocus();
  }

  Future<void> _showOriginal(int row) async {
    if (_searching) setState(() => _search.clear());
    final found = await jumpTo(row);
    if (!found && mounted) showSnack(context, 'The original is not in this view');
  }

  void _showOnMap(LatLon p, String who) {
    ref.read(mapFocusProvider.notifier).show(p, who == 'You' ? 'You wrote' : 'From $who');
    Navigator.of(context).popUntil((r) => r.isFirst);
  }

  @override
  Widget build(BuildContext context) {
    final mesh = ref.watch(meshProvider);
    ref.listen(meshProvider.select((m) => m.unread[widget.peer] ?? 0), (_, n) {
      if (n > 0) ref.read(meshProvider.notifier).markRead(widget.peer);
    });
    _restoreDraft(mesh);
    final contact = mesh.contacts[widget.peer];
    final allMessages = groupThread(
      mesh.messages[widget.peer] ?? const <ChatMessage>[],
      now: ref.read(clockProvider)(),
    );
    final own = mesh.nodeId ?? 0;
    final view = ThreadView(
      [
        for (final item in allMessages)
          switch (item) {
            SingleItem(message: final m) => RefEntry(
              sender: m.outgoing ? own : widget.peer,
              msgId: m.msgId,
              text: m.text,
              countable: !(m.outgoing && m.state == MsgState.failed),
            ),
            // a long message is known by its first part
            LongMessageItem() => RefEntry(
              sender: item.outgoing ? own : widget.peer,
              msgId: item.parts[1]?.msgId ?? 0,
              text: item.text,
            ),
          },
      ],
      [for (final item in allMessages) item.outgoing ? 'You' : mesh.nameOf(widget.peer)],
      own,
    );
    final query = _search.text.trim().toLowerCase();
    // rows shown, as indices into allMessages (reactions folded away)
    final msgs = query.isEmpty
        ? view.visible
        : view.visible.where((i) => view.textOf(i).toLowerCase().contains(query)).toList();
    final bytes = utf8Length(_composed(_text.text.trim()));
    final reportedMax = ref.watch(nodeInfoProvider.select((info) => info?.maxTextBytes ?? 0));
    final max = reportedMax == 0 ? kDefaultMaxTextBytes : reportedMax;
    final parts = bytes == 0 ? 1 : splitMessage(_composed(_text.text.trim()), max).length;
    final over = parts > kMaxMessageParts;
    final scheme = Theme.of(context).colorScheme;

    final ctl = ref.read(meshProvider.notifier);
    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(mesh.nameOf(widget.peer)),
            // one line: the app bar has a fixed height, so large text fades out
            // here rather than spilling; the full details are on the People card
            Text(
              [
                nodeIdHex(widget.peer),
                if (contact != null && !contact.verified) 'unverified',
                if (contact?.lastSeen != null) 'seen ${timeAgo(contact!.lastSeen!)}',
              ].join(' · '),
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.fade,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: _searching ? 'Close search' : 'Search messages',
            icon: Icon(_searching ? Icons.close : Icons.search),
            onPressed: () => setState(() {
              _searching = !_searching;
              if (!_searching) _search.clear();
            }),
          ),
          PopupMenuButton<String>(
            onSelected: (c) async {
              if (c == 'ping') {
                unawaited(showLinkPing(context, ref, widget.peer));
                return;
              }
              if (c == 'trace') {
                unawaited(showTraceRoute(context, widget.peer));
                return;
              }
              if (c == 'details') {
                unawaited(openNodeDetails(context, widget.peer));
                return;
              }
              if (c == 'copyId') {
                await Clipboard.setData(ClipboardData(text: nodeIdHex(widget.peer)));
                if (context.mounted) showSnack(context, 'Node ID copied');
                return;
              }
              if (c == 'export') {
                final m = ref.read(meshProvider);
                await showChatExportSheet(
                  context,
                  ChatExport.dm(
                    peer: widget.peer,
                    messages: m.messages[widget.peer] ?? const [],
                    ownId: m.nodeId,
                    nameOf: m.nameOf,
                  ),
                );
                return;
              }
              if (c != 'delete') return;
              final ok = await showDialog<bool>(
                context: context,
                builder: (dialog) => AlertDialog(
                  title: const Text('Delete conversation?'),
                  content: const Text('Deletes these messages on this phone. The contact stays.'),
                  actions: [
                    TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('Cancel')),
                    FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('Delete')),
                  ],
                ),
              );
              if (ok == true) ctl.deleteThread(widget.peer);
            },
            itemBuilder: (_) => [
              if (ref.read(meshProvider.notifier).nodeCanLinkPing && mesh.neighbors.containsKey(widget.peer))
                const PopupMenuItem(value: 'ping', child: Text('Ping (one hop, both ways)')),
              if (ref.read(meshProvider.notifier).nodeCanTrace)
                const PopupMenuItem(value: 'trace', child: Text('Trace route')),
              const PopupMenuItem(value: 'details', child: Text('Node details')),
              const PopupMenuItem(value: 'copyId', child: Text('Copy node ID')),
              const PopupMenuItem(value: 'export', child: Text('Export chat')),
              const PopupMenuItem(value: 'delete', child: Text('Delete conversation')),
            ],
          ),
        ],
      ),
      body: LayoutBuilder(
        builder: (context, box) => Column(
          children: [
            if (_searching)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: GwSpace.md, vertical: GwSpace.sm),
                child: TextField(
                  controller: _search,
                  autofocus: true,
                  onChanged: (_) => setState(() {}),
                  decoration: InputDecoration(
                    prefixIcon: const Icon(Icons.search),
                    hintText: 'Search this conversation',
                    suffixIcon: query.isEmpty
                        ? null
                        : IconButton(
                            tooltip: 'Clear search',
                            onPressed: () => setState(_search.clear),
                            icon: const Icon(Icons.clear),
                          ),
                  ),
                ),
              ),
            // warnings never push the conversation and the message box off a small
            // screen (keyboard open, large text): past a third they scroll
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: box.maxHeight * 0.34),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (contact?.keyChanged ?? false) _KeyChangeBanner(contact: contact!),
                    const ConnectionStrip(),
                    if (contact == null)
                      Container(
                        width: double.infinity,
                        color: scheme.surfaceContainerHighest,
                        padding: const EdgeInsets.all(8),
                        child: const Text('No key for this node yet. Messages stay on this phone until it arrives.'),
                      ),
                  ],
                ),
              ),
            ),
            Expanded(
              child: msgs.isEmpty
                  ? Center(child: Text(query.isEmpty ? 'No messages yet.' : 'No matching messages.'))
                  : ListView.builder(
                      controller: jumpScroll,
                      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                      reverse: true,
                      padding: const EdgeInsets.symmetric(horizontal: GwSpace.lg, vertical: GwSpace.md),
                      itemCount: msgs.length,
                      itemBuilder: (context, i) {
                        final index = msgs.length - 1 - i;
                        final row = msgs[index];
                        final item = allMessages[row];
                        final day = item.at.toLocal();
                        final previous = index == 0 ? null : allMessages[msgs[index - 1]].at.toLocal();
                        final ref = view.refOf(row);
                        final quote = view.quoteOf(row, (j) => unawaited(_showOriginal(j)));
                        final reactions = view.reactionsOf(row);
                        final mine = view.myReactionTo(row);
                        final onReply = ref == null
                            ? null
                            : () => _startReply(
                                ReplyDraft(ref: ref, sender: view.names[row], snippet: snippet(view.textOf(row))),
                              );
                        final onReact = ref == null ? null : (String? e) => unawaited(ctl.react(widget.peer, ref, e));
                        final Widget bubble = switch (item) {
                          SingleItem(message: final m) => MessageBubble(
                            key: keyFor(row),
                            highlighted: flashed == row,
                            quote: quote,
                            reactions: reactions,
                            myReaction: mine,
                            onReply: onReply,
                            onReact: onReact,
                            onShowOnMap: (p) => _showOnMap(p, view.names[row]),
                            onJourney: () =>
                                unawaited(showMessageJourney(context, message: m, peer: mesh.nameOf(widget.peer))),
                            outgoing: m.outgoing,
                            text: view.textOf(row),
                            at: m.at,
                            state: m.state,
                            held: m.held,
                            awaitingKey: m.awaitingKey,
                            proof: m.proof,
                            replayed: m.replayed,
                            error: m.error,
                            rssiDbm: m.rssiDbm,
                            relays: m.relays,
                            onRetry: m.outgoing && m.state == MsgState.failed ? () => unawaited(ctl.retry(m)) : null,
                            onCancel: m.outgoing && m.state == MsgState.sent && m.held && ctl.nodeCanCancelSend
                                ? () => unawaited(cancelHeldDm(context, ctl, m))
                                : null,
                            onDelete: () => ctl.deleteMessage(m),
                          ),
                          LongMessageItem() => MessageBubble(
                            key: keyFor(row),
                            highlighted: flashed == row,
                            quote: quote,
                            reactions: reactions,
                            myReaction: mine,
                            onReply: onReply,
                            onReact: onReact,
                            onShowOnMap: (p) => _showOnMap(p, view.names[row]),
                            outgoing: item.outgoing,
                            text: view.textOf(row),
                            at: item.at,
                            state: item.state,
                            held: item.held,
                            awaitingKey: item.awaitingKey,
                            // as strong as the weakest part's receipt
                            proof: item.parts.values.map((p) => p.proof).fold(2, min),
                            replayed: item.replayed,
                            error: item.error,
                            rssiDbm: item.rssiDbm,
                            relays: item.relays,
                            progress: switch (item.parts.values.where((p) => p.state == MsgState.delivered).length) {
                              final n when item.outgoing && n > 0 && n < item.total => '$n of ${item.total} delivered',
                              _ => null,
                            },
                            // only the parts that failed go again
                            onRetry: item.outgoing && item.state == MsgState.failed
                                ? () {
                                    for (final p in item.parts.values) {
                                      if (p.state == MsgState.failed) unawaited(ctl.retry(p));
                                    }
                                  }
                                : null,
                            onCancel: item.outgoing && item.held && ctl.nodeCanCancelSend
                                ? () => unawaited(cancelHeldDms(context, ctl, item.parts.values.toList()))
                                : null,
                            onDelete: () {
                              for (final p in item.parts.values.toList()) {
                                ctl.deleteMessage(p);
                              }
                            },
                          ),
                        };
                        if (previous != null && DateUtils.isSameDay(day, previous)) return bubble;
                        final label = MaterialLocalizations.of(context).formatMediumDate(day);
                        return Column(
                          children: [
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: GwSpace.sm),
                              child: Semantics(
                                header: true,
                                child: Text(label, style: Theme.of(context).textTheme.labelMedium),
                              ),
                            ),
                            bubble,
                          ],
                        );
                      },
                    ),
            ),
            // while replying, the reply bar takes the quick replies' place
            if (!_searching && _replyTo == null)
              SizedBox(
                height: 46,
                child: ListView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: GwSpace.md),
                  children: [
                    for (final reply in _quickReplies)
                      Padding(
                        padding: const EdgeInsets.only(right: 8),
                        child: ActionChip(
                          label: Text(reply),
                          onPressed: () {
                            _text.text = reply;
                            _text.selection = TextSelection.collapsed(offset: _text.text.length);
                          },
                        ),
                      ),
                  ],
                ),
              ),
            if (_replyTo case final r?) ReplyBar(draft: r, onCancel: () => setState(() => _replyTo = null)),
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(GwSpace.md, GwSpace.sm, GwSpace.md, GwSpace.sm),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    SarnegComposeButton(controller: _text),
                    Expanded(
                      child: TextField(
                        controller: _text,
                        focusNode: _composer,
                        minLines: 1,
                        maxLines: 4,
                        textInputAction: TextInputAction.send,
                        onSubmitted: (_) => _send(),
                        decoration: InputDecoration(
                          hintText: _replyTo == null ? 'Message' : 'Reply',
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(GwRadius.lg),
                            borderSide: BorderSide(color: GwColors.outlineVariant),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(GwRadius.lg),
                            borderSide: BorderSide(color: GwColors.accentText, width: 1.5),
                          ),
                          counterText: parts > 1 ? '$bytes bytes · $parts messages' : '$bytes / $max bytes',
                          counterStyle: TextStyle(color: over ? scheme.error : null),
                          errorText: over ? 'Too long: at most $kMaxMessageParts messages' : null,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Padding(
                      padding: const EdgeInsets.only(bottom: 22),
                      child: IconButton.filled(
                        style: IconButton.styleFrom(minimumSize: const Size(52, 52)),
                        tooltip: 'Send',
                        onPressed: bytes == 0 || over ? null : _send,
                        icon: const Icon(Icons.send),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// The KeyChange warning: a signed IDENT for this node ID carried a different
/// key. The node keeps the old key; the contact is unverified until the user
/// decides.
class _KeyChangeBanner extends ConsumerWidget {
  const _KeyChangeBanner({required this.contact});

  final Contact contact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ctl = ref.read(meshProvider.notifier);
    final pending = contact.pendingKeyHex;
    return Container(
      width: double.infinity,
      color: GwColors.alertContainer,
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(Icons.gpp_maybe, color: GwColors.onAlertContainer),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  'Key changed: this contact is unverified',
                  style: Theme.of(context).textTheme.titleSmall
                      ?.copyWith(color: GwColors.onAlertContainer, fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'Someone announced a different key for ${nodeIdHex(contact.nodeId)}. An honest node cannot do this '
            '(its ID is a hash of its key), so it may be an impersonation attempt. Your node still uses the '
            'old key. Accept the new key only if you checked it with the person, ideally by scanning their QR code.',
            style: TextStyle(color: GwColors.onAlertContainer),
          ),
          if (pending != null) ...[
            const SizedBox(height: 6),
            Text('New key ${pending.substring(0, 16)}…', style: GwText.mono.copyWith(color: GwColors.onAlertContainer)),
          ],
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: () => ctl.rejectKeyChange(contact.nodeId),
                child: Text('Keep old key', style: TextStyle(color: GwColors.onAlertContainer)),
              ),
              if (pending != null)
                TextButton(
                  onPressed: () async {
                    try {
                      await ctl.acceptKeyChange(contact.nodeId);
                      if (context.mounted) showSnack(context, 'New key accepted');
                    } on NodeError catch (e) {
                      if (context.mounted) showSnack(context, e.message);
                    } on Object catch (e) {
                      if (context.mounted) showSnack(context, '$e');
                    }
                  },
                  child: Text('Accept new key', style: TextStyle(color: GwColors.onAlertContainer)),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
