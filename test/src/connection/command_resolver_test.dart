@TestOn('vm')
library;

import 'dart:io';

import 'package:appplayer_core/src/connection/command_resolver.dart';
import 'package:appplayer_core/src/connection/command_resolver_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_client/mcp_client.dart';

const _loginPath = '/Users/p/sdk/flutter/bin:/opt/homebrew/bin:/usr/bin:/bin';

String _shellOut(String path, {String before = '', String after = ''}) =>
    '${before}__APPPLAYER_LOGIN_PATH_BEGIN__\n$path\n'
    '__APPPLAYER_LOGIN_PATH_END__\n${after}';

LoginShellCommandResolver _resolver({
  bool desktopUnix = true,
  String appPath = '/usr/bin:/bin:/usr/sbin:/sbin',
  Set<String> executables = const {'/Users/p/sdk/flutter/bin/dart', '/usr/bin/env'},
  Future<String?> Function()? shell,
  String? shellEnv = '/bin/zsh',
  Set<String> files = const {'/bin/zsh', '/bin/sh'},
  void Function()? onShell,
}) {
  return LoginShellCommandResolver(
    desktopUnix: desktopUnix,
    environment: {
      'PATH': appPath,
      if (shellEnv != null) 'SHELL': shellEnv,
    },
    isExecutable: executables.contains,
    fileExists: files.contains,
    runShell: (s, args, timeout) async {
      onShell?.call();
      if (shell == null) return _shellOut(_loginPath);
      return await shell();
    },
  );
}

void main() {
  group('LoginShellCommandResolver (FR-CONN-013)', () {
    test('a bare name missing from the app PATH is found in the login PATH',
        () async {
      final r = await _resolver().resolve('dart');
      expect(r.command, '/Users/p/sdk/flutter/bin/dart');
      expect(r.path, _loginPath);
    });

    test('a full path is launched as given, without asking the shell',
        () async {
      var asked = 0;
      final r = await _resolver(onShell: () => asked++)
          .resolve('/Users/p/sdk/flutter/bin/dart');
      expect(r.command, '/Users/p/sdk/flutter/bin/dart');
      expect(r.path, isNull);
      expect(asked, 0);
    });

    test('a relative path is launched as given', () async {
      final r = await _resolver().resolve('./bin/server');
      expect(r.command, './bin/server');
      expect(r.path, isNull);
    });

    test('a name the app PATH already finds is launched as given', () async {
      var asked = 0;
      final r = await _resolver(onShell: () => asked++).resolve('env');
      expect(r.command, 'env');
      expect(r.path, isNull);
      expect(asked, 0);
    });

    test('a name found nowhere is launched as given (the launch error stays)',
        () async {
      final r = await _resolver().resolve('no-such-tool');
      expect(r.command, 'no-such-tool');
      expect(r.path, isNull);
    });

    test('a shell that fails or times out leaves the command as given',
        () async {
      final r = await _resolver(shell: () async => null).resolve('dart');
      expect(r.command, 'dart');
      expect(r.path, isNull);
      final thrown =
          await _resolver(shell: () async => throw const OSError('no'))
              .resolve('dart');
      expect(thrown.command, 'dart');
    });

    test('output the startup files print around the markers is ignored',
        () async {
      final r = await _resolver(
        shell: () async => _shellOut(_loginPath,
            before: 'Welcome back!\nnvm: using node 20\n', after: 'bye\n'),
      ).resolve('dart');
      expect(r.command, '/Users/p/sdk/flutter/bin/dart');
      expect(r.path, _loginPath);
    });

    test('output without both markers counts as no login PATH', () {
      expect(LoginShellCommandResolver.parseLoginPath('PATH=/x'), isNull);
      expect(
          LoginShellCommandResolver.parseLoginPath(
              '__APPPLAYER_LOGIN_PATH_BEGIN__\n/x\n'),
          isNull);
      expect(LoginShellCommandResolver.parseLoginPath(null), isNull);
    });

    test('the login shell is asked once per resolver', () async {
      var asked = 0;
      final resolver = _resolver(onShell: () => asked++);
      await resolver.resolve('dart');
      await resolver.resolve('dart');
      await resolver.resolve('no-such-tool');
      expect(asked, 1);
    });

    test('Windows, mobile and other non-desktop-Unix hosts launch as given',
        () async {
      var asked = 0;
      final r = await _resolver(desktopUnix: false, onShell: () => asked++)
          .resolve('dart');
      expect(r.command, 'dart');
      expect(r.path, isNull);
      expect(asked, 0);
    });

    test('a SHELL that is not an existing absolute path falls back', () async {
      String? used;
      final resolver = LoginShellCommandResolver(
        desktopUnix: true,
        environment: const {'PATH': '/usr/bin', 'SHELL': 'zsh'},
        isExecutable: (p) => p == '/Users/p/sdk/flutter/bin/dart',
        fileExists: (p) => p == '/bin/zsh',
        fallbackShell: '/bin/zsh',
        runShell: (s, a, t) async {
          used = s;
          return _shellOut(_loginPath);
        },
      );
      await resolver.resolve('dart');
      expect(used, '/bin/zsh');
    });

    test('no usable shell at all leaves the command as given', () async {
      final r = await _resolver(shellEnv: null, files: const {}).resolve('dart');
      expect(r.command, 'dart');
    });
  });

  group('applyCommandResolver', () {
    test('sets the resolved command and the login PATH on a stdio transport',
        () async {
      final t = await applyCommandResolver(
        const TransportConfig.stdio(
          command: 'dart',
          arguments: ['run', '/srv/bin/server.dart'],
          workingDirectory: '/srv',
          environment: {'MODE': 'x'},
        ),
        _resolver(),
      ) as StdioTransportConfig;
      expect(t.command, '/Users/p/sdk/flutter/bin/dart');
      expect(t.arguments, ['run', '/srv/bin/server.dart']);
      expect(t.workingDirectory, '/srv');
      expect(t.environment, {'MODE': 'x', 'PATH': _loginPath});
    });

    test('returns the same transport when nothing was resolved', () async {
      const given = TransportConfig.stdio(command: '/usr/bin/env');
      expect(identical(await applyCommandResolver(given, _resolver()), given),
          isTrue);
    });

    test('leaves non-stdio transports alone', () async {
      const given = TransportConfig.streamableHttp(baseUrl: 'http://h/mcp');
      expect(identical(await applyCommandResolver(given, _resolver()), given),
          isTrue);
    });
  });

  group('the real login shell (this machine)', () {
    final unix = Platform.isMacOS || Platform.isLinux;
    test('finds a command only the login shell PATH has, within the limit',
        () async {
      final resolver = LoginShellCommandResolver(
        environment: const {'PATH': '/usr/bin:/bin:/usr/sbin:/sbin'},
      );
      final sw = Stopwatch()..start();
      final r = await resolver.resolve('sh');
      expect(r.command, 'sh', reason: '/bin/sh is on the app PATH already');
      final viaShell = await resolver.resolve('appplayer-no-such-command');
      expect(viaShell.command, 'appplayer-no-such-command');
      expect(sw.elapsed, lessThan(const Duration(seconds: 4)));
    }, skip: unix ? false : 'desktop Unix only');
  });
}
