import 'package:flutter/services.dart';

/// Shared Flutter-to-native host MethodChannel name (`bistre/desktop_host`).
const String kBistreHostChannelName = 'bistre/desktop_host';

/// Shared Flutter-to-native Android power guard MethodChannel name.
const String kBistrePowerGuardChannelName = 'dev.bistre.app/power_guard';

/// Invokes [method] on [channel], returning [fallback] on null/platform/missing-plugin errors.
Future<T> invokeHostChannel<T>(
  MethodChannel channel,
  String method,
  T fallback, {
  Object? args,
  void Function(PlatformException e)? onPlatformError,
}) async {
  try {
    return await channel.invokeMethod<T>(method, args) ?? fallback;
  } on PlatformException catch (e) {
    onPlatformError?.call(e);
    return fallback;
  } on MissingPluginException {
    return fallback;
  }
}
