/// The version a host passes to `initialize` is the one its installs are
/// checked against (bundle spec 10 §10.5.1, platform spec 06 ⑤): the
/// AppPlayer version, never the UI DSL version.
library;

import 'dart:convert';
import 'dart:io';

import 'package:appplayer_core/appplayer_core.dart';
import 'package:flutter_test/flutter_test.dart';

import '../helpers/in_memory_server_storage.dart';

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('core-install-version-');
  });
  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  Future<String> bundleNeeding(String min) async {
    final dir = Directory('${tmp.path}/src-$min.mbd');
    final from = Directory('test/fixtures/metadata_probe.mbd');
    await for (final e in from.list(recursive: true)) {
      if (e is File) {
        final rel = e.path.substring(from.path.length + 1);
        await File('${dir.path}/$rel').create(recursive: true);
        await e.copy('${dir.path}/$rel');
      }
    }
    final file = File('${dir.path}/manifest.json');
    final doc = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    doc['compatibility'] = {'minRuntimeVersion': min};
    await file.writeAsString(jsonEncode(doc));
    return dir.path;
  }

  Future<AppPlayerCoreService> coreOn(String appPlayerVersion) async {
    final core = AppPlayerCoreService();
    await core.initialize(
      storage: InMemoryServerStorage(),
      bundleInstallRoot: '${tmp.path}/root-$appPlayerVersion',
      appPlayerVersion: appPlayerVersion,
    );
    addTearDown(core.dispose);
    return core;
  }

  test('a bundle needing a newer AppPlayer is refused by an older one',
      () async {
    final core = await coreOn('0.1.9+18');
    await expectLater(
      core.installBundleFromDirectory(await bundleNeeding('0.1.18')),
      throwsA(isA<BundleInstallException>().having(
          (e) => e.reason, 'reason', BundleInstallReason.compatibility)),
    );
  });

  test('the same bundle installs on an AppPlayer that has that version',
      () async {
    final core = await coreOn('0.1.18+27');
    final installed =
        await core.installBundleFromDirectory(await bundleNeeding('0.1.18'));
    expect(installed.id, 'com.example.metadata_probe');
  });
}
