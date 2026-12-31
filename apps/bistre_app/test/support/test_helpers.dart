import 'dart:async';

import 'package:bistre_app/bridge/bistre_engine.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'shell_harness.dart';

/// Mocks `bistre/desktop_host` for the current test and clears it on teardown.
void mockHostChannel(
  WidgetTester tester,
  FutureOr<Object?> Function(MethodCall call) handler,
) {
  const host = MethodChannel('bistre/desktop_host');
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(host, (call) async => handler(call));
  addTearDown(() => messenger.setMockMethodCallHandler(host, null));
}

/// Mocks platform clipboard get/set and returns the list of strings written.
List<String> mockClipboard(WidgetTester tester, {String? initialText}) {
  final writes = <String>[];
  String? current = initialText;
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') {
      final text = (call.arguments as Map<Object?, Object?>)['text'] as String?;
      if (text != null) {
        current = text;
        writes.add(text);
      }
      return null;
    }
    if (call.method == 'Clipboard.getData') {
      return current == null ? null : <String, Object?>{'text': current};
    }
    return null;
  });
  addTearDown(
    () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
  );
  return writes;
}

/// Unmounts any prior Overlay tree before mounting [child] inside [pumpThemed].
Future<BistreLocalizationController> pumpFresh(
  WidgetTester tester,
  Widget child, {
  Size size = const Size(1280, 820),
  double textScale = 1.0,
  String locale = 'en',
  BistreThemeData theme = BistreThemeData.warmSepia,
  EdgeInsets padding = EdgeInsets.zero,
  EdgeInsets viewInsets = EdgeInsets.zero,
  bool withOverlay = true,
  bool settle = false,
}) async {
  await tester.pumpWidget(const SizedBox.shrink());
  return pumpThemed(
    tester,
    child,
    size: size,
    textScale: textScale,
    locale: locale,
    theme: theme,
    padding: padding,
    viewInsets: viewInsets,
    withOverlay: withOverlay,
    settle: settle,
  );
}

/// Seeds a thread with [messages] alternating user/assistant nodes.
Future<EngineThread> seedConversation(
  RecordingStubGateway gw, {
  String title = 'Chat',
  int messages = 2,
  int updatedAtMs = 1000,
  String Function(int i)? body,
}) async {
  final chat = gw.seedThread(title: title, updatedAtMs: updatedAtMs);
  String? parent;
  for (var i = 0; i < messages; i++) {
    final node = await gw.appendNode(
      threadId: chat.id,
      parentId: parent,
      role: i.isEven ? 'user' : 'assistant',
      content: body != null ? body(i) : 'message $i',
    );
    parent = node.id;
  }
  return chat;
}

/// Finds a [BistreIconButton] by its icon enum.
Finder iconButtonByIcon(BistreUiIcon icon) =>
    find.byWidgetPredicate((w) => w is BistreIconButton && w.icon == icon);
