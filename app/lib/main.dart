import 'dart:io' show Platform;
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'src/app/background_link.dart';
import 'src/app/coverage.dart';
import 'src/app/crash_log.dart';
import 'src/app/field_reports_controller.dart';
import 'src/app/backup.dart';
import 'src/app/home_surfaces.dart';
import 'src/app/location_share.dart';
import 'src/app/look.dart';
import 'src/app/mesh_alerts.dart';
import 'src/app/mesh_controller.dart';
import 'src/app/notification_actions.dart';
import 'src/app/preferences.dart';
import 'src/app/providers.dart';
import 'src/app/radios.dart';
import 'src/data/field_reports.dart';
import 'src/data/history_crypto.dart';
import 'src/data/mesh_store.dart';
import 'src/map/offline_maps.dart';
import 'src/ui/connect_screen.dart';
import 'src/ui/home_shell.dart';
import 'src/ui/settings_screen.dart';
import 'src/ui/theme.dart';
import 'src/ui/walkthrough_screen.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  registerFontLicenses();
  final prefs = await SharedPreferences.getInstance();
  final dir = await getApplicationSupportDirectory();
  final crashLog = CrashLog(dir);
  // Keep errors on this device so a problem can be reported (Settings, Error
  // log). Nothing is sent anywhere.
  FlutterError.onError = (details) {
    FlutterError.presentError(details);
    crashLog.record(details.exception, details.stack, context: details.context?.toString() ?? '');
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    debugPrint('uncaught: $error\n$stack');
    crashLog.record(error, stack);
    return true;
  };
  MeshAlerts alerts = const NoMeshAlerts();
  try {
    alerts = await LocalMeshAlerts.create();
  } on Object catch (e) {
    // notifications are a convenience: the app works without them
    debugPrint('notifications unavailable: $e');
  }
  runApp(
    ProviderScope(
      overrides: [
        sharedPrefsProvider.overrideWithValue(prefs),
        crashLogProvider.overrideWithValue(crashLog),
        meshStoreProvider.overrideWithValue(MeshStore(dir, const SecureHistoryKeys())),
        meshAlertsProvider.overrideWithValue(alerts),
        if (alerts is LocalMeshAlerts) notificationActionSourceProvider.overrideWithValue(LocalMeshAlerts.actions),
        offlineStoreProvider.overrideWithValue(OfflineStore(dir)),
        coverageStoreProvider.overrideWithValue(CoverageStore(dir)),
        fieldReportStoreProvider.overrideWithValue(FieldReportStore(dir)),
        pinStoreProvider.overrideWithValue(const SecurePinStore()),
        if (Platform.isAndroid) backupFilesProvider.overrideWithValue(const AndroidBackupFiles()),
        if (Platform.isAndroid) backgroundPlatformProvider.overrideWithValue(AndroidBackgroundPlatform()),
        if (Platform.isAndroid) homeSurfacesProvider.overrideWithValue(AndroidHomeSurfaces()),
      ],
      child: const GhostWaveApp(),
    ),
  );
}

/// The app root.
class GhostWaveApp extends ConsumerStatefulWidget {
  /// Creates the app.
  const GhostWaveApp({super.key});

  @override
  ConsumerState<GhostWaveApp> createState() => _GhostWaveAppState();
}

class _GhostWaveAppState extends ConsumerState<GhostWaveApp> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // reconnect to the remembered node on launch
    WidgetsBinding.instance.addPostFrameCallback((_) => ref.read(nodeAddressProvider.notifier).connectSaved());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // inactive (permission dialog, notification shade) still counts as foreground
    ref
        .read(appForegroundProvider.notifier)
        .set(foreground: state == AppLifecycleState.resumed || state == AppLifecycleState.inactive);
    // back in front: the link may have died while the screen was off
    if (state == AppLifecycleState.resumed) {
      ref.read(nodeLinkProvider).checkNow();
      // the user may be back from Android's battery screen
      ref.invalidate(batteryExemptProvider);
      // the Season theme may have moved on while the app was away
      ref.invalidate(paletteProvider);
    }
    // save chat history before the OS may kill a backgrounded app
    if (state == AppLifecycleState.paused || state == AppLifecycleState.detached) {
      ref.read(meshProvider.notifier).flush();
    }
  }

  @override
  Widget build(BuildContext context) {
    // start the mesh controller with the app so no event is missed
    ref.watch(meshProvider.select((_) => 0));
    // and location sharing, which follows the link and the foreground state
    ref.watch(locationShareProvider.select((_) => 0));
    // and the background connection, which follows the link and the user's choice
    ref.watch(backgroundLinkProvider);
    // and the radio list, which records each radio as it connects
    ref.watch(radiosProvider.select((_) => 0));
    // and Reply / Mark read from message notifications
    ref.watch(notificationActionsProvider);
    final hasAddress = ref.watch(nodeAddressProvider) != null;
    final palette = ref.watch(paletteProvider);
    // frosted pages only over a gradient or photo, and never in high contrast
    final glass = ref.watch(lookProvider.select((l) => l.glass)) && !MediaQuery.highContrastOf(context);
    final changed = GwColors.palette != palette || GwColors.glass != glass;
    GwColors.use(palette, glass: glass);
    // screens read GwColors directly, so a new look rebuilds every widget
    if (changed) WidgetsBinding.instance.addPostFrameCallback((_) => _rebuildAll(context));
    return MaterialApp(
      title: 'GhostWave',
      debugShowCheckedModeBanner: false,
      theme: buildGhostWaveTheme(palette, glass),
      themeMode: palette.isLight ? ThemeMode.light : ThemeMode.dark,
      // Night vision: everything on screen, maps and photos too, in dim red only
      builder: (context, child) => palette.redOnly && child != null
          ? ColorFiltered(colorFilter: const ColorFilter.matrix(kNightVisionMatrix), child: child)
          : child ?? const SizedBox.shrink(),
      home: hasAddress
          ? const HomeShell()
          : ref.watch(walkthroughDoneProvider)
          ? const _FirstRun()
          : WalkthroughScreen(onDone: ref.read(walkthroughDoneProvider.notifier).finish),
    );
  }
}

/// Marks every widget under [context] to build again.
void _rebuildAll(BuildContext context) {
  if (!context.mounted) return;
  void mark(Element e) {
    e.markNeedsBuild();
    e.visitChildren(mark);
  }

  (context as Element).visitChildren(mark);
}

/// First launch: no node yet, so start on Connect.
class _FirstRun extends StatelessWidget {
  const _FirstRun();

  @override
  Widget build(BuildContext context) => const ConnectScreen();
}
