import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// macOS keychain options for secrets kept with flutter_secure_storage.
///
/// The plugin's macOS default is the data protection keychain, which needs a
/// keychain access group entitlement and a team signed app. The Mac builds are
/// not signed that way yet, so every read and write failed there: chats, PINs
/// and SARNEG keys were never kept. The login keychain works for any build.
/// Until the app is signed, macOS may ask once per new build to let GhostWave
/// use its keychain items.
const MacOsOptions kLoginKeychain = MacOsOptions(usesDataProtectionKeychain: false);

/// [kLoginKeychain] for the chat history key, in its own account.
const MacOsOptions kHistoryLoginKeychain = MacOsOptions(
  accountName: 'ghostwave_history',
  usesDataProtectionKeychain: false,
);
