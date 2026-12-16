import 'dart:async';

import 'package:appplayer_core/appplayer_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_client/mcp_client.dart' hide ConnectionState, Logger;
import 'package:mocktail/mocktail.dart';

import '../helpers/in_memory_server_storage.dart';
import '../helpers/mock_mcp_server.dart';

/// An app opened while its metadata is being read keeps its connection.
///
/// Registering a server reads its metadata on a connection of its own and
/// closes it when nobody holds it (23 §6.1.4). An open that starts while that
/// connection is still being made waits for it and rides it — so the open is
/// a holder from the moment it starts waiting, not from when the wait ends.
/// Counted late, the metadata read found nobody holding the link and closed
/// it under the open: a stdio app tapped right after it was added showed
/// "Cannot open app", and Retry opened it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    registerFallbackValue(TransportConfig.stdio(command: 'dart'));
    registerFallbackValue(<String, dynamic>{});
  });

  late InMemoryServerStorage storage;
  late AppPlayerCoreService core;
  late MockMcpServer server;
  late Completer<void> dialled;
  late int dials;

  setUp(() async {
    storage = InMemoryServerStorage();
    await storage.saveServer(ServerConfig(
      id: 'cafe.pos',
      name: 'Cafe POS',
      description: '',
      transportType: TransportType.stdio,
      transportConfig: const {
        'command': 'dart',
        'arguments': ['run', 'bin/server.dart'],
      },
    ));

    server = MockMcpServer();
    server.withResources([
      Resource(
        uri: 'ui://app',
        name: 'App',
        description: '',
        mimeType: 'application/json',
      ),
    ]);
    server.withResourceContent('ui://app', minimalAppDefinition(id: 'cafe'));
    when(() => server.client.isConnected).thenReturn(true);

    // The process takes a moment to answer, as a freshly started one does.
    dialled = Completer<void>();
    dials = 0;
    core = AppPlayerCoreService.forTesting(
      connector: (_) async {
        dials++;
        await dialled.future;
        return server.client;
      },
    );
    await core.initialize(
        storage: storage, bundleInstallRoot: '/tmp/core-open-during-metadata', appPlayerVersion: '0.1.0');
  });

  tearDown(() async {
    await core.dispose();
  });

  test('an open that starts during the metadata read keeps the connection',
      () async {
    final metadata = core.fetchServerMetadata('cafe.pos');
    await Future<void>.delayed(Duration.zero);
    final open = core.openAppFromServer('cafe.pos');
    await Future<void>.delayed(Duration.zero);

    dialled.complete();
    await metadata;
    final session = await open;

    expect(dials, 1, reason: 'the open rides the link the read is making');
    expect(core.isServerConnected('cafe.pos'), isTrue,
        reason: 'the read must not close a link the open holds');
    verifyNever(() => server.client.disconnect());
    await session.close();
  });

  test('the app closing afterwards still lets the connection go', () async {
    final metadata = core.fetchServerMetadata('cafe.pos');
    await Future<void>.delayed(Duration.zero);
    final open = core.openAppFromServer('cafe.pos');
    await Future<void>.delayed(Duration.zero);
    dialled.complete();
    await metadata;
    final session = await open;

    await session.close();
    expect(core.isServerConnected('cafe.pos'), isFalse);
  });
}
