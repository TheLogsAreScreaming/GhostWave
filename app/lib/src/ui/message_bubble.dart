import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';

import '../data/message_refs.dart';
import '../data/coords_in_text.dart';
import '../data/models.dart';
import '../data/sarneg.dart';
import '../link/geo.dart';
import 'format.dart';
import 'sarneg_screen.dart';
import 'theme.dart';
import 'widgets.dart';

/// The original a reply quotes, shown above the reply's text.
class BubbleQuote {
  /// Creates a quote. [snippet] null means the original is not on this phone.
  const BubbleQuote({required this.sender, required this.snippet, this.onTap});

  /// Who wrote the original.
  final String sender;

  /// The start of its text.
  final String? snippet;

  /// Scrolls to the original.
  final VoidCallback? onTap;
}

/// One reaction under a bubble.
class BubbleReaction {
  /// Creates a reaction count.
  const BubbleReaction(this.emoji, this.count, {this.mine = false});

  /// One of [kReactions].
  final String emoji;

  /// How many people chose it.
  final int count;

  /// Whether ours is among them.
  final bool mine;
}

/// One chat message (DM or channel). Long-press for React / Reply / Copy /
/// Retry / Delete, swipe right to reply; a tap on a failed message retries it.
class MessageBubble extends StatelessWidget {
  /// Creates a bubble.
  const MessageBubble({
    required this.outgoing,
    required this.text,
    required this.at,
    required this.state,
    required this.onDelete,
    this.onRetry,
    this.onCancel,
    this.sender,
    this.replayed = false,
    this.error,
    this.receipts = true,
    this.held = false,
    this.awaitingKey = false,
    this.proof = 0,
    this.rssiDbm,
    this.relays,
    this.progress,
    this.quote,
    this.reactions = const [],
    this.onReply,
    this.onReact,
    this.myReaction,
    this.highlighted = false,
    this.onShowOnMap,
    this.onJourney,
    super.key,
  });

  /// The message this one replies to.
  final BubbleQuote? quote;

  /// Reactions to show under the bubble, in [kReactions] order.
  final List<BubbleReaction> reactions;

  /// Starts a reply to this message; null when it cannot be replied to yet.
  final VoidCallback? onReply;

  /// Sets our reaction (null takes it back); null when it cannot be reacted to.
  final void Function(String? emoji)? onReact;

  /// Our current reaction, if any.
  final String? myReaction;

  /// Opens the step-by-step delivery details; null hides the menu entry.
  final VoidCallback? onJourney;

  /// Shows a position written in the text on the Map tab; null hides the button.
  final void Function(LatLon pos)? onShowOnMap;

  /// Briefly marked after a tap on a quote of it.
  final bool highlighted;

  /// Sent by us.
  final bool outgoing;

  /// The text.
  final String text;

  /// When.
  final DateTime at;

  /// Delivery state (outgoing).
  final MsgState state;

  /// Sender name, shown above incoming channel messages.
  final String? sender;

  /// Held by the node while no app was connected.
  final bool replayed;

  /// Why it failed.
  final String? error;

  /// Whether this kind of message gets delivery receipts (DMs yes, channels no).
  final bool receipts;

  /// Sent, but waiting in the node's store until the other node is heard.
  final bool held;

  /// Not sent yet: waiting for the node to learn the other node's key.
  final bool awaitingKey;

  /// Delivered: how the receipt was proven (see `ChatMessage.proof`).
  final int proof;

  /// Signal of the last hop: the message (incoming) or its receipt (outgoing).
  final int? rssiDbm;

  /// Incoming: relays it passed through, 0 when heard from the sender itself.
  final int? relays;

  /// Replaces the badge's word when only part is done, e.g. "2 of 3 delivered".
  final String? progress;

  /// Retries a failed message.
  final VoidCallback? onRetry;

  /// Takes back a DM the node still holds ([held]); null when it cannot.
  final VoidCallback? onCancel;

