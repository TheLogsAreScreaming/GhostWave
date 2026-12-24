import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../app/mesh_controller.dart';
import '../app/preferences.dart';
import '../app/providers.dart';
import '../data/chat_export.dart';
import '../data/message_groups.dart';
import '../data/message_refs.dart';
import '../data/message_split.dart';
import '../data/models.dart';
import '../link/contact_card.dart';
import '../link/session.dart';
import 'chat_export_sheet.dart';
import 'connection_strip.dart';
import 'format.dart';
import 'message_bubble.dart';
import 'sarneg_screen.dart';
import 'theme.dart';
import 'thread_view.dart';
import 'widgets.dart';

/// Channel text limit if the node has not said (`NodeInfo.max_channel_text_bytes`).
const int kDefaultMaxChannelTextBytes = 86;

/// The Channels tab of Chats: joined group channels with their last message.
class ChannelsList extends ConsumerWidget {
  /// Creates the list.
  const ChannelsList({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final mesh = ref.watch(meshProvider);
    final info = ref.watch(nodeInfoProvider);
    final online = info != null;
    final supported = info == null || (info.protocolMinor >= 1 && info.maxChannelTextBytes > 0);
    DateTime last(String name) {
      final l = mesh.channelMessages[name];
      return l == null || l.isEmpty ? DateTime(2000) : l.last.at;
    }

    final names = mesh.channels.keys.toList()..sort((a, b) => last(b).compareTo(last(a)));
    if (!supported) {
      return const _Centered(
        'Group channels are not available on this node. Update its GhostWave software to use them.',
      );
    }
    if (names.isEmpty) {
      return _Centered(
        online
            ? 'No channels yet. A channel is a group chat for everyone who has its key. '
                  'Tap "Add" to make one and share its QR code, or to join one.'
            : 'Connect to a node to see its channels.',
      );
    }
    return ListView(
      padding: const EdgeInsets.only(bottom: 88),
      children: [
        for (final name in names)
          Builder(
            builder: (context) {
              final msgs = mesh.channelMessages[name];
              final m = msgs == null || msgs.isEmpty ? null : msgs.last;
              final unread = mesh.channelUnread[name] ?? 0;
              final twoPane = ChatPaneScope.isTwoPane(context);
              final text = Theme.of(context).textTheme;
              return Padding(
                padding: const EdgeInsets.symmetric(horizontal: GwSpace.sm),
                child: ListTile(
                  selected: twoPane && ref.watch(openChatProvider) == OpenChannel(name),
                  selectedTileColor: GwColors.surface2,
                  selectedColor: GwColors.text,
                  leading: ExcludeSemantics(
                    child: CircleAvatar(
                      radius: 22,
                      backgroundColor: GwColors.secondary.withValues(alpha: 0.22),
                      foregroundColor: GwColors.tertiary,
                      child: const Icon(Icons.tag),
                    ),
                  ),
                  title: switch (ref.watch(channelNotifProvider)[name]) {
                    final ChannelNotifMode mode => Row(
                      children: [
                        Flexible(child: Text('#$name', overflow: TextOverflow.ellipsis)),
                        const SizedBox(width: GwSpace.xs),
                        Semantics(
                          label: mode.label,
                          child: Icon(
                            mode == ChannelNotifMode.muted ? Icons.notifications_off_outlined : Icons.alternate_email,
                            size: 16,
                            color: GwColors.mutedText,
                          ),
                        ),
                      ],
                    ),
                    null => Text('#$name'),
                  },
                  subtitle: Text(
                    m == null
                        ? 'No messages yet'
                        : '${m.outgoing ? 'You' : mesh.nameOf(m.src)}: ${friendlyText(m.text)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: unread > 0 ? text.bodyMedium?.copyWith(color: GwColors.text) : null,
                  ),
                  trailing: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      if (m != null) Text(clockTime(m.at), style: text.labelSmall?.copyWith(color: GwColors.mutedText)),
                      if (unread > 0) ...[
                        const SizedBox(height: GwSpace.xs),
                        Semantics(
                          label: '$unread unread',
                          excludeSemantics: true,
                          child: Badge(label: Text('$unread')),
                        ),
                      ],
                    ],
                  ),
                  onTap: () {
                    if (twoPane) {
                      ref.read(openChatProvider.notifier).open(OpenChannel(name));
                    } else {
                      unawaited(
                        Navigator.of(context)
                            .push(MaterialPageRoute<void>(builder: (_) => ChannelChatScreen(channel: name))),
                      );
                    }
                  },
                ),
              );
            },
          ),
      ],
    );
  }
}

