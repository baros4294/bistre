import 'dart:io';

import 'package:bistre_guard/git_hooks.dart';
import 'package:test/test.dart';

const String _zeroSha = '0000000000000000000000000000000000000000';

String _git(Directory repo, List<String> args) {
  final res = Process.runSync(
    'git',
    args,
    workingDirectory: repo.path,
    environment: const <String, String>{
      'GIT_AUTHOR_NAME': 'Test User',
      'GIT_AUTHOR_EMAIL': 'test@example.com',
      'GIT_COMMITTER_NAME': 'Test User',
      'GIT_COMMITTER_EMAIL': 'test@example.com',
    },
  );
  if (res.exitCode != 0) {
    fail(
      'git ${args.join(' ')} failed (${res.exitCode}): ${res.stdout}${res.stderr}',
    );
  }
  return (res.stdout as String).trim();
}

String _commitFile(
  Directory repo,
  String relPath,
  String content,
  String message,
) {
  File('${repo.path}/$relPath')
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(content);
  _git(repo, <String>['add', relPath]);
  _git(repo, <String>['commit', '-m', message]);
  return _git(repo, <String>['rev-parse', 'HEAD']);
}

Directory _initRepo({bool withRemoteRef = true}) {
  final repo = Directory.systemTemp.createTempSync('bistre_git_hooks_test_');
  addTearDown(() => repo.deleteSync(recursive: true));
  _git(repo, <String>['init', '-b', 'main']);
  _git(repo, <String>['config', 'commit.gpgsign', 'false']);
  _commitFile(repo, 'README.md', '# repo\n', 'initial readme');
  final baseSha = _commitFile(
    repo,
    'crates/core/src/lib.rs',
    'pub fn base() {}\n',
    'initial crate',
  );
  if (withRemoteRef) {
    _git(repo, <String>['update-ref', 'refs/remotes/origin/main', baseSha]);
  }
  return repo;
}