  /// Removes it from the history.
  final VoidCallback onDelete;

  /// Positions written in [text], found once per build.
  List<LatLon> get places => onShowOnMap == null ? const [] : coordsInText(text);

  static String _short(LatLon p) => '${p.lat.toStringAsFixed(4)}, ${p.lon.toStringAsFixed(4)}';

  Future<void> _menu(BuildContext context) async {
    final places = this.places;
    final failed = state == MsgState.failed && onRetry != null;
    final choice = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (sheet) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            if (onReact != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: GwSpace.md),
                child: Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 4,
                  runSpacing: 4,
                  children: [
                    for (final e in kReactions)
                      _ReactionPick(emoji: e, selected: e == myReaction, onTap: () => Navigator.pop(sheet, 'react:$e')),
                  ],
                ),
              ),
            if (onReact != null && myReaction != null)
              ListTile(
                leading: const Icon(Icons.remove_circle_outline),
                title: Text('Remove my $myReaction'),
                onTap: () => Navigator.pop(sheet, 'unreact'),
              ),
            if (onReply != null)
              ListTile(
                leading: const Icon(Icons.reply),
                title: const Text('Reply'),
                onTap: () => Navigator.pop(sheet, 'reply'),
              ),
            if (onJourney != null)
              ListTile(
                leading: const Icon(Icons.route_outlined),
                title: Text(outgoing ? 'Where is it?' : 'How it got here'),
                onTap: () => Navigator.pop(sheet, 'journey'),
              ),
            if (onShowOnMap != null && places.isNotEmpty)
              ListTile(
                leading: const Icon(Icons.map_outlined),
                title: const Text('Show on map'),
                onTap: () => Navigator.pop(sheet, 'map'),
              ),
            ListTile(
              leading: const Icon(Icons.copy),
              title: const Text('Copy text'),
              onTap: () => Navigator.pop(sheet, 'copy'),
            ),
            ListTile(
              leading: const Icon(Icons.schedule),
              title: const Text('Copy timestamp'),
              onTap: () => Navigator.pop(sheet, 'timestamp'),
            ),
            if (state == MsgState.sent && held && onCancel != null)
              ListTile(
                leading: const Icon(Icons.cancel_schedule_send),
                title: const Text('Cancel sending'),
                subtitle: const Text('Take it back before they are heard'),
                onTap: () => Navigator.pop(sheet, 'cancel'),
              ),
            if (failed)
              ListTile(
                leading: const Icon(Icons.refresh),
                title: const Text('Send again'),
                onTap: () => Navigator.pop(sheet, 'retry'),
              ),
            ListTile(
              leading: const Icon(Icons.delete_outline),
              title: const Text('Delete from this phone'),
              onTap: () => Navigator.pop(sheet, 'delete'),
            ),
          ],
        ),
      ),
    );
    if (!context.mounted) return;
    if (choice != null && choice.startsWith('react:')) {
      onReact?.call(choice.substring(6));
      return;
    }
    switch (choice) {
      case 'unreact':
        onReact?.call(null);
      case 'reply':
        onReply?.call();
      case 'journey':
        onJourney?.call();
      case 'map':
        if (places.isNotEmpty) onShowOnMap?.call(places.first);
      case 'copy':
        await Clipboard.setData(ClipboardData(text: text));
        if (context.mounted) showSnack(context, 'Copied');
      case 'timestamp':
        await Clipboard.setData(ClipboardData(text: at.toUtc().toIso8601String()));
        if (context.mounted) showSnack(context, 'Timestamp copied');
      case 'retry':
        onRetry?.call();
      case 'cancel':
        onCancel?.call();
      case 'delete':
        onDelete();
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final (IconData icon, String label) = switch (state) {
      MsgState.pending when awaitingKey => (Icons.key, 'waiting for their key'),
      MsgState.pending => (Icons.schedule, 'saved on phone'),
      MsgState.sent when held => (Icons.hourglass_top, 'waiting to hear them'),
      MsgState.sent => (Icons.done, receipts ? 'accepted by radio' : 'sent to the mesh'),
      MsgState.delivered => (Icons.done_all, deliveredLabel(proof)),
      MsgState.failed => (Icons.error_outline, 'failed'),
    };
    final meta = Theme.of(context).textTheme.labelSmall;
    final bubble = LayoutBuilder(builder: (context, box) => _bubble(context, box.maxWidth, scheme, meta, icon, label));
    final react = onReact;
    return Column(
      crossAxisAlignment: outgoing ? CrossAxisAlignment.end : CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (onReply == null) bubble else _SwipeToReply(onReply: onReply!, child: bubble),
        if (reactions.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: GwSpace.xs),
            child: Wrap(
              alignment: outgoing ? WrapAlignment.end : WrapAlignment.start,
              spacing: 4,
              runSpacing: 4,
              children: [
                for (final r in reactions)
                  _ReactionChip(
                    reaction: r,
                    // a tap on a chip sets ours to it, or takes ours back
                    onTap: react == null ? null : () => react(r.mine ? null : r.emoji),
                  ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _bubble(BuildContext context, double pane, ColorScheme scheme, TextStyle? meta, IconData icon, String label) {
    final places = this.places;
    return Align(
      alignment: outgoing ? Alignment.centerRight : Alignment.centerLeft,
      child: Semantics(
        container: true,
        onLongPressHint: onReact != null || onReply != null
            ? 'React, reply, copy or delete'
            : 'Copy, delete or send again',
        customSemanticsActions: {const CustomSemanticsAction(label: 'Reply'): ?onReply},
        child: GestureDetector(
          onTap: state == MsgState.failed && onRetry != null ? onRetry : null,
          onLongPress: () => unawaited(_menu(context)),
          child: Container(
            // a share of the pane it sits in (a side pane on wide windows), capped for reading
            constraints: BoxConstraints(maxWidth: (pane * 0.8).clamp(0, 560)),
            margin: const EdgeInsets.symmetric(vertical: 2),
            padding: const EdgeInsets.fromLTRB(GwSpace.md + 2, GwSpace.sm + 1, GwSpace.md + 2, GwSpace.sm - 2),
            decoration: BoxDecoration(
              color: outgoing ? GwColors.accentText.withValues(alpha: 0.16) : GwColors.surface2,
              border: Border.all(
                color: highlighted
                    ? GwColors.accentText
                    : outgoing
                    ? GwColors.accentText.withValues(alpha: 0.30)
                    : GwColors.outlineVariant,
                width: highlighted ? 2 : 1,
              ),
              borderRadius: BorderRadiusDirectional.only(
                topStart: const Radius.circular(GwRadius.lg),
                topEnd: const Radius.circular(GwRadius.lg),
                bottomStart: Radius.circular(outgoing ? GwRadius.lg : GwSpace.xs),
                bottomEnd: Radius.circular(outgoing ? GwSpace.xs : GwRadius.lg),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!outgoing && sender != null)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      sender!,
                      style: meta?.copyWith(color: scheme.tertiary, fontWeight: FontWeight.w600),
                    ),
                  ),
                if (quote case final q?) _Quote(quote: q, meta: meta),
                Align(alignment: Alignment.centerLeft, child: Text(text)),
                if (onShowOnMap case final show?)
                  for (final p in places)
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton.icon(
                        style: TextButton.styleFrom(
                          minimumSize: const Size(48, 48),
                          padding: const EdgeInsets.symmetric(horizontal: GwSpace.sm),
                          visualDensity: VisualDensity.standard,
                        ),
                        onPressed: () => show(p),
                        icon: const Icon(Icons.place_outlined, size: 18),
                        label: Text(places.length == 1 ? 'Show on map' : 'Show ${_short(p)} on map'),
                      ),
                    ),
                if (isSarnegMessage(text))
                  Align(
                    alignment: Alignment.centerLeft,
                    child: SarnegDecodeLine(text: text, at: at, style: meta),
                  ),
                const SizedBox(height: 2),
                Wrap(
                  alignment: WrapAlignment.end,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 2,
                  children: [
                    if (replayed) Text('held · ', style: meta),
                    Text(clockTime(at), style: meta),
                    if (rssiDbm case final d?)
                      Tooltip(
                        message: outgoing ? 'Receipt heard at ${signalText(d)}' : 'Heard at ${signalText(d)}',
                        child: Text(' · $d dBm', style: meta, semanticsLabel: 'signal ${signalText(d)}'),
                      ),
                    if (relays case final n? when !outgoing)
                      Tooltip(
                        message: relayTooltip(n),
                        child: Text(' · ${relayShort(n)}', style: meta, semanticsLabel: relayTooltip(n)),
                      ),
                    if (outgoing) ...[
                      const SizedBox(width: 6),
                      _DeliveryBadge(
                        icon: icon,
                        label: progress ?? label,
                        color: switch (state) {
                          MsgState.failed => scheme.error,
                          MsgState.delivered => GwColors.success,
                          MsgState.sent => GwColors.accentText,
                          MsgState.pending => GwColors.mutedText,
                        },
                        style: meta,
                      ),
                    ],
                  ],
                ),
                if (state == MsgState.failed)
                  Text(
                    '${error ?? 'Failed'}${onRetry != null ? ' · tap to retry' : ''}',
                    style: meta?.copyWith(color: scheme.error),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The delivery state as a small pill: icon, word and tint together, so it
/// reads without colour.
class _DeliveryBadge extends StatelessWidget {
  const _DeliveryBadge({required this.icon, required this.label, required this.color, required this.style});

  final IconData icon;
  final String label;
  final Color color;
  final TextStyle? style;

  @override
  Widget build(BuildContext context) => Semantics(
    label: label,
    excludeSemantics: true,
    child: DecoratedBox(
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(GwRadius.lg),
        border: Border.all(color: color.withValues(alpha: 0.45)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 12, color: color),
            const SizedBox(width: 3),
            Flexible(
              child: Text(label, style: style?.copyWith(color: color)),
            ),
          ],
        ),
      ),
    ),
  );
}

/// The quoted original above a reply: sender and the start of its text, in a
/// bar that scrolls to it when tapped.
class _Quote extends StatelessWidget {
  const _Quote({required this.quote, required this.meta});

  final BubbleQuote quote;
  final TextStyle? meta;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final snippet = quote.snippet;
    final body = Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: GwSpace.xs),
      padding: const EdgeInsets.fromLTRB(GwSpace.sm, 2, GwSpace.sm, 2),
      decoration: BoxDecoration(
        color: GwColors.accentText.withValues(alpha: 0.08),
        border: BorderDirectional(start: BorderSide(color: GwColors.accentText, width: 3)),
        borderRadius: BorderRadius.circular(GwSpace.xs),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            quote.sender,
            style: meta?.copyWith(color: scheme.tertiary, fontWeight: FontWeight.w600),
          ),
          Text(
            snippet ?? 'Original message not on this phone',
            maxLines: 2,
            overflow: TextOverflow.fade,
            style: meta?.copyWith(fontStyle: snippet == null ? FontStyle.italic : null),
          ),
        ],
      ),
    );
    return Semantics(
      container: true,
      button: quote.onTap != null,
      label: 'Reply to ${quote.sender}: ${snippet ?? 'original not on this phone'}',
      hint: quote.onTap != null ? 'Shows the original' : null,
      excludeSemantics: true,
      child: GestureDetector(onTap: quote.onTap, behavior: HitTestBehavior.opaque, child: body),
    );
  }
}

/// A reaction and its count under a bubble; ours is outlined.
class _ReactionChip extends StatelessWidget {
  const _ReactionChip({required this.reaction, this.onTap});

  final BubbleReaction reaction;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final name = kReactionNames[reaction.emoji] ?? reaction.emoji;
    return Semantics(
      container: true,
      button: onTap != null,
      label: '$name, ${reaction.count}${reaction.mine ? ', including you' : ''}',
      hint: onTap == null ? null : (reaction.mine ? 'Takes your reaction back' : 'React with $name'),
      excludeSemantics: true,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(GwRadius.lg),
        child: ConstrainedBox(
          // a comfortable touch target without making the chip look big
          constraints: const BoxConstraints(minHeight: 32, minWidth: 44),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: GwColors.surface2,
              borderRadius: BorderRadius.circular(GwRadius.lg),
              border: Border.all(
                color: reaction.mine ? GwColors.accentText : GwColors.outlineVariant,
                width: reaction.mine ? 1.5 : 1,
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(reaction.emoji),
                  const SizedBox(width: 4),
                  Text('${reaction.count}', style: Theme.of(context).textTheme.labelMedium),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// One emoji in the long-press menu's reaction row.
class _ReactionPick extends StatelessWidget {
  const _ReactionPick({required this.emoji, required this.selected, required this.onTap});

  final String emoji;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    container: true,
    button: true,
    selected: selected,
    label: 'React with ${kReactionNames[emoji] ?? emoji}',
    excludeSemantics: true,
    child: InkResponse(
      onTap: onTap,
      radius: 28,
      child: Container(
        width: 52,
        height: 52,
        alignment: Alignment.center,
        decoration: selected
            ? BoxDecoration(
                shape: BoxShape.circle,
                color: GwColors.accentText.withValues(alpha: 0.16),
                border: Border.all(color: GwColors.accentText),
              )
            : null,
        child: Text(emoji, style: const TextStyle(fontSize: 26)),
      ),
    ),
  );
}

/// Drag a bubble towards the reading end to reply: it follows the finger a
/// little, and past the threshold the reply starts on release.
class _SwipeToReply extends StatefulWidget {
  const _SwipeToReply({required this.onReply, required this.child});

  final VoidCallback onReply;
  final Widget child;

  @override
  State<_SwipeToReply> createState() => _SwipeToReplyState();
}

class _SwipeToReplyState extends State<_SwipeToReply> {
  static const double _max = 72;
  static const double _threshold = 48;
  double _dx = 0;
  bool _armed = false;

  @override
  Widget build(BuildContext context) {
    final rtl = Directionality.of(context) == TextDirection.rtl;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onHorizontalDragUpdate: (d) {
        final along = rtl ? -d.delta.dx : d.delta.dx;
        setState(() => _dx = (_dx + along).clamp(0, _max));
        final armed = _dx >= _threshold;
        if (armed && !_armed) unawaited(HapticFeedback.selectionClick());
        _armed = armed;
      },
      onHorizontalDragEnd: (_) {
        if (_armed) widget.onReply();
        setState(() {
          _dx = 0;
          _armed = false;
        });
      },
      onHorizontalDragCancel: () => setState(() {
        _dx = 0;
        _armed = false;
      }),
      child: Stack(
        alignment: AlignmentDirectional.centerStart,
        children: [
          if (_dx > 8)
            PositionedDirectional(
              start: 0,
              child: Opacity(
                opacity: (_dx / _threshold).clamp(0, 1),
                child: Icon(Icons.reply, color: GwColors.accentText),
              ),
            ),
          Transform.translate(offset: Offset(rtl ? -_dx : _dx, 0), child: widget.child),
        ],
      ),
    );
  }
}

/// A message's relay count, short: "direct", "1 relay", "3 relays".
String relayShort(int relays) => switch (relays) {
  0 => 'direct',
  1 => '1 relay',
  _ => '$relays relays',
};

/// The same, said in full.
String relayTooltip(int relays) =>
    relays == 0 ? 'Came straight from the sender, no relays' : 'Passed through ${relayShort(relays)} on the way here';