class _Centered extends StatelessWidget {
  const _Centered(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Center(
    child: Padding(
      padding: const EdgeInsets.all(32),
      child: Text(text, textAlign: TextAlign.center),
    ),
  );
}

/// Asks for a name, makes a channel with a new random key, and shows its QR.
Future<void> showNewChannelDialog(BuildContext context) async {
  final ctl = TextEditingController();
  final name = await showDialog<String>(
    context: context,
    builder: (dialog) => StatefulBuilder(
      builder: (dialog, setState) {
        final t = ctl.text.trim();
        final ok = validChannelName(t);
        return AlertDialog(
          title: const Text('New channel'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                controller: ctl,
                autofocus: true,
                decoration: InputDecoration(
                  labelText: 'Name',
                  hintText: 'trail crew',
                  counterText: '${utf8Length(t)} / $kMaxChannelNameBytes bytes',
                ),
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => ok ? Navigator.pop(dialog, t) : null,
              ),
              const SizedBox(height: 8),
              const Text('A new secret key is made for it. Everyone you share the QR code with can read and write.'),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('Cancel')),
            FilledButton(onPressed: ok ? () => Navigator.pop(dialog, t) : null, child: const Text('Create')),
          ],
        );
      },
    ),
  );
  // not disposed here: the dialog's closing animation still uses it
  if (name == null || !context.mounted) return;
  final container = ProviderScope.containerOf(context, listen: false);
  try {
    final card = await container.read(meshProvider.notifier).createChannel(name);
    if (!context.mounted) return;
    await showChannelShare(context, card);
  } on NodeError catch (e) {
    if (context.mounted) showSnack(context, e.message);
  } on Object catch (e) {
    if (context.mounted) showSnack(context, '$e');
  }
}

/// Shows [card] as a QR code (and text) for others to join, with a plain
/// warning that the code is the channel's key.
Future<void> showChannelShare(BuildContext context, ChannelCard card) => showDialog<void>(
  context: context,
  builder: (dialog) => ChannelShareDialog(card: card),
);

/// The "Share channel" dialog: QR code, the card as copyable text, and the warning.
class ChannelShareDialog extends StatelessWidget {
  /// Creates the dialog for [card].
  const ChannelShareDialog({required this.card, super.key});

  /// The channel to share.
  final ChannelCard card;

