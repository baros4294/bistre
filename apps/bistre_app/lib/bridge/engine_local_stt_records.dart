/// Accuracy and resource tier for a curated offline desktop local STT model.
enum EngineLocalSttTier {
  fast,
  balanced,
  highAccuracy;

  static EngineLocalSttTier parse(String raw) => switch (raw) {
    'fast' => EngineLocalSttTier.fast,
    'high_accuracy' => EngineLocalSttTier.highAccuracy,
    _ => EngineLocalSttTier.balanced,
  };
}

/// Lifecycle state for one offline desktop local STT model.
enum EngineLocalSttInstallState {
  notInstalled,
  downloading,
  verifying,
  installed,
  error;

  static EngineLocalSttInstallState parse(String raw) => switch (raw) {
    'downloading' => EngineLocalSttInstallState.downloading,
    'verifying' => EngineLocalSttInstallState.verifying,
    'installed' => EngineLocalSttInstallState.installed,
    'error' => EngineLocalSttInstallState.error,
    _ => EngineLocalSttInstallState.notInstalled,
  };
}

/// Streaming download progress snapshot for one local STT model.
class EngineLocalSttProgress {
  const EngineLocalSttProgress({
    required this.modelId,
    required this.downloadedBytes,
    required this.totalBytes,
    required this.percent,
    required this.state,
  });

  final String modelId;
  final int downloadedBytes;
  final int totalBytes;
  final int percent;
  final EngineLocalSttInstallState state;
}

/// Per-model status entry returned inside [EngineLocalSttStatus].
class EngineLocalSttModel {
  const EngineLocalSttModel({
    required this.id,
    required this.tier,
    required this.displayLabel,
    required this.sizeBytes,
    required this.state,
    this.installedBytes = 0,
    this.progress,
    this.lastError,
  });

  final String id;
  final EngineLocalSttTier tier;
  final String displayLabel;
  final int sizeBytes;
  final EngineLocalSttInstallState state;
  final int installedBytes;
  final EngineLocalSttProgress? progress;
  final String? lastError;

  bool get isInstalled => state == EngineLocalSttInstallState.installed;
  bool get isBusy =>
      state == EngineLocalSttInstallState.downloading ||
      state == EngineLocalSttInstallState.verifying;
}

/// Aggregate offline desktop local STT status across curated models.
class EngineLocalSttStatus {
  const EngineLocalSttStatus({
    this.selectedModelId = 'whisper-base',
    this.activeLoadedModelId,
    this.runtimeInstalled = false,
    this.totalDiskBytes = 0,
    this.models = const <EngineLocalSttModel>[],
  });

  final String selectedModelId;
  final String? activeLoadedModelId;
  final bool runtimeInstalled;
  final int totalDiskBytes;
  final List<EngineLocalSttModel> models;

  bool get hasActiveDownload => models.any((m) => m.isBusy);
}
