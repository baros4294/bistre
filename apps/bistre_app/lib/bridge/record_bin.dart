import 'dart:typed_data';

import 'bin_reader.dart';
import 'engine_harness_records.dart';
import 'engine_records.dart';
import 'snapshot_bin_fields.dart';

T _decodeFull<T>(Uint8List bytes, T Function(BinReader) read) {
  final r = BinReader(bytes);
  final value = read(r);
  r.finish();
  return value;
}

EngineSteeringMessage? _readOptSteering(BinReader r) => switch (r.readU8()) {
  0 => null,
  1 => readSteeringMessageBin(r),
  _ => throw const FormatException('binary_opt_steering_tag'),
};

EngineBackgroundTask? _readOptBackgroundTask(BinReader r) =>
    switch (r.readU8()) {
      0 => null,
      1 => readBackgroundTaskBin(r),
      _ => throw const FormatException('binary_opt_bg_task_tag'),
    };

EngineHealth decodeHealthBin(Uint8List bytes) =>
    _decodeFull(bytes, readHealthBin);

EngineSettings decodeSettingsBin(Uint8List bytes) =>
    _decodeFull(bytes, readSettingsBin);

EngineProvider decodeProviderBin(Uint8List bytes) =>
    _decodeFull(bytes, readProviderBin);

List<EngineProvider> decodeProvidersBin(Uint8List bytes) =>
    _decodeFull(bytes, readProvidersBin);

EngineAssistant decodeAssistantBin(Uint8List bytes) =>
    _decodeFull(bytes, readAssistantBin);

List<EngineAssistant> decodeAssistantsBin(Uint8List bytes) =>
    _decodeFull(bytes, readAssistantsBin);

EngineSteeringMessage decodeSteeringMessageBin(Uint8List bytes) =>
    _decodeFull(bytes, readSteeringMessageBin);

EngineSteeringMessage? decodeOptSteeringMessageBin(Uint8List bytes) =>
    _decodeFull(bytes, _readOptSteering);

List<EngineSteeringMessage> decodeSteeringMessagesBin(Uint8List bytes) =>
    _decodeFull(bytes, readSteeringBin);

List<EngineCheckpoint> decodeCheckpointsBin(Uint8List bytes) =>
    _decodeFull(bytes, readCheckpointsBin);

List<EngineTodoItemRecord> decodeTodosBin(Uint8List bytes) =>
    _decodeFull(bytes, readTodosBin);

List<EngineBackgroundTask> decodeBackgroundTasksBin(Uint8List bytes) =>
    _decodeFull(bytes, readBackgroundTasksBin);

EngineBackgroundTask? decodeOptBackgroundTaskBin(Uint8List bytes) =>
    _decodeFull(bytes, _readOptBackgroundTask);

EngineThreadGoal? decodeOptGoalBin(Uint8List bytes) =>
    _decodeFull(bytes, readOptGoalBin);

DefaultModelsConfig decodeDefaultModelsBin(Uint8List bytes) =>
    _decodeFull(bytes, readDefaultModelsBin);

EngineThreadSummary decodeThreadSummaryBin(Uint8List bytes) =>
    _decodeFull(bytes, readThreadSummaryBin);
