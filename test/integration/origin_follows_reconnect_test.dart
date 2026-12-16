import 'package:appplayer_core/appplayer_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_client/mcp_client.dart' hide ConnectionState, Logger;
import 'package:mocktail/mocktail.dart';

import '../helpers/in_memory_server_storage.dart';
import '../helpers/mock_mcp_server.dart';

/// A composition origin follows the device's reconnect (FR-RES-009).
///
/// A bundle `view` watches a device through the kernel's adopted connection.
/// A reconnect (a phone app's background round trip) hands the device a new
/// client, and only runtimes of the device were re-attached: the device's own
/// app streamed again while the bundle dashboard stayed frozen on the dead
/// client (measured 2026-12-15 on a phone).
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    registerFallbackValue(TransportConfig.stdio(command: 'dart'));
    registerFallbackValue(<String, dynamic>{});
  });

  late InMemoryServerStorage storage;
  late AppPlayerCoreService core;
  late List<MockMcpServer> links;

  MockMcpServer link() {
    final server = MockMcpServer()..withSubscription();
    server.withResources(const []);
    when(() => server.client.isConnected).thenReturn(true);
    return server;
  }

  setUp(() async {
    storage = InMemoryServerStorage();
    await storage.saveServer(ServerConfig(
      id: 'air',
      name: 'Air Monitor',
      description: 'bench board',
      transportType: TransportType.streamableHttp,
      transportConfig: const {'baseUrl': 'tcp://air.local:6270'},
    ));
    links = <MockMcpServer>[];
    core = AppPlayerCoreService.forTesting(
      connector: (_) async {
        final server = link();
        links.add(server);
        return server.client;
      },
    );
    await core.initialize(
        storage: storage, bundleInstallRoot: '/tmp/core-origin-follow', appPlayerVersion: '0.1.0');
  });

  tearDown(() async {
    await core.dispose();
  });

  test('a watched origin is re-subscribed on the reconnected client', () async {
    final origin = await core.openSavedDeviceAsOrigin('air');
    final seen = <String>[];
    final sub = origin.resourceUpdates.listen(seen.add);
    await origin.subscribeResource('air://co2');
    verify(() => links.first.client.subscribeResource('air://co2')).called(1);

    // The old link dies, as on a background round trip.
    when(() => links.first.client.isConnected).thenReturn(false);
    await core.connectionManagerForInternals.reconnect('air');
    await pumpEventQueue();

    expect(links, hasLength(2), reason: 'premise: a new client was dialled');
    verify(() => links.last.client.subscribeResource('air://co2')).called(1);
    expect(seen, contains('air://co2'),
        reason: 'the watcher is told to re-read after the move');
    expect(origin.isConnected, isTrue,
        reason: 'the origin now speaks through the live client');

    await sub.cancel();
  });

  test('a device no view watches is not adopted on reconnect', () async {
    final saved = await storage.getById('air');
    await core.connectionManagerForInternals.connect(saved!);
    await core.connectionManagerForInternals.reconnect('air');
    await pumpEventQueue();

    expect(core.kernelConnectionsForInternals, isEmpty,
        reason: 'reconnect moves an origin, it never creates one');
  });
}
