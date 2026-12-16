import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:mcp_bundle/mcp_bundle.dart' as mcpb;

import '../exceptions.dart';
import '../logging/logger.dart';
import 'installed_app_bundle.dart';

/// Wraps `mcp_bundle.McpBundleInstaller` so Core can expose a stable
/// install / uninstall / list API without leaking `mcp_bundle` types
/// (MOD-BUNDLE-005, FR-INSTALL-001~008).
///
/// **Install key** (platform spec 23 §5.4). `manifest.id` names a bundle,
/// and two different bundles can carry the same one. A bundle's identity is
/// its id together with every identity value it carries — `publisher.name`,
/// `provider`, the verified signer — and one shared value never makes two
/// bundles one. So an incoming bundle replaces an installed one only when all
/// of them match (an update); otherwise it is installed beside it under its
/// own key, `<manifest id>#<identity hash>`. A key once given never changes.
///
/// `mcp_bundle` installs under `manifest.id`, so each install is first
/// checked into memory — the same validation, integrity and signature checks
/// — and then written to [store] under the key chosen here.
class BundleInstallerAdapter {
  /// Install into a directory on the local filesystem.
  BundleInstallerAdapter({
    required String installRoot,
    required String appPlayerVersion,
    Logger? logger,
  })  : installRoot = installRoot,
        store = mcpb.FileBundleInstallStore(installRoot),
        _runtime = _runtimeOf(appPlayerVersion),
        _logger = logger ?? NoopLogger();

  /// Install into host-provided storage.
  ///
  /// The form a host with no filesystem uses — the browser shell passes
  /// the account's storage here and installing works unchanged.
  BundleInstallerAdapter.onStore({
    required this.store,
    required String appPlayerVersion,
    Logger? logger,
  })  : installRoot = null,
        _runtime = _runtimeOf(appPlayerVersion),
        _logger = logger ?? NoopLogger();

  /// Install directory, when this adapter was built from one.
  final String? installRoot;

  /// Where installed bundles live.
  final mcpb.BundleInstallStore store;

  final Logger _logger;

  /// What a bundle's `compatibility` is checked against (bundle spec 10
  /// §10.5, §10.5.1): the AppPlayer version of the host, as `name+build`.
  /// Only the version name is compared; the `+build` part is ignored.
  final mcpb.RuntimeDescriptor _runtime;

  static mcpb.RuntimeDescriptor _runtimeOf(String appPlayerVersion) {
    if (!_appPlayerVersionPattern.hasMatch(appPlayerVersion)) {
      throw ArgumentError.value(
        appPlayerVersion,
        'appPlayerVersion',
        'must be the AppPlayer version as x.y.z or x.y.z+build',
      );
    }
    return mcpb.RuntimeDescriptor(
      version: appPlayerVersion,
      features: const <String>{},
    );
  }

  static final RegExp _appPlayerVersionPattern =
      RegExp(r'^\d+\.\d+\.\d+(\+\d+)?$');

  static const mcpb.TrustStore _trustStore = mcpb.EmptyTrustStore();

  /// Install from `.mcpb` bytes already in hand.
  ///
  /// The entry point a host without a filesystem uses: it downloaded the
  /// archive, so it has bytes and never a path. [installFile] is the
  /// same call with a read in front of it.
  Future<InstalledAppBundle> installBytes(Uint8List bytes) async {
    return _run('bytes', () async {
      final checked = mcpb.MemoryBundleInstallStore();
      final installed = await mcpb.McpBundleInstaller.installBytes(
        bytes,
        store: checked,
        runtime: _runtime,
        trustStore: _trustStore,
      );
      return _keep(checked, installed);
    });
  }

  Future<InstalledAppBundle> installFile(String filePath) async {
    return _run('file', () async {
      final checked = mcpb.MemoryBundleInstallStore();
      final installed = await mcpb.McpBundleInstaller.installFile(
        filePath,
        store: checked,
        runtime: _runtime,
        trustStore: _trustStore,
      );
      return _keep(checked, installed);
    });
  }

  Future<InstalledAppBundle> installDirectory(String mbdPath) async {
    return _run('directory', () async {
      final checked = mcpb.MemoryBundleInstallStore();
      final installed = await mcpb.McpBundleInstaller.installDirectory(
        mbdPath,
        store: checked,
        runtime: _runtime,
        trustStore: _trustStore,
      );
      return _keep(checked, installed);
    });
  }

  Future<InstalledAppBundle> installUrl(Uri url) async {
    return _run('url', () async {
      final checked = mcpb.MemoryBundleInstallStore();
      final installed = await mcpb.McpBundleInstaller.installUrl(
        url,
        store: checked,
        runtime: _runtime,
        trustStore: _trustStore,
      );
      return _keep(checked, installed);
    });
  }

  /// Writes a bundle [checked] into memory to [store] under its install key.
  Future<InstalledAppBundle> _keep(
    mcpb.BundleInstallStore checked,
    mcpb.InstalledBundle installed,
  ) async {
    final source = installed.files ?? await checked.openInstalled(installed.id);
    if (source == null) {
      throw mcpb.BundleNotFoundException(Uri.parse('bundle:${installed.id}'));
    }
    final bundle = await mcpb.McpBundleLoader.loadStore(source);
    return store.withLock(() async {
      final entries = await _installedEntries();
      // The check `mcp_bundle` runs against what is installed saw only the
      // memory store, so it is run again here against [store].
      final installedIds = {for (final e in entries) e.bundle.manifest.id};
      for (final other
          in bundle.compatibility?.incompatibleWith ?? const <String>[]) {
        if (installedIds.contains(other)) {
          throw mcpb.BundleCompatibilityException(
            'incompatible with already-installed $other',
            reason: 'incompatibleWith',
          );
        }
      }
      final key = _installKeyFor(installed, entries);
      final staging = await store.beginInstall(key);
      try {
        for (final path in await source.list()) {
          final bytes = await source.read(path);
          if (bytes != null) await staging.files.write(path, bytes);
        }
        final locator = await staging.promote();
        return InstalledAppBundle(
          id: key,
          version: installed.version,
          installedAt: installed.installedAt,
          installPath: locator,
          signer: installed.signer,
        );
      } catch (_) {
        await staging.abandon();
        rethrow;
      }
    });
  }

