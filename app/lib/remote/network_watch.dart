import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/widgets.dart';

/// Moments worth re-checking remote links: the network changed (Wi-Fi ↔
/// cellular, VPN up/down) or the app came back to the foreground, where
/// Android may have frozen sockets for a while.
///
/// Emits nothing for the initial or unchanged connectivity state, and coalesces
/// rapid bursts so transient interface flaps do not trigger redundant probes.
Stream<void> networkKicks() {
  late final StreamController<void> controller;
  StreamSubscription<List<ConnectivityResult>>? connectivity;
  AppLifecycleListener? lifecycle;
  Set<ConnectivityResult>? last;
  Timer? debounce;

  void scheduleKick() {
    debounce?.cancel();
    debounce = Timer(const Duration(milliseconds: 300), () {
      debounce = null;
      if (!controller.isClosed) controller.add(null);
    });
  }

  controller = StreamController<void>.broadcast(
    onListen: () {
      try {
        connectivity = Connectivity().onConnectivityChanged.listen((results) {
          final previous = last;
          final next = results.toSet();
          last = next;
          if (previous == null || setEquals(next, previous)) return;
          // Coming back online, or switching networks: either way sockets that
          // were bound to the old interface may be dead.
          if (!next.contains(ConnectivityResult.none)) scheduleKick();
        }, onError: (_) {});
      } catch (_) {
        // No plugin (tests, desktop without NetworkManager): resume-only.
      }
      lifecycle = AppLifecycleListener(onResume: scheduleKick);
    },
    onCancel: () {
      debounce?.cancel();
      debounce = null;
      unawaited(connectivity?.cancel());
      lifecycle?.dispose();
      connectivity = null;
      lifecycle = null;
      last = null;
    },
  );
  return controller.stream;
}
