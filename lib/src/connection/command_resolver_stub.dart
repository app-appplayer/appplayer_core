import 'command_resolver.dart';

/// Web: no processes to launch, so a command is never resolved.
CommandResolver createDefaultCommandResolver() =>
    const PassThroughCommandResolver();

/// Launches every command exactly as given.
class PassThroughCommandResolver implements CommandResolver {
  const PassThroughCommandResolver();

  @override
  Future<ResolvedCommand> resolve(String command) async =>
      ResolvedCommand(command);
}