  /// The key [incoming] is kept under: an installed bundle of the same id
  /// whose identity values all match (an update); the bare id when no
  /// installed bundle holds it; its own `<id>#<identity hash>` otherwise.
  String _installKeyFor(
    mcpb.InstalledBundle incoming,
    List<({String key, mcpb.InstalledBundle bundle})> installed,
  ) {
    final product = incoming.manifest.id;
    final wanted = identityOf(incoming.manifest, incoming.signer);
    var productKeyTaken = false;
    for (final entry in installed) {
      if (entry.bundle.manifest.id != product) continue;
      if (entry.key == product) productKeyTaken = true;
      if (identityOf(entry.bundle.manifest, entry.bundle.signer) == wanted) {
        return entry.key;
      }
    }
    if (!productKeyTaken) return product;
    final hash = sha256.convert(utf8.encode(wanted)).toString();
    return '$product#${hash.substring(0, 12)}';
  }

  /// The identity values a bundle carries, as one comparable string.
  static String identityOf(mcpb.BundleManifest manifest, String? signer) =>
      jsonEncode([manifest.id, manifest.publisher?.name, manifest.provider, signer]);

  /// Every install in [store], with the key it is kept under.
  Future<List<({String key, mcpb.InstalledBundle bundle})>>
      _installedEntries() async {
    final out = <({String key, mcpb.InstalledBundle bundle})>[];
    for (final key in await store.listInstalled()) {
      final one = await mcpb.McpBundleInstaller.listFrom(_OneInstall(store, key));
      if (one.isNotEmpty) out.add((key: key, bundle: one.single));
    }
    return out;
  }

  Future<void> uninstall(String bundleId) async {
    _logger.info('bundle.uninstall', {'bundleId': bundleId});
    await mcpb.McpBundleInstaller.uninstallFrom(store, bundleId);
  }

  Future<List<InstalledAppBundle>> list() async {
    final installed = await _installedEntries();
    _logger.debug('bundle.list', {'count': installed.length});
    return [
      for (final e in installed)
        InstalledAppBundle(
          id: e.key,
          version: e.bundle.version,
          installedAt: e.bundle.installedAt,
          installPath: e.bundle.installPath,
          signer: e.bundle.signer,
        ),
    ];
  }

  Future<InstalledAppBundle> _run(
    String source,
    Future<InstalledAppBundle> Function() body,
  ) async {
    _logger.debug('bundle.install.start',
        {'source': source, 'destination': installRoot ?? store.runtimeType});
    try {
      final result = await body();
      _logger.info('bundle.install.success', {
        'bundleId': result.id,
        'version': result.version,
        'signer': result.signer,
        'installedAt': result.installedAt.toIso8601String(),
      });
      return result;
    } catch (e, st) {
      _logger.logError('bundle.install.fail', e, st, {'source': source});
      throw _wrap(e);
    }
  }

  BundleInstallException _wrap(Object e) {
    if (e is BundleInstallException) return e;
    final reason = _reasonFor(e);
    final bundleId = _bundleIdFor(e);
    return BundleInstallException(
      reason: reason,
      bundleId: bundleId,
      cause: e,
    );
  }

  BundleInstallReason _reasonFor(Object e) {
    if (e is mcpb.BundleNotFoundException) return BundleInstallReason.notFound;
    if (e is mcpb.BundleFormatException) return BundleInstallReason.format;
    if (e is mcpb.BundleIntegrityException) {
      return BundleInstallReason.integrity;
    }
    if (e is mcpb.BundleSignatureException) {
      return BundleInstallReason.signature;
    }
    if (e is mcpb.BundleCompatibilityException) {
      return BundleInstallReason.compatibility;
    }
    if (e is mcpb.BundleLimitException) return BundleInstallReason.limit;
    if (e is mcpb.BundleAlreadyInstalledException) {
      return BundleInstallReason.alreadyInstalled;
    }
    if (e is mcpb.BundleBusyException) return BundleInstallReason.busy;
    if (e is mcpb.BundleReadException) return BundleInstallReason.fetchError;
    return BundleInstallReason.unknown;
  }

  String? _bundleIdFor(Object e) {
    if (e is mcpb.BundleAlreadyInstalledException) return e.id;
    return null;
  }
}

/// One install of [_store], seen as a store that holds only it — so
/// `listFrom` reads it under the key it is kept under, not its manifest id.
class _OneInstall implements mcpb.BundleInstallStore {
  _OneInstall(this._store, this._key);
  final mcpb.BundleInstallStore _store;
  final String _key;

  @override
  Future<List<String>> listInstalled() async => [_key];

  @override
  Future<mcpb.BundleFileStore?> openInstalled(String id) =>
      _store.openInstalled(_key);

  @override
  String locatorOf(String id) => _store.locatorOf(_key);

  @override
  Future<mcpb.BundleStagingArea> beginInstall(String id) =>
      throw UnsupportedError('read-only view of one install');

  @override
  Future<void> remove(String id) =>
      throw UnsupportedError('read-only view of one install');

  @override
  Future<T> withLock<T>(Future<T> Function() body) => body();
}
