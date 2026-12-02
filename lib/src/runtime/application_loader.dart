import 'dart:convert';

import 'package:mcp_client/mcp_client.dart' hide Logger;

import '../exceptions.dart';
import '../logging/logger.dart';
import '../model/application_definition.dart';

/// Page-loader closure accepted by `MCPUIRuntime.initialize`.
typedef PageLoader = Future<Map<String, dynamic>> Function(String uri);

/// Finds the client a page read should go through **now**. An open app outlives
/// any one connection: a reconnect replaces the client, so a loader that holds
/// the client it was built with keeps reading through a closed transport.
typedef ClientResolver = Future<Client> Function();

/// Discovers and loads application definitions from an MCP server
/// (MOD-RUNTIME-002, FR-APP-001~003, FR-APP-ONLINE-001~005).
class ApplicationLoader {
  ApplicationLoader({Logger? logger}) : _logger = logger ?? NoopLogger();

  final Logger _logger;

  /// FR-APP-ONLINE-001~005 — Returns a source-kind-labelled
  /// [ApplicationDefinition] that converges with the Local Bundle path
  /// emitted by `BundleApplicationAdapter`.
  Future<ApplicationDefinition> loadOnline(
    Client client, {
    required String serverId,
  }) async {
    final json = await load(client);
    return ApplicationDefinition(
      json: json,
      pageLoader: pageLoaderFor(client),
      sourceKind: ApplicationSourceKind.online,
      appId: serverId,
    );
  }

