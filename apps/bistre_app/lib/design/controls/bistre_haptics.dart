import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../platform/target_platform.dart' show kTargetIsAndroid;

/// Four-profile platform-aware tactile feedback vocabulary (no-op on desktop/tests).
abstract final class BistreHaptics {
  static bool get _enabled => !kIsWeb && (kTargetIsAndroid || Platform.isIOS);

  /// Light selection tick: switches, segments, slider step snap, diff toggle.
  static void selection() {
    if (_enabled) unawaited(HapticFeedback.selectionClick());
  }

  /// Soft impact: message send/steer, copy to clipboard, approve once/chat.
  static void confirm() {
    if (_enabled) unawaited(HapticFeedback.lightImpact());
  }

  /// Medium impact: deny/stop run, voice dictation/Live Voice toggle.
  static void boundary() {
    if (_enabled) unawaited(HapticFeedback.mediumImpact());
  }

  /// Heavy / warning impact: destructive delete or rollback.
  static void destructive() {
    if (_enabled) unawaited(HapticFeedback.heavyImpact());
  }
}