void main() {
  test('new multi-commit branch detects earlier crates/ edit when tip touches docs', () {
    final repo = _initRepo();
    _git(repo, <String>['checkout', '-b', 'feature/earlier-crate-edit']);
    _commitFile(
      repo,
      'crates/core/src/lib.rs',
      'pub fn updated() {}\n',
      'edit crate',
    );
    final tipSha = _commitFile(
      repo,
      'docs/notes.md',
      'follow-up note\n',
      'edit docs',
    );

    final touched = pushRangeTouchesCrates(repo, <String>[
      'refs/heads/feature/earlier-crate-edit $tipSha refs/heads/feature/earlier-crate-edit $_zeroSha',
    ]);
    expect(touched, isTrue);
  });

  test('new multi-commit branch without crates/ edits returns false despite base crate files', () {
    final repo = _initRepo();
    _git(repo, <String>['checkout', '-b', 'feature/docs-only']);
    _commitFile(repo, 'docs/a.md', 'a\n', 'add doc a');
    final tipSha = _commitFile(repo, 'docs/b.md', 'b\n', 'add doc b');

    final touched = pushRangeTouchesCrates(repo, <String>[
      'refs/heads/feature/docs-only $tipSha refs/heads/feature/docs-only $_zeroSha',
    ]);
    expect(touched, isFalse);
  });

  test('existing-branch push range detects crates/ edits and skips non-crate ranges', () {
    final repo = _initRepo();
    final remoteSha = _git(repo, <String>['rev-parse', 'HEAD']);
    final docTipSha = _commitFile(repo, 'docs/c.md', 'c\n', 'doc commit');

    expect(
      pushRangeTouchesCrates(repo, <String>[
        'refs/heads/main $docTipSha refs/heads/main $remoteSha',
      ]),
      isFalse,
    );

    final crateTipSha = _commitFile(
      repo,
      'crates/core/src/lib.rs',
      'pub fn changed() {}\n',
      'crate commit',
    );
    expect(
      pushRangeTouchesCrates(repo, <String>[
        'refs/heads/main $crateTipSha refs/heads/main $remoteSha',
      ]),
      isTrue,
    );
  });

  test('branch deletion ref line returns false', () {
    final repo = _initRepo();
    final remoteSha = _git(repo, <String>['rev-parse', 'HEAD']);

    final touched = pushRangeTouchesCrates(repo, <String>[
      '(delete) $_zeroSha refs/heads/obsolete $remoteSha',
    ]);
    expect(touched, isFalse);
  });

  test('new branch detects crates/ edit introduced via merge commit', () {
    final repo = _initRepo();
    _git(repo, <String>['checkout', '-b', 'feature/side']);
    _commitFile(
      repo,
      'crates/core/src/lib.rs',
      'pub fn from_side() {}\n',
      'side crate edit',
    );
    _git(repo, <String>['checkout', 'main']);
    _git(repo, <String>['checkout', '-b', 'feature/merged']);
    _commitFile(repo, 'docs/merge.md', 'before merge\n', 'doc before merge');
    _git(repo, <String>[
      'merge',
      '--no-ff',
      'feature/side',
      '-m',
      'merge side',
    ]);
    final tipSha = _git(repo, <String>['rev-parse', 'HEAD']);

    final touched = pushRangeTouchesCrates(repo, <String>[
      'refs/heads/feature/merged $tipSha refs/heads/feature/merged $_zeroSha',
    ]);
    expect(touched, isTrue);
  });

  test('new branch without remote-tracking refs walks history and fails closed', () {
    final repo = _initRepo(withRemoteRef: false);
    _git(repo, <String>['checkout', '-b', 'feature/no-remotes']);
    final tipSha = _commitFile(repo, 'docs/only.md', 'doc\n', 'doc only');

    final touched = pushRangeTouchesCrates(repo, <String>[
      'refs/heads/feature/no-remotes $tipSha refs/heads/feature/no-remotes $_zeroSha',
    ]);
    expect(touched, isTrue);
  });

  test('git command failure fails closed by returning true', () {
    final repo = _initRepo();
    const missingSha = '1111111111111111111111111111111111111111';

    expect(
      pushRangeTouchesCrates(repo, <String>[
        'refs/heads/missing $missingSha refs/heads/missing $_zeroSha',
      ]),
      isTrue,
    );

    final nonGitDir = Directory.systemTemp.createTempSync('bistre_non_git_');
    addTearDown(() => nonGitDir.deleteSync(recursive: true));
    expect(
      pushRangeTouchesCrates(nonGitDir, <String>[
        'refs/heads/main $missingSha refs/heads/main $_zeroSha',
      ]),
      isTrue,
    );
  });

  test(
    'realFfiRoundtripEnvironment injects test passphrase on Linux when unset',
    () {
      expect(
        realFfiRoundtripEnvironment(
          isLinux: true,
          baseEnvironment: const <String, String>{},
        ),
        equals(const <String, String>{
          'BISTRE_VAULT_PASSPHRASE': 'ci-test-only-vault-passphrase',
        }),
      );
    },
  );

  test(
    'realFfiRoundtripEnvironment injects test passphrase on Linux when empty',
    () {
      expect(
        realFfiRoundtripEnvironment(
          isLinux: true,
          baseEnvironment: const <String, String>{
            'BISTRE_VAULT_PASSPHRASE': '',
          },
        ),
        equals(const <String, String>{
          'BISTRE_VAULT_PASSPHRASE': 'ci-test-only-vault-passphrase',
        }),
      );
    },
  );

  test('realFfiRoundtripEnvironment preserves preset passphrase on Linux', () {
    expect(
      realFfiRoundtripEnvironment(
        isLinux: true,
        baseEnvironment: const <String, String>{
          'BISTRE_VAULT_PASSPHRASE': 'custom-caller-passphrase',
        },
      ),
      isNull,
    );
  });

  test('realFfiRoundtripEnvironment returns null on non-Linux hosts', () {
    expect(
      realFfiRoundtripEnvironment(
        isLinux: false,
        baseEnvironment: const <String, String>{},
      ),
      isNull,
    );
    expect(
      realFfiRoundtripEnvironment(
        isLinux: false,
        baseEnvironment: const <String, String>{'BISTRE_VAULT_PASSPHRASE': ''},
      ),
      isNull,
    );
  });

  test('collectPushChangedFiles lists changed files and fails closed on invalid ref', () {
    final repo = _initRepo();
    final remoteSha = _git(repo, <String>['rev-parse', 'HEAD']);
    final tipSha = _commitFile(
      repo,
      'crates/bistre-daemon/src/main.rs',
      'fn main() {}\n',
      'daemon edit',
    );

    final files = collectPushChangedFiles(repo, <String>[
      'refs/heads/main $tipSha refs/heads/main $remoteSha',
    ]);
    expect(files, equals(<String>['crates/bistre-daemon/src/main.rs']));

    const missingSha = '1111111111111111111111111111111111111111';
    expect(
      collectPushChangedFiles(repo, <String>[
        'refs/heads/main $missingSha refs/heads/main $_zeroSha',
      ]),
      isNull,
    );
  });

  test('planPrePushScope narrows crates and apps and gates FFI roundtrip', () {
    final docsScope = planPrePushScope(const <String>['docs/notes.md']);
    expect(docsScope.runRust, isFalse);
    expect(docsScope.runFlutter, isFalse);
    expect(docsScope.runTools, isFalse);
    expect(docsScope.runFfiRoundtrip, isFalse);

    final dartScope = planPrePushScope(const <String>[
      'apps/bistre_app/lib/features/chat/chat_view.dart',
    ]);
    expect(dartScope.runRust, isFalse);
    expect(dartScope.runFlutter, isTrue);
    expect(dartScope.runFfiRoundtrip, isFalse);

    final daemonScope = planPrePushScope(const <String>[
      'crates/bistre-daemon/src/main.rs',
    ]);
    expect(daemonScope.runRust, isTrue);
    expect(daemonScope.rustPackages, equals(<String>['bistre-daemon']));
    expect(daemonScope.runFlutter, isFalse);
    expect(daemonScope.runFfiRoundtrip, isFalse);

    final bridgeScope = planPrePushScope(const <String>[
      'apps/bistre_app/lib/bridge/api.dart',
    ]);
    expect(bridgeScope.runRust, isTrue);
    expect(bridgeScope.rustPackages, equals(<String>['bistre-ffi']));
    expect(bridgeScope.runFlutter, isTrue);
    expect(bridgeScope.runFfiRoundtrip, isTrue);

    final ffiScope = planPrePushScope(const <String>[
      'crates/bistre-ffi/src/lib.rs',
    ]);
    expect(ffiScope.runRust, isTrue);
    expect(ffiScope.rustPackages, equals(<String>['bistre-ffi']));
    expect(ffiScope.runFfiRoundtrip, isTrue);

    final fallbackScope = planPrePushScope(null);
    expect(fallbackScope.runRust, isTrue);
    expect(fallbackScope.rustPackages, isNull);
    expect(fallbackScope.runFlutter, isTrue);
    expect(fallbackScope.runTools, isTrue);
    expect(fallbackScope.runFfiRoundtrip, isTrue);
  });
}
