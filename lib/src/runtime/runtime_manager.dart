import 'package:flutter/foundation.dart';
import 'package:flutter_mcp_ui_runtime/flutter_mcp_ui_runtime.dart';

import '../logging/logger.dart';
import '../session/app_handle.dart';

/// Owns the lifecycle of per-[AppHandle] [MCPUIRuntime] instances
/// (MOD-RUNTIME-001, FR-RUNTIME-001~004).
///
/// Keying on [AppHandle] separates `server:` and `bundle:` namespaces so the
/// same id string cannot collide across sources (FR-SESSION-006).
class RuntimeManager extends ChangeNotifier {
  RuntimeManager({
    Logger? logger,
    RuntimeCapabilities? capabilities,
    NotificationPort? Function(AppHandle app)? notificationFor,
  })  : _logger = logger ?? NoopLogger(),
        _capabilities = capabilities ?? RuntimeCapabilities.none,
        _notificationFor = notificationFor;

  final Logger _logger;

  /// The notification port for one app's runtime. Per app because the
  /// runtime does not know whose document it runs, and a notification must
  /// name its sender. Null (or answering null) leaves `client.notification`
  /// reporting `UNSUPPORTED`. A port already in [_capabilities] wins.
  final NotificationPort? Function(AppHandle app)? _notificationFor;

  /// Platform powers every runtime this manager creates is given (UI DSL
  /// §6.13): sound, media decoding, a web engine, a tile source. The runtime
  /// performs what is wired here and reports what is not — a tier that wires
  /// none still renders documents, and every affected widget says so through
  /// `onError` instead of drawing something that looks like it works.
  final RuntimeCapabilities _capabilities;
  final Map<AppHandle, MCPUIRuntime> _runtimes = {};

  Map<AppHandle, MCPUIRuntime> get runtimes => Map.unmodifiable(_runtimes);

  MCPUIRuntime? getRuntime(AppHandle handle) => _runtimes[handle];

  bool hasRuntime(AppHandle handle) => _runtimes.containsKey(handle);

  /// FR-RUNTIME-001
  MCPUIRuntime getOrCreateRuntime(AppHandle handle) {
    final existing = _runtimes[handle];
    if (existing != null) {
      _logger.debug('Reusing runtime', {'handle': handle.toString()});
      return existing;
    }
    _logger.debug('Creating runtime', {'handle': handle.toString()});
    final runtime = MCPUIRuntime();
    runtime.engine.capabilities = _capabilitiesFor(handle);
    _runtimes[handle] = runtime;
    notifyListeners();
    return runtime;
  }

  RuntimeCapabilities _capabilitiesFor(AppHandle handle) {
    final shared = _capabilities;
    if (shared.notification != null) return shared;
    final notification = _notificationFor?.call(handle);
    if (notification == null) return shared;
    return RuntimeCapabilities(
      sound: shared.sound,
      media: shared.media,
      webViewBuilder: shared.webViewBuilder,
      pdfBuilder: shared.pdfBuilder,
      mapBuilder: shared.mapBuilder,
      lottieBuilder: shared.lottieBuilder,
      payment: shared.payment,
      location: shared.location,
      notification: notification,
      mediaSupportsVideo: shared.mediaSupportsVideo,
    );
  }

  /// FR-RUNTIME-003
  Future<void> removeRuntime(AppHandle handle) async {
    final runtime = _runtimes[handle];
    if (runtime == null) return;
    _logger.debug('Removing runtime', {'handle': handle.toString()});
    try {
      await runtime.destroy();
    } catch (e, st) {
      _logger.logError(
          'Runtime destroy failed', e, st, {'handle': handle.toString()});
    }
    _runtimes.remove(handle);
    notifyListeners();
  }

  /// FR-RUNTIME-004
  Future<void> removeAllRuntimes() async {
    _logger.debug('Removing all runtimes', {'count': _runtimes.length});
    for (final entry in _runtimes.entries.toList()) {
      try {
        await entry.value.destroy();
      } catch (e, st) {
        _logger.logError(
            'Runtime destroy failed', e, st, {'handle': entry.key.toString()});
      }
    }
    _runtimes.clear();
    notifyListeners();
  }
}
