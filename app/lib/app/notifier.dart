import 'dart:async';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../features/chat_page.dart';
import 'app_core.dart';
import 'language.dart';

/// Shows "new message from X". The text itself never leaves the app.
class Notifier {
  Notifier._(this._core);
  final AppCore _core;
  final _plugin = FlutterLocalNotificationsPlugin();

  /// The chat currently on screen; it needs no notification while in front.
  static Fingerprint? openChat;

  static Future<void> attach(AppCore core, GlobalKey<NavigatorState> navigator) async {
    final n = Notifier._(core);
    try {
      await n._plugin.initialize(
        settings: InitializationSettings(
          android: const AndroidInitializationSettings('@mipmap/ic_launcher'),
          linux: LinuxInitializationSettings(defaultActionName: tr('খোলো', 'Open')),
        ),
        onDidReceiveNotificationResponse: (r) {
          final friend = core.store.friend(r.payload ?? '');
          if (friend == null || openChat == friend.fingerprint) return;
          unawaited(navigator.currentState?.push(MaterialPageRoute<void>(
            builder: (_) => ChatPage(core: core, fingerprint: friend.fingerprint),
          )));
        },
      );
    } catch (_) {
      return; // No notification service: messages still arrive in the app.
    }
    core.incoming.listen(n._show);
  }

  Future<void> _show(Friend f) async {
    final inFront = WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
    if (inFront && openChat == f.fingerprint) return;
    try {
      await _plugin.show(
        id: int.parse(f.fingerprint.substring(0, 7), radix: 16),
        title: _core.store.friend(f.fingerprint)?.name ?? 'CampusP2P',
        body: tr('নতুন মেসেজ', 'New message'),
        payload: f.fingerprint,
        notificationDetails: NotificationDetails(
          android: AndroidNotificationDetails(
            'messages',
            tr('মেসেজ', 'Messages'),
            importance: Importance.high,
            priority: Priority.high,
            visibility: NotificationVisibility.private,
          ),
          linux: const LinuxNotificationDetails(),
        ),
      );
    } catch (_) {}
  }
}
