import 'dart:convert';
import 'dart:io';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/features/chat/composer/folio_composer.dart';
import 'package:bistre_app/features/settings/agent/memory_skills_settings_view.dart';
import 'package:bistre_app/features/shell/controller/folio_controller.dart';
import 'package:bistre_app/l10n/l10n_keys.g.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/ota_fixtures.dart';
import '../support/settings_fixtures.dart';
import '../support/shell_harness.dart';
import '../support/test_helpers.dart';

Directory _makeGitDir(String prefix, String branch, String fileName) {
  final dir = Directory.systemTemp.createTempSync(prefix);
  Directory('${dir.path}/.git').createSync();
  File('${dir.path}/.git/HEAD').writeAsStringSync('ref: refs/heads/$branch\n');
  File('${dir.path}/$fileName').writeAsStringSync('ok');
  return dir;
}

RecordingStubGateway _wiredWorkspaceGateway(Map<String, String> labels) {
  final gw = RecordingStubGateway(seedConnectedOpenAi: true);
  gw.seedThread(title: 'Workspace Sync', updatedAtMs: 1000);
  gw.on<EngineWorkspaceHooksStatus?>('workspaceHooksStatus', (call) {
    final root = (call.arg(0) as String?)?.trim() ?? '';
    final tag = labels[root];
    if (tag == null) return null;
    return EngineWorkspaceHooksStatus(
      hooks: const <EngineWorkspaceHook>[],
      digest: 'digest-$tag',
      approved: false,
    );
  });
  gw.on<List<EngineSkillIndex>>('discoverSkills', (call) {
    final root = (gw.kvMeta['agent.workspace_root'] ?? '').trim();
    final tag = labels[root];
    if (tag == null) return const <EngineSkillIndex>[];
    return <EngineSkillIndex>[
      EngineSkillIndex(
        name: 'skill-$tag',
        description: 'Skill for $tag',
        path: '$root/SKILL.md',
      ),
    ];
  });
  return gw;
}

Future<void> _drainBranch(
  WidgetTester t,
  FolioController ctrl,
  String expected,
) async {
  for (
    var i = 0;
    i < 100 && ctrl.threadWorkspaceController.activeGitBranch != expected;
    i++
  ) {
    await t.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await t.pump();
  }
  await t.pumpAndSettle();
}

