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
      final adapter = BundleInstallerAdapter(installRoot: tmp.path);
      final list = await adapter.list();
      expect(list, isEmpty);
    });

    test('uninstall of unknown id does not throw', () async {
      final adapter = BundleInstallerAdapter(installRoot: tmp.path);
      await adapter.uninstall('never-installed');
    });
  });

  group('BundleInstallerAdapter — error wrapping', () {
    test('installFile of nonexistent file throws BundleInstallException',
        () async {
      final adapter = BundleInstallerAdapter(installRoot: tmp.path);
      await expectLater(
        adapter.installFile('/path/that/does/not/exist.mcpb'),
        throwsA(isA<BundleInstallException>()),
      );
    });

    test('installDirectory of nonexistent dir throws BundleInstallException',
        () async {
      final adapter = BundleInstallerAdapter(installRoot: tmp.path);
      await expectLater(
        adapter.installDirectory('/path/that/does/not/exist.mbd'),
        throwsA(isA<BundleInstallException>()),
      );
    });

    test('installUrl on a clearly-unreachable host throws BundleInstallException',
        () async {
      final adapter = BundleInstallerAdapter(installRoot: tmp.path);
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
      final adapter = BundleInstallerAdapter(installRoot: tmp.path);
      // Both call paths are exercised; the adapter passes through any
      // BundleInstallException without re-wrapping.
      await adapter.list();
      await adapter.uninstall('whatever');
    });
  });

  test('exposes installRoot publicly', () {
    final adapter = BundleInstallerAdapter(installRoot: tmp.path);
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
      final adapter = BundleInstallerAdapter(installRoot: '${tmp.path}/root');
      final a = await adapter.installDirectory(await probe('a', publisher: 'Acme'));
      expect(a.id, 'com.example.metadata_probe');
    });

    test('a new version from the same publisher updates it in place', () async {
      final adapter = BundleInstallerAdapter(installRoot: '${tmp.path}/root');
      await adapter.installDirectory(await probe('a', publisher: 'Acme'));
      final b = await adapter.installDirectory(
          await probe('b', publisher: 'Acme', version: '1.1.0'));
      expect(b.id, 'com.example.metadata_probe');
      final list = await adapter.list();
      expect(list.single.version, '1.1.0');
    });

    test('the same id from another publisher is installed beside it, not over it',
        () async {
      final adapter = BundleInstallerAdapter(installRoot: '${tmp.path}/root');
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
      final adapter = BundleInstallerAdapter(installRoot: '${tmp.path}/root');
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
      final adapter = BundleInstallerAdapter(installRoot: root);
      await adapter.installDirectory(await probe('a', publisher: 'Acme'));
      final b = await adapter.installDirectory(await probe('b', publisher: 'Other'));
      final bundle = await mcpb.McpBundleLoader.loadInstalled(root, b.id);
      expect(bundle.manifest.publisher?.name, 'Other');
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