  @override
  Widget build(BuildContext context) {
    final text = card.encode();
    final scheme = Theme.of(context).colorScheme;
    final styles = Theme.of(context).textTheme;
    return AlertDialog(
      title: Text('Share #${card.name}'),
      scrollable: true,
      content: SizedBox(
        width: 300,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Semantics(
              container: true,
              label: 'Warning',
              child: Container(
                padding: const EdgeInsets.all(GwSpace.md),
                decoration: BoxDecoration(
                  color: scheme.errorContainer,
                  borderRadius: BorderRadius.circular(GwRadius.md),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.warning_amber_rounded, color: scheme.onErrorContainer),
                    const SizedBox(width: GwSpace.sm),
                    Expanded(
                      child: Text(
                        'This code is the channel\'s key. Anyone who sees it, or a photo or screenshot of it, '
                        'can read every message on #${card.name} and write to it. '
                        'Show it in person, only to people you trust.',
                        style: styles.bodyMedium?.copyWith(color: scheme.onErrorContainer),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: GwSpace.md),
            Center(
              child: Container(
                color: Colors.white,
                padding: const EdgeInsets.all(12),
                child: QrImageView(
                  data: text,
                  size: 220,
                  backgroundColor: Colors.white,
                  semanticsLabel: 'QR code for channel ${card.name}',
                ),
              ),
            ),
            const SizedBox(height: GwSpace.md),
            Text('Channel card (text)', style: styles.labelMedium),
            const SizedBox(height: GwSpace.xs),
            SelectableText(text, style: GwText.mono.copyWith(fontSize: 12)),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: text));
            if (context.mounted) showSnack(context, 'Channel card copied. Anyone with this text can read the channel.');
          },
          child: const Text('Copy as text'),
        ),
        FilledButton(onPressed: () => Navigator.pop(context), child: const Text('Done')),
      ],
    );
  }
}

/// A group channel's messages.
class ChannelChatScreen extends ConsumerStatefulWidget {
  /// Creates the screen for [channel].
  const ChannelChatScreen({required this.channel, super.key});

  /// Channel name.
  final String channel;

  @override
  ConsumerState<ChannelChatScreen> createState() => _ChannelChatScreenState();
}

class _ChannelChatScreenState extends ConsumerState<ChannelChatScreen> with ThreadJumper {
  final TextEditingController _text = TextEditingController();
  final FocusNode _composer = FocusNode();
  ReplyDraft? _replyTo;

