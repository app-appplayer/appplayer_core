import 'dart:async';

import 'package:appplayer_core/appplayer_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_client/mcp_client.dart' hide ConnectionState, Logger;
import 'package:mocktail/mocktail.dart';

import '../helpers/in_memory_server_storage.dart';
import '../helpers/mock_mcp_server.dart';

ServerConfig _server(String id) => ServerConfig(
      id: id,
      name: 'Server $id',
      description: 'd',
      transportType: TransportType.stdio,
      transportConfig: const {'command': 'dart'},
    );

void main() {
  openConnectTimeoutTests();
  setUpAll(() {
    registerFallbackValue(TransportConfig.stdio(command: 'dart'));
    registerFallbackValue(<String, dynamic>{});
  });

  group('Integration: openAppFromServer end-to-end', () {
    late InMemoryServerStorage storage;
    late AppPlayerCoreService core;
    late MockMcpServer server;

    setUp(() async {
      storage = InMemoryServerStorage();
      await storage.saveServer(_server('s1'));

      server = MockMcpServer();
      server.withResources([
        Resource(
          uri: 'ui://app',
          name: 'App',
          description: '',
          mimeType: 'application/json',
        ),
      ]);
      server.withResourceContent(
          'ui://app', minimalAppDefinition(id: 's1-app'));
      server.withTools(['incr']);
      server.withToolResponse('incr', {'count': 7});

      core = AppPlayerCoreService.forTesting(
        connector: (_) async => server.client,
      );
      await core.initialize(
          storage: storage, bundleInstallRoot: '/tmp/core-it-bundles', appPlayerVersion: '0.1.0');
    });

    tearDown(() async {
      await core.dispose();
    });

    test('IT-001: UC-001 — openAppFromServer connects, loads, initializes',
        () async {
      final session = await core.openAppFromServer('s1');
      expect(session.handle, const AppHandle.server('s1'));
      expect(session.source, AppSource.server);
      expect(core.connections['s1']!.state, ConnectionState.connected);

      final saved = await storage.getById('s1');
      expect(saved!.lastConnectedAt, isNotNull);

      verify(() => server.client.onNotification(
            'notifications/resources/updated',
            any(),
          )).called(1);
    });

    test('IT-001b: an open app marks its server engaged for reconnect pacing',
        () async {
      // Before opening, the server is idle: reconnects back off so a dead
      // server nobody is watching is not dialled every second forever.
      expect(core.healthMonitorForInternals.isEngaged?.call('s1'), isFalse);

      final session = await core.openAppFromServer('s1');
      expect(core.healthMonitorForInternals.isEngaged?.call('s1'), isTrue,
          reason: 'An app on screen must not be paced like an idle server');
      // …and only that server.
      expect(core.healthMonitorForInternals.isEngaged?.call('s2'), isFalse);

      await session.close();
      expect(core.healthMonitorForInternals.isEngaged?.call('s1'), isFalse,
          reason: 'Closing the app hands the server back to the backoff');
    });

    test('IT-001c: stalledServers names only what an open app is waiting on',
        () async {
      final session = await core.openAppFromServer('s1');
      // Connected and open: nothing is stalled, so nothing should be watched.
      expect(core.stalledServers, isEmpty);

      // The link drops on its own (BLE supervision timeout, socket closed).
      core.connections['s1']!.state = ConnectionState.error;
      expect(core.stalledServers, {'s1'},
          reason: 'An open app on a failed connection is worth listening for');

      await session.close();
      expect(core.stalledServers, isEmpty,
          reason: 'A closed app must not keep a radio running');
    });

    test('IT-001d: the network returning dials what is failed, once per edge',
        () async {
      final online = StreamController<bool>();
      core.bindOnlineChanges(online.stream);
      await core.openAppFromServer('s1');
      core.connections['s1']!.state = ConnectionState.error;
      final before = core.healthMonitorForInternals.getReconnectAttempts('s1');

      online.add(true); // first observation — where we are, not a transition
      await Future<void>.delayed(Duration.zero);
      expect(core.healthMonitorForInternals.getReconnectAttempts('s1'), before,
          reason: 'A launch that starts online must not dial');

      online
        ..add(false)
        ..add(true);
      await Future<void>.delayed(Duration.zero);
      expect(core.healthMonitorForInternals.getReconnectAttempts('s1'),
          greaterThan(before),
          reason: 'The regain edge dials — this is the only signal a remote '
              'server has');
      await online.close();
    });

    test('IT-002: UC-002 — second openAppFromServer reuses connection',
        () async {
      await core.openAppFromServer('s1');
      verify(() => server.client.listResources()).called(1);
      clearInteractions(server.client);

      // The second open reuses the connection: nothing new is asked of the
      // server and no handler is registered again.
      await core.openAppFromServer('s1');
      verifyNever(() => server.client.listResources());
      verifyNever(() => server.client.onNotification(any(), any()));
    });

    test(
        'IT-007: MCP Serving 1.0 — server bundle document is reconstructed + served',
        () async {
      // MCP Serving 1.0 — the server exposes the bundle document
      // alongside ui://app; the client reconstructs the McpBundle and serves
      // it in-process at the well-known URI (equivalence with a local bundle).
      final doc = <String, dynamic>{
        'schemaVersion': '1.0.0',
        'manifest': {'id': 'srv.bundle', 'name': 'Served', 'version': '1.0.0'},
        'settings': {
          'groups': [
            {'key': 'general', 'label': 'General', 'fields': <dynamic>[]},
          ],
        },
      };
      server.withResources([
        Resource(
          uri: 'ui://app',
          name: 'App',
          description: '',
          mimeType: 'application/json',
        ),
        Resource(
          uri: 'bundle://manifest.json',
          name: 'Bundle',
          description: '',
          mimeType: 'application/json',
        ),
      ]);
      server.withResourceContent(
          'ui://app', minimalAppDefinition(id: 's1-app'));
      server.withResourceContent('bundle://manifest.json', doc);

      final session = await core.openAppFromServer('s1');
      expect(session.source, AppSource.server);

      // The reconstructed bundle is now served in-process at the well-known
      // URI, and reconstructs to the same manifest.
      expect(core.servedResources, contains('bundle://manifest.json'));
      final served = await core.readServedResource('bundle://manifest.json')
          as Map<String, dynamic>;
      expect((served['manifest'] as Map)['id'], 'srv.bundle');
    });

    test(
        'IT-007a: MCP Serving 1.0 — a served bundle\'s `bundle://` assets resolve',
        () async {
      // Equivalence (mcp_serving §Rules 2): the local path resolves
      // `bundle://` against the bundle\'s own assets before the runtime sees
      // the definition, so the served path must too. Without it the same
      // document renders locally and shows nothing over a connection —
      // mcp_ui_dsl §6.12.7 forbids the placement differing by arrival path.
      const pixel =
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==';
      final doc = <String, dynamic>{
        'schemaVersion': '1.0.0',
        'manifest': {'id': 'srv.assets', 'name': 'Served', 'version': '1.0.0'},
        'assets': {
          'assets': [
            {
              'path': 'images/logo.png',
              'mimeType': 'image/png',
              'encoding': 'base64',
              'content': pixel,
            },
          ],
        },
      };
      // The reference sits in the application definition itself, which is the
      // document the runtime receives directly — the page loader carries the
      // same transform and is covered by the loader's own unit test.
      final app = <String, dynamic>{
        'type': 'application',
        'title': 'Served',
        'routes': {'/': 'ui://pages/home'},
        'splash': {'image': 'bundle://images/logo.png'},
      };
      final page = <String, dynamic>{
        'type': 'page',
        'content': {'type': 'text', 'content': 'home'},
      };
      server.withResources([
        Resource(
          uri: 'ui://app',
          name: 'App',
          description: '',
          mimeType: 'application/json',
        ),
        Resource(
          uri: 'bundle://manifest.json',
          name: 'Bundle',
          description: '',
          mimeType: 'application/json',
        ),
      ]);
      server.withResourceContent('ui://app', app);
      server.withResourceContent('ui://pages/home', page);
      server.withResourceContent('bundle://manifest.json', doc);

      final session = await core.openAppFromServer('s1');
      final runtime =
          core.runtimeManagerForInternals.getOrCreateRuntime(session.handle);
      final definition = runtime.getUIDefinition()!;
      final src = ((definition['splash'] as Map)['image'] as String);

      expect(src.startsWith('data:image/png;base64,'), isTrue,
          reason: 'the served bundle\'s asset must be resolved before the '
              'runtime sees it, not passed through as `bundle://` — got: $src');
      expect(src, contains(pixel));
    });

    test(
        'IT-008: MCP Serving 1.0 — server without a bundle document is unaffected',
        () async {
      // The default setUp server serves only ui://app (an existing server).
      final session = await core.openAppFromServer('s1');
      expect(session.source, AppSource.server);
      expect(core.servedResources, isNot(contains('bundle://manifest.json')));
    });

    test(
        'IT-003: tool dispatch returns parsed JSON response (fold is runtime responsibility)',
        () async {
      await core.openAppFromServer('s1');
      final result = await core.toolDispatcherForInternals.call(
        client: server.client,
        tool: 'incr',
        params: const {},
      );
      expect(result, equals({'count': 7}));
    });

    test('IT-004: resource subscribe writes initial state', () async {
      server.withSubscription();
      server.withResourceContent('res://live', {'temperature': 42});

      await core.openAppFromServer('s1');
      final runtime = core.runtimeManagerForInternals
          .getRuntime(const AppHandle.server('s1'))!;
      await core.resourceSubscriberForInternals.subscribe(
        client: server.client,
        runtime: runtime,
        uri: 'res://live',
        binding: 'temperature',
      );

      verify(() => server.client.subscribeResource('res://live')).called(1);
      // The payload lands at the binding as-is, the way a notification's
      // does. This used to pass by coincidence — the spread of the payload's
      // top-level keys wrote `temperature` because the payload happened to
      // carry a key of that name, while a page bound to `live` got nothing.
      expect(runtime.stateManager.get<Map<String, dynamic>>('temperature'),
          {'temperature': 42});
    });

    test('IT-005: UC-006 — tenant denies openAppFromServer outside allowlist',
        () async {
      final fake = _FakeTenantSource({
        'A': const TenantContext(
          appCode: 'A',
          allowedServerIds: {'other-server'},
          allowedBundleIds: {},
        ),
      });

      final restricted = AppPlayerCoreService.forTesting(
        connector: (_) async => server.client,
      );
      await restricted.initialize(
        storage: storage,
        bundleInstallRoot: '/tmp/core-it-bundles',
        appPlayerVersion: '0.1.0',
        tenantSource: fake,
      );
      addTearDown(restricted.dispose);

      await restricted.applyTenant('A');
      await expectLater(
        restricted.openAppFromServer('s1'),
        throwsA(isA<TenantAccessDeniedException>()),
      );

      await restricted.clearTenant();
      final session = await restricted.openAppFromServer('s1');
      expect(session.source, AppSource.server);
    });

    test('IT-006: dispose releases all connections and runtimes', () async {
      await core.openAppFromServer('s1');
      expect(core.connections, isNotEmpty);

      await core.dispose();
      expect(core.connections, isEmpty);

      await expectLater(
        core.openAppFromServer('s1'),
        throwsA(isA<StateError>()),
      );
    });
  });
}

