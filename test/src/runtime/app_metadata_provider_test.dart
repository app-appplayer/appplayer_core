import 'package:appplayer_core/src/bundle/bundle_uri_resolver.dart';
import 'package:appplayer_core/src/metadata/app_metadata.dart';
import 'package:appplayer_core/src/metadata/app_metadata_sink.dart';
import 'package:appplayer_core/src/runtime/app_metadata_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_bundle/mcp_bundle.dart'
    hide BundleLoadException, BundleLoader, MetricsPort;
import 'package:mcp_client/mcp_client.dart';
import 'package:mocktail/mocktail.dart';

import '../../helpers/mocks.dart';

ReadResourceResult _jsonResult(String text) => ReadResourceResult(
      contents: [
        ResourceContentInfo(
            uri: 'ui://app/info', mimeType: 'application/json', text: text),
      ],
    );

class _RecordingSink implements AppMetadataSink {
  AppMetadata? last;
  int callCount = 0;
  bool throwOnCall = false;

  @override
  Future<void> onMetadata(AppMetadata metadata) async {
    callCount++;
    last = metadata;
    if (throwOnCall) throw StateError('sink boom');
  }
}

void main() {
  group('AppMetadataProvider (MOD-RUNTIME-006)', () {
    late MockClient client;

    setUp(() {
      client = MockClient();
    });

    test('TC-META-001: online success', () async {
      when(() => client.readResource('ui://app/info')).thenAnswer(
        (_) async => _jsonResult(
          '{"name":"Foo","version":"2.1.0","category":"Tools","icon":"https://x/icon.png"}',
        ),
      );
      final sink = _RecordingSink();
      final provider = AppMetadataProvider(sink: sink);
      final metadata = await provider.fetchFromServer(client, 'srv1');
      await provider.publish(metadata);

      expect(metadata, isNotNull);
      expect(metadata!.name, 'Foo');
      expect(metadata.version, '2.1.0');
      expect(metadata.category, 'Tools');
      expect(metadata.iconUri, 'https://x/icon.png');
      expect(sink.callCount, 1);
    });

    test('TC-META-002: online miss returns null (graceful fallback)', () async {
      when(() => client.readResource('ui://app/info'))
          .thenThrow(StateError('not supported'));
      final provider = AppMetadataProvider();
      final metadata = await provider.fetchFromServer(client, 'srv1');
      expect(metadata, isNull);
    });

    test('TC-META-003: from bundle manifest', () async {
      final bundle = McpBundle(
        manifest: BundleManifest(
          id: 'b1',
          name: 'Demo',
          version: '1.0.0',
          type: BundleType.application,
          icon: 'bundle://assets/icon.png',
          category: AppCategory.entertainment,
        ),
      );
      final resolver = BundleUriResolver(bundleRootPath: '/b');
      final provider = AppMetadataProvider();
      final metadata = provider.fromBundle(bundle, resolver);
      expect(metadata.appId, 'b1');
      expect(metadata.sourceKind, 'localBundle');
      expect(metadata.iconUri, 'file:///b/assets/icon.png');
      expect(metadata.category, 'entertainment');
    });

    test('TC-META-010: manifest localization reaches the metadata', () {
      final bundle = McpBundle(
        manifest: BundleManifest(
          id: 'b1',
          name: 'Demo',
          version: '1.0.0',
          type: BundleType.application,
          description: 'A demo',
          localization: const {
            'ko': LocalizedInfo(
              name: '데모',
              description: '데모 앱',
              icon: 'bundle://assets/icon_ko.png',
            ),
            'zh-Hans': LocalizedInfo(name: '演示'),
          },
        ),
      );
      final metadata = AppMetadataProvider()
          .fromBundle(bundle, BundleUriResolver(bundleRootPath: '/b'));
      final ko = metadata.localizedFor('ko-KR')!;
      expect(ko.name, '데모');
      expect(ko.description, '데모 앱');
      expect(ko.iconUri, 'file:///b/assets/icon_ko.png');
      expect(metadata.localizedFor('zh')!.name, '演示');
      expect(metadata.localizedFor('ja'), isNull);
      expect(metadata.description, 'A demo');
      expect(LocalizedAppMetadata.fromJson(ko.toJson())!.iconUri, ko.iconUri);
    });

    test('TC-META-004: sink exception swallowed', () async {
      when(() => client.readResource('ui://app/info'))
          .thenAnswer((_) async => _jsonResult('{"name":"X","version":"1"}'));
      final sink = _RecordingSink()..throwOnCall = true;
      final provider = AppMetadataProvider(sink: sink);
      final metadata = await provider.fetchFromServer(client, 'srv1');
      await provider.publish(metadata);
      expect(sink.callCount, 1);
    });

    test('TC-META-005: no sink → publish is no-op', () async {
      final provider = AppMetadataProvider();
      await provider.publish(const AppMetadata(
        appId: 'x',
        sourceKind: 'online',
        name: 'X',
        version: '1',
      ));
    });

    test('TC-META-006: transient miss then success is retried and lands',
        () async {
      var calls = 0;
      when(() => client.readResource('ui://app/info')).thenAnswer((_) async {
        calls++;
        // First two reads race a cold server (throw / empty); the third
        // succeeds — mirrors "enter/exit a few times and it finally shows".
        if (calls == 1) throw StateError('stream not ready');
        if (calls == 2) return ReadResourceResult(contents: []);
        return _jsonResult('{"name":"Foo","version":"2.1.0"}');
      });
      final provider = AppMetadataProvider();
      final metadata = await provider.fetchFromServer(
        client,
        'srv1',
        retries: 3,
        retryDelay: Duration.zero,
      );
      expect(metadata, isNotNull);
      expect(metadata!.name, 'Foo');
      expect(calls, 3);
    });

    test('TC-META-007: retries are exhausted → null (no infinite loop)',
        () async {
      var calls = 0;
      when(() => client.readResource('ui://app/info')).thenAnswer((_) async {
        calls++;
        throw StateError('still cold');
      });
      final provider = AppMetadataProvider();
      final metadata = await provider.fetchFromServer(
        client,
        'srv1',
        retries: 2,
        retryDelay: Duration.zero,
      );
      expect(metadata, isNull);
      expect(calls, 3, reason: 'initial attempt + 2 retries');
    });

    test('TC-META-008: definitive miss (malformed payload) is not retried',
        () async {
      var calls = 0;
      when(() => client.readResource('ui://app/info')).thenAnswer((_) async {
        calls++;
        return _jsonResult('"not an object"');
      });
      final provider = AppMetadataProvider();
      final metadata = await provider.fetchFromServer(
        client,
        'srv1',
        retries: 3,
        retryDelay: Duration.zero,
      );
      expect(metadata, isNull);
      expect(calls, 1, reason: 'a malformed payload will not heal on retry');
    });

    test('TC-META-009: default (retries: 0) is a single best-effort attempt',
        () async {
      var calls = 0;
      when(() => client.readResource('ui://app/info')).thenAnswer((_) async {
        calls++;
        throw StateError('cold');
      });
      final provider = AppMetadataProvider();
      final metadata = await provider.fetchFromServer(client, 'srv1');
      expect(metadata, isNull);
      expect(calls, 1);
    });
  });
}
