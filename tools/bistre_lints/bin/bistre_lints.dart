import 'dart:io';

import 'package:bistre_lints/bistre_lints.dart';

Future<void> main(List<String> args) async {
  final targets = args.where((a) => !a.startsWith('-')).toList();
  if (targets.isEmpty || args.contains('--help') || args.contains('-h')) {
    stderr.writeln('Usage: bistre_lints <path> [more paths...]');
    exitCode = args.contains('--help') || args.contains('-h') ? 0 : 2;
    return;
  }

  try {
    final violations = await runBistreLintsOnPaths(targets);
    if (violations.isEmpty) {
      return;
    }
    for (final v in violations) {
      stdout.writeln(v.format());
    }
    exitCode = 1;
  } on ArgumentError catch (err) {
    stderr.writeln('bistre_lints: ${err.message}');
    exitCode = 2;
  } on FileSystemException catch (err) {
    stderr.writeln('bistre_lints: ${err.message} (${err.path ?? ''})');
    exitCode = 2;
  }
}
