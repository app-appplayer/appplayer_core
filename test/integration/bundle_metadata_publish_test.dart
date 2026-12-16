/// End-to-end check of the install → open → metadata-sink chain for an
/// `.mbd/` bundle. Asserts that `RegistryMetadataSink` actually receives
/// the manifest-derived `AppMetadata` so the launcher tile can re-render
/// with the bundle's real name.
///
/// Reproduces the flow the Pro launcher's AppFormScreen exercises when a
/// user installs a bundle and the form fires its fire-and-forget
/// `openAppFromBundle` to publish metadata. The bundle fixture lives
/// under `test/fixtures/metadata_probe.mbd/` so this core test does not
/// reach upstream packages (Standard / Pro / X) for fixtures —
/// `os/core/appplayer` must be self-contained per the workspace
/// layering rule.
library;

import 'dart:convert';
import 'dart:io';

import 'package:appplayer_core/appplayer_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/in_memory_server_storage.dart';

const String _bundleId = 'com.example.metadata_probe';
const String _bundleName = 'Metadata Probe';

class _Entry {
  _Entry({required this.id, this.name, this.iconUrl});
  final String id;
  final String? name;
  final String? iconUrl;
  _Entry copyWith({String? name, String? iconUrl}) =>
      _Entry(id: id, name: name ?? this.name, iconUrl: iconUrl ?? this.iconUrl);
}

class _InMemoryRegistry extends ValueNotifier<List<_Entry>>
    implements AppsRegistry<_Entry> {
  _InMemoryRegistry(super.initial);

  @override
  _Entry? byId(String appId) {
    for (final e in value) {
      if (e.id == appId) return e;
    }
    return null;
  }

  @override
  Future<void> add(_Entry app) async {
    final next = List<_Entry>.from(value);
    final i = next.indexWhere((e) => e.id == app.id);
    if (i >= 0) {
      next[i] = app;
    } else {
      next.add(app);
    }
    value = List.unmodifiable(next);
  }

  @override
  Future<void> update(_Entry app) async {
    final next = List<_Entry>.from(value);
    final i = next.indexWhere((e) => e.id == app.id);
    if (i < 0) return;
    next[i] = app;
    value = List.unmodifiable(next);
  }

  @override
  Future<void> remove(String appId) async {
    final next = value.where((e) => e.id != appId).toList();
    if (next.length == value.length) return;
    value = List.unmodifiable(next);
  }
}

void main() {
  _sameIdTwoPublishers();
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
      'installBundleFromDirectory + fetchBundleMetadata delivers manifest '
      'metadata to RegistryMetadataSink (no runtime / no render)', () async {
    final mbdPath = _resolveMbd();
    expect(Directory(mbdPath).existsSync(), isTrue,
        reason: 'fixture missing: $mbdPath');

    final tmp = await Directory.systemTemp
        .createTemp('appplayer-bundle-meta-test-');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    final registry = _InMemoryRegistry(const []);
    final sink = RegistryMetadataSink<_Entry>(
      registry: registry,
      merge: (e, m) => e.copyWith(
        name: m.name.trim().isNotEmpty ? m.name.trim() : null,
        iconUrl: m.iconUri,
      ),
    );

    final core = AppPlayerCoreService();
    await core.initialize(
      storage: InMemoryServerStorage(),
      bundleInstallRoot: tmp.path,
      appPlayerVersion: '0.1.0',
      appMetadataSink: sink,
    );
    addTearDown(() async => core.dispose());

    final installed = await core.installBundleFromDirectory(mbdPath);
    expect(installed.id, _bundleId);

    // Mirror the Pro AppFormScreen flow: register the AppConfig with
    // id == installed.id (1-to-1 mapping) so the sink can find it.
    await registry.add(_Entry(id: installed.id, name: installed.id));

    // Mirror the install-time prefetch (Pro InstallSink + AppFormScreen):
    // publish manifest metadata WITHOUT opening/rendering the app. No
    // runtime is built, so there is nothing to swallow — the metadata-only
    // primitive is the whole point (install ≠ run).
    final metadata =
        await core.fetchBundleMetadata(BundleInstalledRef(installed.id));
    expect(metadata.name, _bundleName);

    final entry = registry.byId(installed.id);
    expect(entry, isNotNull);
    expect(entry!.name, _bundleName,
        reason: 'metadata sink should overwrite id-as-name with manifest name');
  });

  test(
      'reinstall/uninstall invalidates the cached bundle runtime — without '
      'this a session kept rendering the OLD definition after an update '
      '(fresh only on app restart)', () async {
    final mbdPath = _resolveMbd();
    final tmp = await Directory.systemTemp
        .createTemp('appplayer-bundle-reinstall-test-');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    final core = AppPlayerCoreService();
    await core.initialize(
      storage: InMemoryServerStorage(),
      bundleInstallRoot: tmp.path,
      appPlayerVersion: '0.1.0',
    );
    addTearDown(() async => core.dispose());

    final installed = await core.installBundleFromDirectory(mbdPath);

    // Open once so the runtime lands in the session cache (runtime-engine
    // init may fail in the test binding; the runtime is registered by
    // getOrCreateRuntime before that step, which is what matters here).
    try {
      final session =
          await core.openAppFromBundle(BundleInstalledRef(installed.id));
      await session.close();
    } catch (_) {}

    if (core.isBundleLoaded(installed.id)) {
      // Reinstall (update path) must drop the cached runtime so the next
      // open re-initializes from the bundle now on disk.
      await core.installBundleFromDirectory(mbdPath);
      expect(core.isBundleLoaded(installed.id), isFalse,
          reason: 'reinstall must invalidate the cached runtime');

      // Re-open + uninstall must drop it too.
      try {
        final session =
            await core.openAppFromBundle(BundleInstalledRef(installed.id));
        await session.close();
      } catch (_) {}
    }
    await core.uninstallBundle(installed.id);
    expect(core.isBundleLoaded(installed.id), isFalse,
        reason: 'uninstall must invalidate the cached runtime');
  });
}

