import 'package:appplayer_core/appplayer_core.dart';
import 'package:appplayer_core/src/notification/runtime_notification_bridge.dart';
import 'package:appplayer_core/src/runtime/runtime_manager.dart';
import 'package:flutter_mcp_ui_runtime/flutter_mcp_ui_runtime.dart' as ui;
import 'package:flutter_test/flutter_test.dart';

class _Port extends NoOpNotificationPort {
  _Port({this.status = PermissionStatus.granted, this.afterRequest});

  PermissionStatus status;
  final PermissionStatus? afterRequest;
  final posted = <AppNotification>[];
  int requests = 0;
  Object? throwOnPost;

  @override
  Future<PermissionStatus> permissionStatus() async => status;

  @override
  Future<PermissionStatus> requestPermission() async {
    requests++;
    status = afterRequest ?? status;
    return status;
  }

  @override
  Future<void> post(AppNotification n) async {
    final error = throwOnPost;
    if (error != null) throw error;
    posted.add(n);
  }
}

const _request = ui.NotificationRequest(title: 'Saved', body: 'All done');

void main() {
  const showcase = AppHandle.bundle('com.example.showcase');

  RuntimeNotificationBridge bridge(
    _Port port, {
    Set<AppHandle> muted = const {},
    String? name,
  }) =>
      RuntimeNotificationBridge(
        app: showcase,
        port: port,
        isMuted: muted.contains,
        appName: () => name,
      );

  test('a post reaches the port named for the app that sent it', () async {
    final port = _Port();
    final failure = await bridge(port, name: 'Showcase').post(_request);
    expect(failure, isNull);
    expect(port.posted, hasLength(1));
    final n = port.posted.single;
    expect(n.source, showcase);
    expect(n.appName, 'Showcase');
    expect(n.title, 'Saved');
    expect(n.body, 'All done');
  });

  test('two posts are two notifications, not one replacing the other',
      () async {
    final port = _Port();
    final b = bridge(port);
    await b.post(_request);
    await b.post(_request);
    expect(port.posted.map((n) => n.id).toSet(), hasLength(2));
  });

  test('an app the person turned off answers disabled and asks nothing',
      () async {
    final port = _Port(status: PermissionStatus.notDetermined);
    final failure = await bridge(port, muted: {showcase}).post(_request);
    expect(failure, ui.NotificationFailure.disabled);
    expect(port.requests, 0);
    expect(port.posted, isEmpty);
  });

  test('a refused system permission answers permissionDenied', () async {
    final port = _Port(status: PermissionStatus.denied);
    expect(await bridge(port).post(_request),
        ui.NotificationFailure.permissionDenied);
    expect(port.posted, isEmpty);
  });

  test('an unasked permission is asked once at first use', () async {
    final granted = _Port(
        status: PermissionStatus.notDetermined,
        afterRequest: PermissionStatus.granted);
    expect(await bridge(granted).post(_request), isNull);
    expect(granted.requests, 1);

    final refused = _Port(
        status: PermissionStatus.notDetermined,
        afterRequest: PermissionStatus.denied);
    expect(await bridge(refused).post(_request),
        ui.NotificationFailure.permissionDenied);
    expect(refused.posted, isEmpty);
  });

  test('a port that throws answers failed', () async {
    final port = _Port()..throwOnPost = StateError('channel gone');
    expect(await bridge(port).post(_request), ui.NotificationFailure.failed);
  });

  group('RuntimeManager', () {
    test('each app runtime gets its own port and declares notification', () {
      final made = <AppHandle>[];
      final manager = RuntimeManager(notificationFor: (app) {
        made.add(app);
        return bridge(_Port());
      });
      final a = manager.getOrCreateRuntime(const AppHandle.bundle('a'));
      final b = manager.getOrCreateRuntime(const AppHandle.server('b'));
      expect(made, [const AppHandle.bundle('a'), const AppHandle.server('b')]);
      expect(a.engine.capabilities.notification, isNotNull);
      expect(a.engine.capabilities.declared,
          contains(ui.RuntimeCapability.notification));
      expect(
          identical(a.engine.capabilities.notification,
              b.engine.capabilities.notification),
          isFalse);
    });

    test('without a port the runtime declares no notification', () {
      final manager = RuntimeManager(notificationFor: (_) => null);
      final r = manager.getOrCreateRuntime(const AppHandle.bundle('a'));
      expect(r.engine.capabilities.notification, isNull);
      expect(r.engine.capabilities.declared,
          isNot(contains(ui.RuntimeCapability.notification)));
    });

    test('the other wired powers are kept when the port is added', () {
      final manager = RuntimeManager(
        capabilities: const ui.RuntimeCapabilities(mediaSupportsVideo: true),
        notificationFor: (_) => bridge(_Port()),
      );
      final r = manager.getOrCreateRuntime(const AppHandle.bundle('a'));
      expect(r.engine.capabilities.mediaSupportsVideo, isTrue);
    });
  });
}
