/// Finding a stdio server's command the way the person's terminal would
/// (MOD-CONN-004, FR-CONN-013).
///
/// An app started from the Dock, Finder or a desktop launcher receives the
/// system's default PATH, not the one the person's shell builds — so a bare
/// `dart` that works from a terminal is "not found" from the Dock. On macOS and
/// Linux a bare name the app's own PATH cannot find is looked up in the login
/// shell's PATH; everything else is launched exactly as given.
library;

import 'package:mcp_client/mcp_client.dart';

import 'command_resolver_stub.dart'
    if (dart.library.io) 'command_resolver_io.dart' as impl;

/// What to launch.
class ResolvedCommand {
  const ResolvedCommand(this.command, {this.path});

  /// The command to run: the full path when it was found through the login
  /// shell, otherwise the command as given.
  final String command;

  /// The login shell's PATH when [command] was found through it, so the
  /// child sees the same tools; null keeps the app's own environment.
  final String? path;
}

/// Decides what a stdio `command` launches.
abstract class CommandResolver {
  Future<ResolvedCommand> resolve(String command);
}

/// The platform default: the login-shell lookup on io, pass-through on web.
CommandResolver createDefaultCommandResolver() =>
    impl.createDefaultCommandResolver();

/// Returns [transport] with its command resolved by [resolver] when it is a
/// stdio transport; any other transport is returned unchanged.
Future<TransportConfig> applyCommandResolver(
  TransportConfig transport,
  CommandResolver resolver,
) async {
  if (transport is! StdioTransportConfig) return transport;
  final resolved = await resolver.resolve(transport.command);
  final path = resolved.path;
  if (resolved.command == transport.command && path == null) return transport;
  return TransportConfig.stdio(
    command: resolved.command,
    arguments: transport.arguments,
    workingDirectory: transport.workingDirectory,
    environment: path == null
        ? transport.environment
        : <String, String>{...?transport.environment, 'PATH': path},
  );
}