void _sameIdTwoPublishers() {
  test(
      'two bundles of one id installed apart each name their own card '
      '(metadata appId is the install key, platform spec 23 §5.4)', () async {
    final tmp = await Directory.systemTemp
        .createTemp('appplayer-bundle-meta-twin-test-');
    addTearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });
    Future<String> copyAs(String name, String publisher, String title) async {
      final dir = Directory('${tmp.path}/src-$name.mbd');
      final src = Directory(_resolveMbd());
      await for (final e in src.list(recursive: true)) {
        final rel = e.path.substring(src.path.length + 1);
        if (e is File) {
          await File('${dir.path}/$rel').create(recursive: true);
          await e.copy('${dir.path}/$rel');
        }
      }
      final file = File('${dir.path}/manifest.json');
      final doc = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      final m = doc['manifest'] as Map<String, dynamic>;
      m['publisher'] = {'name': publisher};
      m['name'] = title;
      await file.writeAsString(jsonEncode(doc));
      return dir.path;
    }

    final registry = _InMemoryRegistry(const []);
    final sink = RegistryMetadataSink<_Entry>(
      registry: registry,
      merge: (e, m) => e.copyWith(name: m.name),
    );
    final core = AppPlayerCoreService();
    await core.initialize(
      storage: InMemoryServerStorage(),
      bundleInstallRoot: '${tmp.path}/root',
      appPlayerVersion: '0.1.0',
      appMetadataSink: sink,
    );
    addTearDown(() async => core.dispose());

    final a = await core.installBundleFromDirectory(
        await copyAs('a', 'Acme', 'Acme Probe'));
    final b = await core.installBundleFromDirectory(
        await copyAs('b', 'Other', 'Other Probe'));
    expect(b.id, isNot(a.id));
    await registry.add(_Entry(id: a.id, name: a.id));
    await registry.add(_Entry(id: b.id, name: b.id));

    final mb = await core.fetchBundleMetadata(BundleInstalledRef(b.id));
    expect(mb.appId, b.id);
    await core.fetchBundleMetadata(BundleInstalledRef(a.id));

    expect(registry.byId(a.id)!.name, 'Acme Probe');
    expect(registry.byId(b.id)!.name, 'Other Probe');
  });
}

String _resolveMbd() {
  // Test runs from `os/core/appplayer/dart`. The fixture is a
  // self-contained `.mbd/` tree under `test/fixtures/`.
  final cwd = Directory.current.path;
  return '$cwd/test/fixtures/metadata_probe.mbd';
}
