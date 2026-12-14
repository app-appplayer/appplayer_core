/// Carries a document's `client.notification` (UI DSL §4.12.9) to the host's
/// notification port.
///
/// One bridge per app: the runtime does not know which app a document belongs
/// to, so the post is named for [app] here. That is what lets the person's
/// per-app switch apply and lets the settings list the app once it speaks.
library;

import 'package:flutter_mcp_ui_runtime/flutter_mcp_ui_runtime.dart' as ui;

import '../logging/logger.dart';
import '../permission/platform_permission_port.dart';
import '../session/app_handle.dart';
import 'notification_port.dart';

class RuntimeNotificationBridge implements ui.NotificationPort {
  RuntimeNotificationBridge({
    required this.app,
    required AppNotificationPort port,
    required bool Function(AppHandle app) isMuted,
    String? Function()? appName,
    Logger? logger,
    DateTime Function()? clock,
  })  : _port = port,
        _isMuted = isMuted,
        _appName = appName,
        _logger = logger ?? NoopLogger(),
        _now = clock ?? DateTime.now;

  final AppHandle app;
  final AppNotificationPort _port;
  final bool Function(AppHandle app) _isMuted;
  final String? Function()? _appName;
  final Logger _logger;
  final DateTime Function() _now;
  int _sequence = 0;

  @override
  Future<ui.NotificationFailure?> post(ui.NotificationRequest request) async {
    // The person's switch is answered before the system is asked anything:
    // an app that is off must not trigger a permission prompt either.
    if (_isMuted(app)) return ui.NotificationFailure.disabled;
    try {
      var status = await _port.permissionStatus();
      if (status == PermissionStatus.notDetermined) {
        // Asked at the point the feature is used, once; the answer the
        // system keeps decides every later post.
        status = await _port.requestPermission();
      }
      if (status != PermissionStatus.granted) {
        return ui.NotificationFailure.permissionDenied;
      }
      // Each post is its own notification: the same id would replace the
      // previous one, and a document that notifies twice means two.
      final id = 'doc.${app.key}.${_now().microsecondsSinceEpoch}.'
          '${_sequence++}';
      await _port.post(AppNotification(
        id: id,
        title: request.title,
        body: request.body,
        source: app,
        appName: _appName?.call(),
      ));
      return null;
    } catch (e, st) {
      _logger.logError('notification.document.fail', e, st, {'app': app.key});
      return ui.NotificationFailure.failed;
    }
  }
}