void registerWorkspacePickerCases() {
  test('addAndActivateWorkspaceFolder and setActiveWorkspaceFolder sync root, entries, git, hooks, and skills', () async {
    final dirA = _makeGitDir('bistre_ws_a_', 'alpha', 'a.txt');
    final dirB = _makeGitDir('bistre_ws_b_', 'beta', 'b.txt');
    addTearDown(() {
      dirA.deleteSync(recursive: true);
      dirB.deleteSync(recursive: true);
    });
    final gw = _wiredWorkspaceGateway({dirA.path: 'a', dirB.path: 'b'});
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(ctrl.dispose);
    await ctrl.lifecycleController.bootstrap('/tmp/bistre_ws_sync');

    await ctrl.threadWorkspaceController.addAndActivateWorkspaceFolder(
      dirA.path,
    );
    await ctrl.threadWorkspaceController.loadWorkspaceEntries();
    expect(ctrl.threadWorkspaceController.workspaceFolders, <String>[
      dirA.path,
    ]);
    expect(ctrl.workspaceRootPath, dirA.path);
    expect(ctrl.threadWorkspaceController.activeGitBranch, 'alpha');
    expect(ctrl.threadWorkspaceController.workspaceHooks?.digest, 'digest-a');
    expect(ctrl.memoryCronController.discoveredSkills.single.name, 'skill-a');
    expect(
      ctrl.threadWorkspaceController.workspaceEntries.map((e) => e.$1),
      contains('a.txt'),
    );

    await ctrl.threadWorkspaceController.addAndActivateWorkspaceFolder(
      dirB.path,
    );
    expect(ctrl.threadWorkspaceController.workspaceFolders, <String>[
      dirA.path,
      dirB.path,
    ]);
    expect(ctrl.workspaceRootPath, dirB.path);
    expect(ctrl.threadWorkspaceController.workspaceEntries, isEmpty);
    expect(ctrl.threadWorkspaceController.activeGitBranch, 'beta');
    expect(ctrl.threadWorkspaceController.workspaceHooks?.digest, 'digest-b');
    expect(ctrl.memoryCronController.discoveredSkills.single.name, 'skill-b');
    expect(gw.kvMeta['agent.workspace_root'], dirB.path);
    expect(jsonDecode(gw.kvMeta['agent.workspace_folders']!), <String>[
      dirA.path,
      dirB.path,
    ]);

    await ctrl.threadWorkspaceController.setActiveWorkspaceFolder(dirA.path);
    expect(ctrl.workspaceRootPath, dirA.path);
    expect(ctrl.threadWorkspaceController.activeGitBranch, 'alpha');
    expect(ctrl.threadWorkspaceController.workspaceHooks?.digest, 'digest-a');
    expect(ctrl.memoryCronController.discoveredSkills.single.name, 'skill-a');
  });

  test('removeWorkspaceFolder preserves active root when removing inactive folder and promotes fallback when removing active', () async {
    final dirA = _makeGitDir('bistre_ws_rm_a_', 'alpha', 'a.txt');
    final dirB = _makeGitDir('bistre_ws_rm_b_', 'beta', 'b.txt');
    addTearDown(() {
      dirA.deleteSync(recursive: true);
      dirB.deleteSync(recursive: true);
    });
    final gw = _wiredWorkspaceGateway({dirA.path: 'a', dirB.path: 'b'});
    final ctrl = FolioController(gateway: gw, defaultThreadTitle: 'New chat');
    addTearDown(ctrl.dispose);
    await ctrl.lifecycleController.bootstrap('/tmp/bistre_ws_rm');

    await ctrl.threadWorkspaceController.addAndActivateWorkspaceFolder(
      dirA.path,
    );
    await ctrl.threadWorkspaceController.addAndActivateWorkspaceFolder(
      dirB.path,
    );
    await ctrl.threadWorkspaceController.removeWorkspaceFolder(dirA.path);
    expect(ctrl.threadWorkspaceController.workspaceFolders, <String>[
      dirB.path,
    ]);
    expect(ctrl.workspaceRootPath, dirB.path);
    expect(ctrl.threadWorkspaceController.activeGitBranch, 'beta');

    await ctrl.threadWorkspaceController.addAndActivateWorkspaceFolder(
      dirA.path,
    );
    await ctrl.threadWorkspaceController.removeWorkspaceFolder(dirA.path);
    expect(ctrl.threadWorkspaceController.workspaceFolders, <String>[
      dirB.path,
    ]);
    expect(ctrl.workspaceRootPath, dirB.path);
    expect(ctrl.threadWorkspaceController.activeGitBranch, 'beta');
    expect(ctrl.threadWorkspaceController.workspaceHooks?.digest, 'digest-b');
    expect(ctrl.memoryCronController.discoveredSkills.single.name, 'skill-b');

    await ctrl.threadWorkspaceController.removeWorkspaceFolder(dirB.path);
    expect(ctrl.threadWorkspaceController.workspaceFolders, isEmpty);
    expect(ctrl.workspaceRootPath, isEmpty);
    expect(ctrl.threadWorkspaceController.activeGitBranch, isEmpty);
    expect(ctrl.threadWorkspaceController.workspaceHooks, isNull);
    expect(ctrl.memoryCronController.discoveredSkills, isEmpty);
  });

  testWidgets(
    'Skills, composer, and Agent Workspace pickers synchronize active workspace folder',
    (t) async {
      final dirA = _makeGitDir('bistre_ui_a_', 'alpha', 'a.txt');
      final dirB = _makeGitDir('bistre_ui_b_', 'beta', 'b.txt');
      final dirC = _makeGitDir('bistre_ui_c_', 'gamma', 'c.txt');
      addTearDown(() {
        dirA.deleteSync(recursive: true);
        dirB.deleteSync(recursive: true);
        dirC.deleteSync(recursive: true);
      });
      String? nextPick = dirA.path;
      mockHostChannel(
        t,
        (c) => c.method == 'pickLocalFolder' ? nextPick : null,
      );
      final gw = _wiredWorkspaceGateway({
        dirA.path: 'a',
        dirB.path: 'b',
        dirC.path: 'c',
      });
      await withShell(t, gw: gw, (s) async {
        final ctrl = s.controller;
        await openSettingsTab(t, ctrl, SettingsTab.agent, sectionKey: 'skills');
        final skillsPick = find.descendant(
          of: find.byType(MemorySkillsSettingsView),
          matching: find.widgetWithText(
            EngravedButton,
            s.t(L10nKey.settingsAgentChooseFolder),
          ),
        );
        await tapScrolled(t, skillsPick);
        await _drainBranch(t, ctrl, 'alpha');
        expect(ctrl.threadWorkspaceController.workspaceFolders, <String>[
          dirA.path,
        ]);
        expect(ctrl.workspaceRootPath, dirA.path);
        expect(ctrl.threadWorkspaceController.activeGitBranch, 'alpha');
        expect(
          ctrl.threadWorkspaceController.workspaceHooks?.digest,
          'digest-a',
        );
        expect(
          ctrl.memoryCronController.discoveredSkills.single.name,
          'skill-a',
        );

        ctrl.closeSettings();
        await t.pumpAndSettle();
        nextPick = dirB.path;
        final composerBtn = find.descendant(
          of: find.byType(FolioComposer),
          matching: find.byWidgetPredicate(
            (w) => w is BistreIconButton && w.icon == BistreUiIcon.folder,
          ),
        );
        await t.tap(composerBtn);
        await _drainBranch(t, ctrl, 'beta');
        expect(ctrl.threadWorkspaceController.workspaceFolders, <String>[
          dirA.path,
          dirB.path,
        ]);
        expect(ctrl.workspaceRootPath, dirB.path);
        expect(ctrl.threadWorkspaceController.activeGitBranch, 'beta');
        expect(
          ctrl.memoryCronController.discoveredSkills.single.name,
          'skill-b',
        );

        await openSettingsTab(t, ctrl, SettingsTab.agent, sectionKey: 'agent');
        await tapScrolled(t, find.text(dirA.path));
        await _drainBranch(t, ctrl, 'alpha');
        expect(ctrl.workspaceRootPath, dirA.path);
        expect(ctrl.threadWorkspaceController.activeGitBranch, 'alpha');

        nextPick = dirC.path;
        await tapScrolled(
          t,
          find.widgetWithText(
            EngravedButton,
            s.t(L10nKey.settingsAgentAddFolder),
          ),
        );
        await _drainBranch(t, ctrl, 'gamma');
        expect(ctrl.threadWorkspaceController.workspaceFolders, <String>[
          dirA.path,
          dirB.path,
          dirC.path,
        ]);
        expect(ctrl.workspaceRootPath, dirC.path);
        expect(ctrl.threadWorkspaceController.activeGitBranch, 'gamma');
      });
    },
  );
}
