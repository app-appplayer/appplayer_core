import 'package:appplayer_core/appplayer_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_client/mcp_client.dart' hide ConnectionState, Logger;
import 'package:mocktail/mocktail.dart';

import '../helpers/in_memory_server_storage.dart';
import '../helpers/mock_mcp_server.dart';

/// Two devices that serve the same bundle are two devices (platform spec 23
/// §5.4).
///
/// The served bundle's sections used to run under the bundle's id. The second
/// device then shared the first one's activation and tool names, and closing
/// either device unregistered the tools the other was still using.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    registerFallbackValue(TransportConfig.stdio(command: 'dart'));
    registerFallbackValue(<String, dynamic>{});
  });

  const doc = <String, dynamic>{
    'schemaVersion': '1.0.0',
    'manifest': {'id': 'acme.air', 'name': 'Air', 'version': '1.0.0'},
    'tools': {
      'tools': [
        {
          'name': 'forecast',
          'kind': 'cloud',
          'target': {'url': 'https://api.example.com/forecast'},
        },
      ],
    },
  };

  MockMcpServer device() {
    final server = MockMcpServer();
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
    server.withResourceContent('ui://app', minimalAppDefinition(id: 'air'));
    server.withResourceContent('bundle://manifest.json', doc);
    when(() => server.client.isConnected).thenReturn(true);
    return server;
  }

  late AppPlayerCoreService core;

  setUp(() async {
    final storage = InMemoryServerStorage();
    await storage.saveServer(_device('acme.air#u1'));
    await storage.saveServer(_device('acme.air#u2'));
    // One device per dial, in the order the tests open them.
    final devices = [device(), device()];
    var dials = 0;
    core = AppPlayerCoreService.forTesting(
      connector: (_) async => devices[dials++].client,
    );
    await core.initialize(
        storage: storage, bundleInstallRoot: '/tmp/core-served-per-device', appPlayerVersion: '0.1.0');
  });

  tearDown(() async {
    await core.dispose();
  });

  test('each device runs the bundle under its own connection', () async {
    await core.openAppFromServer('acme.air#u1');
    await core.openAppFromServer('acme.air#u2');

    expect(
      core.inProcessToolNames,
      containsAll(['served:acme.air#u1.forecast', 'served:acme.air#u2.forecast']),
    );
  });

  test('closing one device leaves the other one\'s bundle running', () async {
    final first = await core.openAppFromServer('acme.air#u1');
    await core.openAppFromServer('acme.air#u2');

    await first.close();

    expect(core.inProcessToolNames, isNot(contains('served:acme.air#u1.forecast')));
    expect(core.inProcessToolNames, contains('served:acme.air#u2.forecast'),
        reason: 'the second device is still open');
  });
}

ServerConfig _device(String id) => ServerConfig(
      id: id,
      name: 'Air',
      description: '',
      transportType: TransportType.stdio,
      transportConfig: const {'command': 'dart'},
    );