  /// FR-APP-ONLINE-001~004 — Raw JSON form used internally by
  /// [loadOnline] and by legacy callers.
  /// [resources] lets a caller pass a resource list it has already fetched
  /// (e.g. for MCP Serving bundle-document detection) so the server is listed
  /// only once; when null the list is fetched here.
  Future<Map<String, dynamic>> load(
    Client client, {
    List<Resource>? resources,
  }) async {
    final List<Resource> resolved;
    if (resources != null) {
      resolved = resources;
    } else {
      try {
        resolved = await client.listResources();
      } catch (e, st) {
        throw _wrapLoad('listResources failed', e, st);
      }
    }

    _logger.debug('Resources listed', {'count': resolved.length});

    final appUri = pickAppUri(resolved);
    if (appUri == null) {
      throw ResourceNotFoundException('ui://app is not served');
    }

    _logger.info('Loading application', {'uri': appUri});

    final ReadResourceResult resource;
    try {
      resource = await client.readResource(appUri);
    } catch (e, st) {
      throw _wrapLoad('readResource failed', e, st);
    }

    if (resource.contents.isEmpty) {
      throw DefinitionParseException(appUri);
    }
    final text = resource.contents.first.text;
    if (text == null) {
      throw DefinitionParseException(appUri);
    }

    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map<String, dynamic>) {
        throw DefinitionParseException(appUri);
      }
      return decoded;
    } on DefinitionParseException {
      rethrow;
    } catch (e) {
      throw DefinitionParseException(appUri, cause: e);
    }
  }

  /// Promote a served UI definition to AppPlayer's standard app-execution
  /// structure: a `type:"application"` document with a single route pointing
  /// at [appUri]. A definition that is already an application passes through
  /// unchanged.
  ///
  /// Every app — even a one-page server board — must run as an application so
  /// the runtime mounts the routing pipeline: each route renders through
  /// `MCPPageWidget`, which frames the page in a Scaffold and lifts the page's
  /// own `title` into an AppBar (a bare page rendered directly gets neither).
  /// The application structure is also what makes the dashboard slot and
  /// navigation available. The visible name comes from the page `title` here,
  /// so a board that serves no `ui://app/info` metadata still shows its name —
  /// the app structure carries it, no separate metadata fetch required.
  Map<String, dynamic> wrapAsApplication(
    Map<String, dynamic> definition, {
    required String appUri,
  }) {
    if (definition['type'] == 'application') return definition;
    final title = definition['title'];
    return <String, dynamic>{
      'type': 'application',
      if (title is String && title.isNotEmpty) 'title': title,
      'routes': <String, dynamic>{'/': appUri},
      'initialRoute': '/',
    };
  }

  /// FR-APP-006
  ///
  /// [transform] is applied to every page before it reaches the runtime. The
  /// server-open path passes the served bundle's `bundle://` resolver so a
  /// page loaded later resolves its assets exactly as the entry document did
  /// — mcp_ui_dsl §6.12.7 requires one placement per host, not one per
  /// document, and a page that resolved on the first frame and not on the
  /// second would be the worst version of that.
  PageLoader pageLoaderFor(
    Client client, {
    Map<String, dynamic> Function(Map<String, dynamic>)? transform,
  }) =>
      resolvingPageLoader(() async => client, transform: transform);

  /// Page loader that asks [resolve] for the client on every read.
  ///
  /// A read that fails is tried once more **only if the connection changed
  /// underneath it** — the resolver hands back a different client (the old
  /// transport dropped and a reconnect replaced it). A failure on a connection
  /// that is still the same one is the server's answer and is not masked.
  PageLoader resolvingPageLoader(
    ClientResolver resolve, {
    Map<String, dynamic> Function(Map<String, dynamic>)? transform,
  }) {
    return (String uri) async {
      _logger.debug('Loading page', {'uri': uri});
      final first = await resolve();
      try {
        return await _readPage(first, uri, transform);
      } catch (_) {
        final current = await resolve();
        if (identical(current, first)) rethrow;
        _logger.info('Page read retried on the reconnected client', {'uri': uri});
        return _readPage(current, uri, transform);
      }
    };
  }

  Future<Map<String, dynamic>> _readPage(
    Client client,
    String uri,
    Map<String, dynamic> Function(Map<String, dynamic>)? transform,
  ) async {
    final page = await client.readResource(uri);
    if (page.contents.isEmpty) return <String, dynamic>{};
    // Text contents always carry text; an empty one is an empty page.
    final text = page.contents.first.text;
    final decoded = jsonDecode(text == null || text.isEmpty ? '{}' : text);
    final map = decoded is Map<String, dynamic> ? decoded : <String, dynamic>{};
    return transform == null ? map : transform(map);
  }

  /// Page loader that serves [cache] entries from memory and falls back to the
  /// live [client] for any other uri.
  ///
  /// The server-open path already reads the entry page (`ui://app`) once to
  /// detect its type before promoting it to an application ([wrapAsApplication]).
  /// Routing that page through the client again — a second read over a possibly
  /// dead link — is what surfaced "Failed to load page / Client is not
  /// initialized" on a screen with no way out. Feeding the already-parsed
  /// content back through the cache means the app's first frame renders from
  /// memory, so its AppBar (and its close/exit affordance) is always present,
  /// even if the connection dropped right after the initial load.
  PageLoader cachingPageLoaderFor(
    Client client,
    Map<String, Map<String, dynamic>> cache, {
    Map<String, dynamic> Function(Map<String, dynamic>)? transform,
  }) =>
      cachingResolvingPageLoader(() async => client, cache, transform: transform);

  /// [cachingPageLoaderFor] whose live reads go through [resolvingPageLoader].
  PageLoader cachingResolvingPageLoader(
    ClientResolver resolve,
    Map<String, Map<String, dynamic>> cache, {
    Map<String, dynamic> Function(Map<String, dynamic>)? transform,
  }) {
    final base = resolvingPageLoader(resolve, transform: transform);
    return (String uri) async {
      final cached = cache[uri];
      if (cached != null) {
        _logger.debug('Loading page from cache', {'uri': uri});
        // The cache holds the entry page as it came off the wire, so it needs
        // the same transform the live path gets.
        return transform == null ? cached : transform(cached);
      }
      return base(uri);
    };
  }

  /// FR-APP-ONLINE-001~003 — the entry resource is `ui://app` (mcp_ui_dsl
  /// §6.2, §6.3), or null when the server does not list it. No other
  /// resource is taken for the entry by its uri or name: a server lists data
  /// resources next to its pages, and reading one of those as the
  /// application yields a page with no content.
  ///
  /// Public so the server-open path can resolve the route target when
  /// promoting a bare page to a single-route application (see
  /// [wrapAsApplication]).
  String? pickAppUri(List<Resource> resources) {
    for (final r in resources) {
      if (r.uri == 'ui://app') return r.uri;
    }
    return null;
  }

  LoadException _wrapLoad(String message, Object cause, StackTrace st) {
    _logger.logError(message, cause, st);
    return _GenericLoadException(message, cause);
  }
}

class _GenericLoadException extends LoadException {
  _GenericLoadException(super.message, Object cause) : super(cause: cause);
}
