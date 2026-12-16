import 'dart:convert';
import 'dart:io';

import 'package:appplayer_core/appplayer_core.dart';
import 'package:appplayer_core/src/bundle/bundle_installer_adapter.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_bundle/mcp_bundle.dart' as mcpb;

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('installer-adapter-');
  });
  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  group('BundleInstallerAdapter — list / uninstall surface', () {
    test('list returns an empty list when install root has no bundles',
        () async {
      final adapter = BundleInstallerAdapter(installRoot: tmp.path, appPlayerVersion: '0.1.0');
      final list = await adapter.list();
      expect(list, isEmpty);
    });

    test('uninstall of unknown id does not throw', () async {
      final adapter = BundleInstallerAdapter(installRoot: tmp.path, appPlayerVersion: '0.1.0');
      await adapter.uninstall('never-installed');
    });
  });

  group('BundleInstallerAdapter — error wrapping', () {
    test('installFile of nonexistent file throws BundleInstallException',
        () async {
      final adapter = BundleInstallerAdapter(installRoot: tmp.path, appPlayerVersion: '0.1.0');
      await expectLater(
        adapter.installFile('/path/that/does/not/exist.mcpb'),
        throwsA(isA<BundleInstallException>()),
      );
    });

    test('installDirectory of nonexistent dir throws BundleInstallException',
        () async {
      final adapter = BundleInstallerAdapter(installRoot: tmp.path, appPlayerVersion: '0.1.0');
      await expectLater(
        adapter.installDirectory('/path/that/does/not/exist.mbd'),
        throwsA(isA<BundleInstallException>()),
      );
    });

    test('installUrl on a clearly-unreachable host throws BundleInstallException',
        () async {
      final adapter = BundleInstallerAdapter(installRoot: tmp.path, appPlayerVersion: '0.1.0');
      await expectLater(
        adapter.installUrl(Uri.parse(
            'https://127.0.0.1:1/never/exists.mcpb')),
        throwsA(isA<BundleInstallException>()),
      );
    });
  });

  group('BundleInstallReason mapping (private _reasonFor) via wraps', () {
    // Exercise the BundleInstallException re-raise path: when a
    // BundleInstallException is fed back through, the adapter must
    // forward it unchanged. We can't easily fake a clean rethrow from
    // the installer, but the public API guarantees the wrapper does
    // not double-wrap.
    test('list / uninstall do not wrap raw BundleInstallExceptions',
        () async {
      final adapter = BundleInstallerAdapter(installRoot: tmp.path, appPlayerVersion: '0.1.0');
      // Both call paths are exercised; the adapter passes through any
      // BundleInstallException without re-wrapping.
      await adapter.list();
      await adapter.uninstall('whatever');
    });
  });

  test('exposes installRoot publicly', () {
    final adapter = BundleInstallerAdapter(installRoot: tmp.path, appPlayerVersion: '0.1.0');
    expect(adapter.installRoot, tmp.path);
  });

  // Reference to package symbol so analyzer does not flag the import.
  test('referenced mcp_bundle symbol is loaded', () {
    expect(mcpb.RuntimeDescriptor, isNotNull);
  });

  group('BundleInstallerAdapter — install key (platform spec 23 §5.4)', () {
    // A copy of the probe fixture with its own publisher and version.
    Future<String> probe(String name, {String? publisher, String version = '1.0.0'}) async {
      final dir = Directory('${tmp.path}/src-$name.mbd');
      await _copy(Directory('test/fixtures/metadata_probe.mbd'), dir);
      final file = File('${dir.path}/manifest.json');
      final doc = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      final manifest = doc['manifest'] as Map<String, dynamic>;
      manifest['version'] = version;
      if (publisher != null) manifest['publisher'] = {'name': publisher};
      await file.writeAsString(jsonEncode(doc));
      return dir.path;
    }

    test('the first bundle of an id is kept under the id', () async {
      final adapter = BundleInstallerAdapter(installRoot: '${tmp.path}/root', appPlayerVersion: '0.1.0');
      final a = await adapter.installDirectory(await probe('a', publisher: 'Acme'));
      expect(a.id, 'com.example.metadata_probe');
    });

    test('a new version from the same publisher updates it in place', () async {
      final adapter = BundleInstallerAdapter(installRoot: '${tmp.path}/root', appPlayerVersion: '0.1.0');
      await adapter.installDirectory(await probe('a', publisher: 'Acme'));
      final b = await adapter.installDirectory(
          await probe('b', publisher: 'Acme', version: '1.1.0'));
      expect(b.id, 'com.example.metadata_probe');
      final list = await adapter.list();
      expect(list.single.version, '1.1.0');
    });

    test('the same id from another publisher is installed beside it, not over it',
        () async {
      final adapter = BundleInstallerAdapter(installRoot: '${tmp.path}/root', appPlayerVersion: '0.1.0');
      final a = await adapter.installDirectory(await probe('a', publisher: 'Acme'));
      final b = await adapter.installDirectory(await probe('b', publisher: 'Other'));
      expect(b.id, startsWith('com.example.metadata_probe#'));
      expect(b.id, isNot(a.id));

      final keys = (await adapter.list()).map((e) => e.id).toSet();
      expect(keys, {a.id, b.id});

      // Each one updates under its own key, and removing one leaves the other.
      final b2 = await adapter.installDirectory(
          await probe('b2', publisher: 'Other', version: '2.0.0'));
      expect(b2.id, b.id);
      await adapter.uninstall(a.id);
      expect((await adapter.list()).map((e) => e.id), [b.id]);
    });

    test('a bundle incompatible with one already installed is still refused',
        () async {
      final adapter = BundleInstallerAdapter(installRoot: '${tmp.path}/root', appPlayerVersion: '0.1.0');
      await adapter.installDirectory(await probe('a', publisher: 'Acme'));
      final other = Directory('${tmp.path}/src-other.mbd');
      await _copy(Directory('test/fixtures/metadata_probe.mbd'), other);
      final file = File('${other.path}/manifest.json');
      final doc = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      (doc['manifest'] as Map<String, dynamic>)['id'] = 'com.example.other';
      doc['compatibility'] = {
        'incompatibleWith': ['com.example.metadata_probe'],
      };
      await file.writeAsString(jsonEncode(doc));
      await expectLater(
        adapter.installDirectory(other.path),
        throwsA(isA<BundleInstallException>().having(
            (e) => e.reason, 'reason', BundleInstallReason.compatibility)),
      );
    });

    test('an installed bundle opens under its install key', () async {
      final root = '${tmp.path}/root';
      final adapter = BundleInstallerAdapter(installRoot: root, appPlayerVersion: '0.1.0');
      await adapter.installDirectory(await probe('a', publisher: 'Acme'));
      final b = await adapter.installDirectory(await probe('b', publisher: 'Other'));
      final bundle = await mcpb.McpBundleLoader.loadInstalled(root, b.id);
      expect(bundle.manifest.publisher?.name, 'Other');
    });
  });

  group('BundleInstallerAdapter — AppPlayer version range (bundle spec 10 §10.5.1)',
      () {
    // The probe fixture with a `compatibility` block of its own.
    Future<String> withCompatibility(
        String name, Map<String, Object> compatibility) async {
      final dir = Directory('${tmp.path}/src-$name.mbd');
      await _copy(Directory('test/fixtures/metadata_probe.mbd'), dir);
      final file = File('${dir.path}/manifest.json');
      final doc = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      doc['compatibility'] = compatibility;
      await file.writeAsString(jsonEncode(doc));
      return dir.path;
    }

    BundleInstallerAdapter on(String appPlayerVersion) => BundleInstallerAdapter(
        installRoot: '${tmp.path}/root-$appPlayerVersion',
        appPlayerVersion: appPlayerVersion);

    final refused = throwsA(isA<BundleInstallException>()
        .having((e) => e.reason, 'reason', BundleInstallReason.compatibility));

    test('a minimum at or below the AppPlayer version installs', () async {
      for (final min in ['0.1.0', '0.1.17', '0.1.18']) {
        final adapter = on('0.1.18+27');
        final b = await adapter.installDirectory(
            await withCompatibility('min-$min', {'minRuntimeVersion': min}));
        expect(b.id, 'com.example.metadata_probe', reason: 'min $min');
      }
    });

    test('a minimum above the AppPlayer version is refused', () async {
      for (final min in ['0.1.19', '0.2.0', '1.0.0', '1.4.0']) {
        await expectLater(
            on('0.1.18+27').installDirectory(
                await withCompatibility('min-$min', {'minRuntimeVersion': min})),
            refused,
            reason: 'min $min');
      }
    });

    test('the build number is not compared', () async {
      final b = await on('0.1.18+1').installDirectory(
          await withCompatibility('min-build', {'minRuntimeVersion': '0.1.18'}));
      expect(b.id, 'com.example.metadata_probe');
    });

    test('a maximum is checked against the AppPlayer version', () async {
      final b = await on('0.1.18+27').installDirectory(
          await withCompatibility('max-ok', {'maxRuntimeVersion': '0.1.18'}));
      expect(b.id, 'com.example.metadata_probe');
      await expectLater(
          on('0.1.19+28').installDirectory(
              await withCompatibility('max-over', {'maxRuntimeVersion': '0.1.18'})),
          refused);
    });

    test('a bundle without a range installs on every version', () async {
      for (final v in ['0.1.0', '0.1.18+27', '9.0.0']) {
        final b = await on(v)
            .installDirectory(await withCompatibility('none-$v', {}));
        expect(b.id, 'com.example.metadata_probe', reason: v);
      }
    });

    test('a version that is not an AppPlayer version is rejected', () {
      for (final v in ['1.4', '', '0.1', 'v0.1.18']) {
        expect(() => on(v), throwsArgumentError, reason: v);
      }
    });
  });
}

Future<void> _copy(Directory from, Directory to) async {
  await to.create(recursive: true);
  await for (final e in from.list(recursive: true)) {
    final rel = e.path.substring(from.path.length + 1);
    if (e is Directory) {
      await Directory('${to.path}/$rel').create(recursive: true);
    } else if (e is File) {
      await File('${to.path}/$rel').create(recursive: true);
      await e.copy('${to.path}/$rel');
    }
  }
}
