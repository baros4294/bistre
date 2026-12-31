import 'package:flutter/widgets.dart';

import '../../shell/controller/folio_controller.dart';
import '../shell/settings_workspace.dart';

/// Forwarding shim to the unified responsive [SettingsWorkspace].
class MobileSettingsScreen extends StatelessWidget {
  const MobileSettingsScreen({
    super.key,
    required this.controller,
    this.onRegisterBackHandler,
  });

  final FolioController controller;
  final void Function(bool Function()? handler)? onRegisterBackHandler;

  @override
  Widget build(BuildContext context) => SettingsWorkspace(
    controller: controller,
    onRegisterBackHandler: onRegisterBackHandler,
  );
}