class _FakeTenantSource implements TenantSource {
  _FakeTenantSource(this._map);
  final Map<String, TenantContext?> _map;

  @override
  Future<TenantContext?> resolve(String appCode) async => _map[appCode];
}

/// A time limit does not stop waiting — it **closes the connect** (IT-OPEN-TIMEOUT).
///
/// A `Future.timeout` put around it from outside is not enough: only the wait
/// is abandoned, the connect survives and keeps dialling after the caller has
/// moved to the next candidate, shaking state behind it (measured on a phone
/// 2026-09-21: the next candidate's open never finished). So the core takes the limit and cleans up itself.
void openConnectTimeoutTests() {
  group('Integration: openAppFromServer connectWithin', () {
    late InMemoryServerStorage storage;
    late AppPlayerCoreService core;

    setUp(() async {
      storage = InMemoryServerStorage();
      await storage.saveServer(ServerConfig(
        id: 'slow',
        name: 'Slow',
        description: '',
        transportType: TransportType.stdio,
        transportConfig: const {'command': 'dart'},
      ));
    });

    tearDown(() async => core.dispose());

    test('IT-OPEN-TIMEOUT-001 — past the limit, the connect is closed and ConnectionTimeout answers',
        () async {
      var connectorCalls = 0;
      core = AppPlayerCoreService.forTesting(
        // A peer that never answers: without a limit this waits forever.
        connector: (_) async {
          connectorCalls++;
          await Future<void>.delayed(const Duration(seconds: 30));
          throw StateError('with a limit in place this is never reached');
        },
      );
      await core.initialize(
          storage: storage, bundleInstallRoot: '/tmp/core-it-bundles', appPlayerVersion: '0.1.0');

      await expectLater(
        core.openAppFromServer('slow',
            connectWithin: const Duration(milliseconds: 120)),
        throwsA(isA<ConnectionTimeoutException>()),
      );
      expect(connectorCalls, 1);
      // Being closed is the point: a connection left alive and dialling behind
      // would disturb the next candidate's open.
      expect(core.connections['slow']?.state, isNot(ConnectionState.connected));
    });

    test('IT-OPEN-TIMEOUT-002 — an answer within the limit opens as usual', () async {
      final server = MockMcpServer();
      server.withResources([
        Resource(
          uri: 'ui://app',
          name: 'App',
          description: '',
          mimeType: 'application/json',
        ),
      ]);
      server.withResourceContent(
          'ui://app', minimalAppDefinition(id: 'slow-app'));
      core = AppPlayerCoreService.forTesting(
        connector: (_) async {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          return server.client;
        },
      );
      await core.initialize(
          storage: storage, bundleInstallRoot: '/tmp/core-it-bundles', appPlayerVersion: '0.1.0');

      final session = await core.openAppFromServer('slow',
          connectWithin: const Duration(seconds: 5));
      expect(session.handle, const AppHandle.server('slow'));
    });
  });
}