  @override
  void initState() {
    super.initState();
    _text.addListener(() => setState(() {}));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) ref.read(meshProvider.notifier).markChannelRead(widget.channel);
    });
  }

  @override
  void dispose() {
    _composer.dispose();
    _text.dispose();
    super.dispose();
  }

  int get _max {
    final m = ref.read(nodeInfoProvider)?.maxChannelTextBytes ?? 0;
    return m == 0 ? kDefaultMaxChannelTextBytes : m;
  }

  /// What goes on the air for the typed text: itself, or a reply to [_replyTo].
  String _composed(String t) => _replyTo == null || t.isEmpty ? t : encodeReply(_replyTo!.ref, t);

  Future<void> _send() async {
    final t = _text.text.trim();
    final max = _max;
    final reply = _replyTo;
    // a plain message may go in parts; a reply must fit one message
    if (t.isEmpty ||
        (reply == null ? splitMessage(t, max).length > kMaxMessageParts : utf8Length(_composed(t)) > max)) {
      return;
    }
    _text.clear();
    setState(() => _replyTo = null);
    final ctl = ref.read(meshProvider.notifier);
    if (reply == null) {
      await ctl.sendChannelMessage(widget.channel, t, max);
    } else {
      await ctl.sendChannelReply(widget.channel, reply.ref, t, max);
    }
  }

  void _startReply(ReplyDraft d) {
    setState(() => _replyTo = d);
    _composer.requestFocus();
  }

  Future<void> _showOriginal(int row) async {
    final found = await jumpTo(row);
    if (!found && mounted) showSnack(context, 'The original is not in this view');
  }

  Future<void> _pickNotifMode() async {
    final current = ref.read(channelNotifProvider.notifier).modeOf(widget.channel);
    final picked = await showModalBottomSheet<ChannelNotifMode>(
      context: context,
      showDragHandle: true,
      builder: (sheet) => SafeArea(
        child: RadioGroup<ChannelNotifMode>(
          groupValue: current,
          onChanged: (m) => Navigator.pop(sheet, m),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(title: Text('Notifications for #${widget.channel}')),
              for (final m in ChannelNotifMode.values)
                RadioListTile<ChannelNotifMode>(value: m, title: Text(m.label), subtitle: Text(m.detail)),
            ],
          ),
        ),
      ),
    );
    if (picked != null) ref.read(channelNotifProvider.notifier).set(widget.channel, picked);
  }

  Future<void> _menu(String choice) async {
    final ctl = ref.read(meshProvider.notifier);
    final ch = ref.read(meshProvider).channels[widget.channel];
    switch (choice) {
      case 'notify':
        await _pickNotifMode();
      case 'share':
        final psk = ch == null ? null : hexDecode(ch.pskHex);
        if (psk != null && psk.length == 32) await showChannelShare(context, ChannelCard(name: ch!.name, psk: psk));
      case 'export':
        final m = ref.read(meshProvider);
        await showChatExportSheet(
          context,
          ChatExport.channel(
            channel: widget.channel,
            messages: m.channelMessages[widget.channel] ?? const [],
            ownId: m.nodeId,
            nameOf: m.nameOf,
          ),
        );
      case 'clear':
        if (await _confirm('Clear history?', 'Deletes the messages on this phone. You stay in the channel.')) {
          ctl.clearChannelHistory(widget.channel);
        }
      case 'leave':
        if (!await _confirm(
          'Leave #${widget.channel}?',
          'Your node stops receiving it and the history on this phone is deleted. '
              'You can join again with its QR code.',
        )) {
          return;
        }
        try {
          await ctl.leaveChannel(widget.channel);
          if (mounted) closeChat(context, ref);
        } on NodeError catch (e) {
          if (mounted) showSnack(context, e.message);
        } on Object catch (e) {
          if (mounted) showSnack(context, '$e');
        }
    }
  }

  Future<bool> _confirm(String title, String body) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(title),
        content: Text(body),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialog, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(dialog, true), child: const Text('OK')),
        ],
      ),
    );
    return ok ?? false;
  }

  @override
  Widget build(BuildContext context) {
    final mesh = ref.watch(meshProvider);
    ref.listen(meshProvider.select((m) => m.channelUnread[widget.channel] ?? 0), (_, n) {
      if (n > 0) ref.read(meshProvider.notifier).markChannelRead(widget.channel);
    });
    final online = ref.watch(sessionProvider) != null;
    // long messages arrive as parts; each row is one message, joined
    final msgs = groupChannel(
      mesh.channelMessages[widget.channel] ?? const <ChannelMessage>[],
      now: ref.read(clockProvider)(),
    );
    final joined = mesh.channels.containsKey(widget.channel);
    final bytes = utf8Length(_composed(_text.text.trim()));
    final max = _max;
    final parts = bytes == 0 || _replyTo != null ? 1 : splitMessage(_text.text.trim(), max).length;
    final over = _replyTo != null ? bytes > max : parts > kMaxMessageParts;
    final own = mesh.nodeId ?? 0;
    final view = ThreadView(
      [
        for (final r in msgs)
          RefEntry(
            sender: r.first.outgoing ? own : r.first.src,
            // a long message is known by its first part
            msgId: (r.parts[1] ?? r.first).msgId,
            text: r.text,
            countable: !(r.first.outgoing && r.state == MsgState.failed),
          ),
      ],
      [for (final r in msgs) r.first.outgoing ? 'You' : mesh.nameOf(r.first.src)],
      own,
    );
    final rows = view.visible;
    final scheme = Theme.of(context).colorScheme;
    final ctl = ref.read(meshProvider.notifier);

    return Scaffold(
      appBar: AppBar(
        title: Text('#${widget.channel}'),
        actions: [
          PopupMenuButton<String>(
            onSelected: (c) => unawaited(_menu(c)),
            itemBuilder: (_) => const [
              PopupMenuItem(value: 'notify', child: Text('Notifications')),
              PopupMenuItem(value: 'share', child: Text('Share (QR code)')),
              PopupMenuItem(value: 'export', child: Text('Export chat')),
              PopupMenuItem(value: 'clear', child: Text('Clear history')),
              PopupMenuItem(value: 'leave', child: Text('Leave channel')),
            ],
          ),
        ],
      ),
      body: Column(
        children: [
          const ConnectionStrip(),
          if (online)
            Container(
              width: double.infinity,
              color: scheme.surfaceContainerHigh,
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
              child: Text(
                'Group channel: reaches members within a few hops. No delivery receipts.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          Expanded(
            child: rows.isEmpty
                ? const Center(child: Text('No messages yet.'))
                : ListView.builder(
                    controller: jumpScroll,
                    reverse: true,
                    padding: const EdgeInsets.symmetric(horizontal: GwSpace.lg, vertical: GwSpace.md),
                    itemCount: rows.length,
                    itemBuilder: (context, i) {
                      final row = rows[rows.length - 1 - i];
                      final r = msgs[row];
                      final m = r.first;
                      final ref = view.refOf(row);
                      return MessageBubble(
                        key: keyFor(row),
                        highlighted: flashed == row,
                        quote: view.quoteOf(row, (j) => unawaited(_showOriginal(j))),
                        reactions: view.reactionsOf(row),
                        myReaction: view.myReactionTo(row),
                        onReply: ref == null || !joined
                            ? null
                            : () => _startReply(
                                ReplyDraft(ref: ref, sender: view.names[row], snippet: snippet(view.textOf(row))),
                              ),
                        onReact: ref == null || !joined
                            ? null
                            : (e) => unawaited(ctl.reactInChannel(widget.channel, ref, e)),
                        outgoing: m.outgoing,
                        text: view.textOf(row),
                        at: m.at,
                        state: r.state,
                        sender: m.outgoing ? null : mesh.nameOf(m.src),
                        replayed: r.replayed,
                        error: r.error,
                        receipts: false,
                        rssiDbm: r.rssiDbm,
                        onShowOnMap: (p) {
                          final who = m.outgoing ? 'You wrote' : 'From ${mesh.nameOf(m.src)}';
                          this.ref.read(mapFocusProvider.notifier).show(p, '$who in #${widget.channel}');
                          Navigator.of(context).popUntil((r) => r.isFirst);
                        },
                        // only the parts that failed go again
                        onRetry: m.outgoing && r.state == MsgState.failed
                            ? () {
                                for (final p in r.parts.values) {
                                  if (p.state == MsgState.failed) unawaited(ctl.retryChannel(p));
                                }
                              }
                            : null,
                        onDelete: () {
                          for (final p in r.parts.values) {
                            ctl.deleteChannelMessage(p);
                          }
                        },
                      );
                    },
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
                  SarnegComposeButton(controller: _text, enabled: joined),
                  Expanded(
                    child: TextField(
                      controller: _text,
                      focusNode: _composer,
                      enabled: joined,
                      minLines: 1,
                      maxLines: 4,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => unawaited(_send()),
                      decoration: InputDecoration(
                        hintText: !joined
                            ? 'Not joined'
                            : _replyTo == null
                            ? 'Message #${widget.channel}'
                            : 'Reply',
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(GwRadius.lg),
                          borderSide: BorderSide(color: GwColors.outlineVariant),
                        ),
                        focusedBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(GwRadius.lg),
                          borderSide: BorderSide(color: GwColors.accentText, width: 1.5),
                        ),
                        counterText: parts > 1 ? '$bytes bytes · sent as $parts parts' : '$bytes / $max bytes',
                        counterStyle: TextStyle(color: over ? scheme.error : null),
                        errorText: !over
                            ? null
                            : _replyTo != null
                            ? 'Too long for a reply: ${bytes - max} bytes over'
                            : 'Too long: more than $kMaxMessageParts parts',
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Padding(
                    padding: const EdgeInsets.only(bottom: 22),
                    child: IconButton.filled(
                      style: IconButton.styleFrom(minimumSize: const Size(52, 52)),
                      tooltip: 'Send',
                      onPressed: !joined || bytes == 0 || over ? null : () => unawaited(_send()),
                      icon: const Icon(Icons.send),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
