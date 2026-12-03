library;

import 'dart:async';

import 'package:app_links/app_links.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class LinkHandlerNotifier extends AsyncNotifier<Uri?> {
  static final _appLinks = AppLinks();
  StreamSubscription<Uri>? _sub;

  @override
  Future<Uri?> build() async {
    final initial = await _appLinks.getInitialLink();
    _sub?.cancel();
    _sub = _appLinks.uriLinkStream.listen((uri) {
      if (uri.scheme == 'meshcore') state = AsyncData(uri);
    });
    ref.onDispose(() => _sub?.cancel());
    return initial?.scheme == 'meshcore' ? initial : null;
  }
}

final linkHandlerProvider =
    AsyncNotifierProvider<LinkHandlerNotifier, Uri?>(LinkHandlerNotifier.new);
