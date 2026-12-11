/// The "Get started" checklist on the Tools screen: a few first steps, each
/// ticked from what the app can see for itself, never by hand.
library;

import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/models.dart';
import 'mesh_controller.dart';
import 'providers.dart';
import 'radios.dart';

/// One first step.
enum GetStartedStep {
  /// Connect to a node over Bluetooth or the network.
  connect('Connect to your node', 'Pair over Bluetooth, or connect over Wi-Fi.'),

  /// Add someone, by QR code or from the nodes nearby.
  contact('Add a contact', 'Scan their QR code, or add a node heard nearby.'),

  /// Send a first message to a contact or a channel.
  message('Send a message', 'Say hello to a contact or a channel.'),

  /// Join or make a group channel.
  channel('Join a group channel', 'Make one for your crew, or join theirs with its key.'),

  /// Save an encrypted backup of contacts and settings.
  backup('Save a backup', 'Keeps your contacts, channels and settings if you lose the phone.');

  const GetStartedStep(this.title, this.hint);

  /// What to do.
  final String title;

  /// How, in one line.
  final String hint;
}

/// Which steps are done, from the app's own state.
Set<GetStartedStep> getStartedDone({
  required bool hasRadio,
  required Map<int, Contact> contacts,
  required Map<int, List<ChatMessage>> messages,
  required Map<String, List<ChannelMessage>> channelMessages,
  required int channelCount,
  required bool backupSaved,
}) => {
  if (hasRadio) GetStartedStep.connect,
  if (contacts.isNotEmpty) GetStartedStep.contact,
  if (messages.values.any((t) => t.any((m) => m.outgoing)) ||
      channelMessages.values.any((t) => t.any((m) => m.outgoing)))
    GetStartedStep.message,
  if (channelCount > 0) GetStartedStep.channel,
  if (backupSaved) GetStartedStep.backup,
};

/// The checklist's steps done right now.
final getStartedProvider = Provider<Set<GetStartedStep>>((ref) {
  final mesh = ref.watch(meshProvider);
  return getStartedDone(
    hasRadio: ref.watch(radiosProvider).isNotEmpty || ref.watch(sessionProvider) != null,
    contacts: mesh.contacts,
    messages: mesh.messages,
    channelMessages: mesh.channelMessages,
    channelCount: mesh.channels.length,
    backupSaved: ref.watch(backupSavedOnceProvider),
  );
});

/// A saved flag in preferences.
class _PrefFlag extends Notifier<bool> {
  _PrefFlag(this._key);

  final String _key;

  @override
  bool build() => ref.watch(sharedPrefsProvider).getBool(_key) ?? false;

  /// Sets it (and saves it).
  void set(bool v) {
    state = v;
    unawaited(ref.read(sharedPrefsProvider).setBool(_key, v));
  }
}

/// Whether a backup has ever been saved on this phone (ticks [GetStartedStep.backup]).
final backupSavedOnceProvider = NotifierProvider<_PrefFlag, bool>(() => _PrefFlag('backup_saved_once'));

/// Whether the user hid the checklist.
final getStartedHiddenProvider = NotifierProvider<_PrefFlag, bool>(() => _PrefFlag('get_started_hidden'));
