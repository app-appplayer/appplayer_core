import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'command_resolver.dart';

CommandResolver createDefaultCommandResolver() => LoginShellCommandResolver();

/// Runs the login shell and returns its stdout, or null when it could not be
/// run or did not finish within [timeout].
typedef ShellRunner = Future<String?> Function(
  String shell,
  List<String> arguments,
  Duration timeout,
);

/// Whether [path] is a regular file with an execute bit set.
typedef ExecutableCheck = bool Function(String path);

/// macOS · Linux: a bare command the app's PATH cannot find is looked up in
/// the login shell's PATH (FR-CONN-013). Other platforms launch as given.
class LoginShellCommandResolver implements CommandResolver {
  LoginShellCommandResolver({
    bool? desktopUnix,
    Map<String, String>? environment,
    ShellRunner? runShell,
    ExecutableCheck? isExecutable,
    bool Function(String path)? fileExists,
    this.timeout = const Duration(seconds: 3),
    String? fallbackShell,
  })  : _desktopUnix = desktopUnix ?? (Platform.isMacOS || Platform.isLinux),
        _environment = environment ?? Platform.environment,
        _runShell = runShell ?? _runLoginShell,
        _isExecutable = isExecutable ?? _isExecutableFile,
        _fileExists = fileExists ?? ((p) => File(p).existsSync()),
        _fallbackShell =
            fallbackShell ?? (Platform.isMacOS ? '/bin/zsh' : '/bin/sh');

  /// How long the login shell may take before the lookup gives up.
  final Duration timeout;

  final bool _desktopUnix;
  final Map<String, String> _environment;
  final ShellRunner _runShell;
  final ExecutableCheck _isExecutable;
  final bool Function(String path) _fileExists;
  final String _fallbackShell;

  /// The login shell's PATH, asked once per resolver (null = not available).
  Future<String?>? _loginPath;

  static const _begin = '__APPPLAYER_LOGIN_PATH_BEGIN__';
  static const _end = '__APPPLAYER_LOGIN_PATH_END__';

  @override
  Future<ResolvedCommand> resolve(String command) async {
    final asGiven = ResolvedCommand(command);
    if (!_desktopUnix) return asGiven;
    if (command.isEmpty || command.contains('/')) return asGiven;
    if (_findIn(_environment['PATH'], command) != null) return asGiven;

    final loginPath = await (_loginPath ??= _askLoginShell());
    if (loginPath == null) return asGiven;
    final found = _findIn(loginPath, command);
    if (found == null) return asGiven;
    return ResolvedCommand(found, path: loginPath);
  }

  String? _findIn(String? path, String command) {
    if (path == null || path.isEmpty) return null;
    for (final dir in path.split(':')) {
      if (dir.isEmpty) continue;
      final candidate = dir.endsWith('/') ? '$dir$command' : '$dir/$command';
      if (_isExecutable(candidate)) return candidate;
    }
    return null;
  }

  Future<String?> _askLoginShell() async {
    final fromEnv = _environment['SHELL'];
    final shell = (fromEnv != null &&
            fromEnv.startsWith('/') &&
            _fileExists(fromEnv))
        ? fromEnv
        : _fallbackShell;
    if (!_fileExists(shell)) return null;
    final String? out;
    try {
      out = await _runShell(
        shell,
        ['-l', '-i', '-c', 'echo $_begin; /usr/bin/printenv PATH; echo $_end'],
        timeout,
      );
    } catch (_) {
      return null;
    }
    return parseLoginPath(out);
  }

  /// The PATH line between the markers; anything the shell's startup files
  /// print around it is ignored.
  static String? parseLoginPath(String? out) {
    if (out == null) return null;
    final start = out.indexOf(_begin);
    if (start < 0) return null;
    final end = out.indexOf(_end, start + _begin.length);
    if (end < 0) return null;
    final value = out.substring(start + _begin.length, end).trim();
    return value.isEmpty ? null : value;
  }
}

bool _isExecutableFile(String path) {
  try {
    final stat = File(path).statSync();
    return stat.type == FileSystemEntityType.file && (stat.mode & 0x49) != 0;
  } catch (_) {
    return false;
  }
}

Future<String?> _runLoginShell(
  String shell,
  List<String> arguments,
  Duration timeout,
) async {
  final process = await Process.start(shell, arguments);
  unawaited(process.stdin.close());
  final out = StringBuffer();
  final stdoutDone = process.stdout
      .transform(const Utf8Decoder(allowMalformed: true))
      .listen(out.write)
      .asFuture<void>();
  // Startup files may write to stderr; it is drained and discarded.
  unawaited(process.stderr.drain<void>());
  try {
    await process.exitCode.timeout(timeout);
    await stdoutDone.timeout(const Duration(milliseconds: 500));
  } on TimeoutException {
    process.kill(ProcessSignal.sigkill);
    return null;
  }
  return out.toString();
}
