import 'package:flutter/widgets.dart' show immutable;

import '../../../bridge/bistre_engine.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';

final RegExp _kTrailingZeros = RegExp(r'0+$');

String? _optStr(Object? v) {
  if (v is! String) return null;
  final s = v.trim();
  return s.isEmpty ? null : s;
}

int? _optInt(Object? v) => v is num && v.isFinite ? v.toInt() : null;
bool? _optBool(Object? v) => v is bool ? v : null;

/// Returns true when [v] is a finite, strictly positive floating-point number.
bool isPositiveFinite(double? v) => v != null && v.isFinite && v > 0;

/// User-selected image generation options (`settings.media_options.image`).
@immutable
class ImageMediaOptions {
  const ImageMediaOptions({
    this.aspectRatio,
    this.resolution,
    this.quality,
    this.outputFormat,
    this.background,
    this.count,
    this.seed,
    this.negativePrompt,
    this.watermark,
    this.moderation,
  });

  factory ImageMediaOptions.fromJson(Map<String, Object?> json) =>
      ImageMediaOptions(
        aspectRatio: _optStr(json['aspect_ratio']),
        resolution: _optStr(json['resolution']),
        quality: _optStr(json['quality']),
        outputFormat: _optStr(json['output_format']),
        background: _optStr(json['background']),
        count: _optInt(json['count'])?.clamp(1, 10),
        seed: _optInt(json['seed']),
        negativePrompt: _optStr(json['negative_prompt']),
        watermark: _optBool(json['watermark']),
        moderation: _optStr(json['moderation']),
      );

  final String? aspectRatio;
  final String? resolution;
  final String? quality;
  final String? outputFormat;
  final String? background;
  final int? count;
  final int? seed;
  final String? negativePrompt;
  final bool? watermark;
  final String? moderation;

  bool get isEmpty =>
      aspectRatio == null &&
      resolution == null &&
      quality == null &&
      outputFormat == null &&
      background == null &&
      count == null &&
      seed == null &&
      negativePrompt == null &&
      watermark == null &&
      moderation == null;

  ImageMediaOptions copyWith({
    String? aspectRatio,
    bool clearAspectRatio = false,
    String? resolution,
    bool clearResolution = false,
    String? quality,
    bool clearQuality = false,
    String? outputFormat,
    bool clearOutputFormat = false,
    String? background,
    bool clearBackground = false,
    int? count,
    bool clearCount = false,
    int? seed,
    bool clearSeed = false,
    String? negativePrompt,
    bool clearNegativePrompt = false,
    bool? watermark,
    bool clearWatermark = false,
    String? moderation,
    bool clearModeration = false,
  }) {
    final nextBg = clearBackground ? null : (background ?? this.background);
    var nextFmt = clearOutputFormat
        ? null
        : (outputFormat ?? this.outputFormat);
    // Transparent background requires an alpha-capable format (PNG or WebP).
    if (nextBg == 'transparent' && (nextFmt == 'jpeg' || nextFmt == 'jpg')) {
      nextFmt = 'png';
    }
    return ImageMediaOptions(
      aspectRatio: clearAspectRatio ? null : (aspectRatio ?? this.aspectRatio),
      resolution: clearResolution ? null : (resolution ?? this.resolution),
      quality: clearQuality ? null : (quality ?? this.quality),
      outputFormat: nextFmt,
      background: nextBg,
      count: clearCount ? null : (count ?? this.count)?.clamp(1, 10),
      seed: clearSeed ? null : (seed ?? this.seed),
      negativePrompt: clearNegativePrompt
          ? null
          : (negativePrompt ?? this.negativePrompt),
      watermark: clearWatermark ? null : (watermark ?? this.watermark),
      moderation: clearModeration ? null : (moderation ?? this.moderation),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'aspect_ratio': ?aspectRatio,
    'resolution': ?resolution,
    'quality': ?quality,
    'output_format': ?outputFormat,
    'background': ?background,
    'count': ?count,
    'seed': ?seed,
    'negative_prompt': ?negativePrompt,
    'watermark': ?watermark,
    'moderation': ?moderation,
  };
}

/// User-selected video generation options (`settings.media_options.video`).
@immutable
class VideoMediaOptions {
  const VideoMediaOptions({
    this.aspectRatio,
    this.resolution,
    this.durationS,
    this.generateAudio,
    this.cameraFixed,
    this.fps,
    this.seed,
    this.negativePrompt,
    this.watermark,
  });

  factory VideoMediaOptions.fromJson(Map<String, Object?> json) =>
      VideoMediaOptions(
        aspectRatio: _optStr(json['aspect_ratio']),
        resolution: _optStr(json['resolution']),
        durationS: _optInt(json['duration_s'])?.clamp(1, 120),
        generateAudio: _optBool(json['generate_audio']),
        cameraFixed: _optBool(json['camera_fixed']),
        fps: _optInt(json['fps'])?.clamp(1, 120),
        seed: _optInt(json['seed']),
        negativePrompt: _optStr(json['negative_prompt']),
        watermark: _optBool(json['watermark']),
      );

  final String? aspectRatio;
  final String? resolution;
  final int? durationS;
  final bool? generateAudio;
  final bool? cameraFixed;
  final int? fps;
  final int? seed;
  final String? negativePrompt;
  final bool? watermark;

  bool get isEmpty =>
      aspectRatio == null &&
      resolution == null &&
      durationS == null &&
      generateAudio == null &&
      cameraFixed == null &&
      fps == null &&
      seed == null &&
      negativePrompt == null &&
      watermark == null;

  VideoMediaOptions copyWith({
    String? aspectRatio,
    bool clearAspectRatio = false,
    String? resolution,
    bool clearResolution = false,
    int? durationS,
    bool clearDurationS = false,
    bool? generateAudio,
    bool clearGenerateAudio = false,
    bool? cameraFixed,
    bool clearCameraFixed = false,
    int? fps,
    bool clearFps = false,
    int? seed,
    bool clearSeed = false,
    String? negativePrompt,
    bool clearNegativePrompt = false,
    bool? watermark,
    bool clearWatermark = false,
  }) => VideoMediaOptions(
    aspectRatio: clearAspectRatio ? null : (aspectRatio ?? this.aspectRatio),
    resolution: clearResolution ? null : (resolution ?? this.resolution),
    durationS: clearDurationS
        ? null
        : (durationS ?? this.durationS)?.clamp(1, 120),
    generateAudio: clearGenerateAudio
        ? null
        : (generateAudio ?? this.generateAudio),
    cameraFixed: clearCameraFixed ? null : (cameraFixed ?? this.cameraFixed),
    fps: clearFps ? null : (fps ?? this.fps)?.clamp(1, 120),
    seed: clearSeed ? null : (seed ?? this.seed),
    negativePrompt: clearNegativePrompt
        ? null
        : (negativePrompt ?? this.negativePrompt),
    watermark: clearWatermark ? null : (watermark ?? this.watermark),
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'aspect_ratio': ?aspectRatio,
    'resolution': ?resolution,
    'duration_s': ?durationS,
    'generate_audio': ?generateAudio,
    'camera_fixed': ?cameraFixed,
    'fps': ?fps,
    'seed': ?seed,
    'negative_prompt': ?negativePrompt,
    'watermark': ?watermark,
  };
}

/// User-selected audio/speech generation options (`settings.media_options.audio`).
@immutable
class AudioMediaOptions {
  const AudioMediaOptions({
    this.voice,
    this.speedMilli,
    this.outputFormat,
    this.instructions,
    this.durationS,
  });

  factory AudioMediaOptions.fromJson(Map<String, Object?> json) =>
      AudioMediaOptions(
        voice: _optStr(json['voice']),
        speedMilli: _optInt(json['speed_milli'])?.clamp(250, 4000),
        outputFormat: _optStr(json['output_format']),
        instructions: _optStr(json['instructions']),
        durationS: _optInt(json['duration_s'])?.clamp(1, 300),
      );

  final String? voice;

  /// Fixed-point playback speed (`1000` = `1.0x`, `250..=4000`, zero floats).
  final int? speedMilli;
  final String? outputFormat;
  final String? instructions;
  final int? durationS;

  bool get isEmpty =>
      voice == null &&
      speedMilli == null &&
      outputFormat == null &&
      instructions == null &&
      durationS == null;

  AudioMediaOptions copyWith({
    String? voice,
    bool clearVoice = false,
    int? speedMilli,
    bool clearSpeedMilli = false,
    String? outputFormat,
    bool clearOutputFormat = false,
    String? instructions,
    bool clearInstructions = false,
    int? durationS,
    bool clearDurationS = false,
  }) => AudioMediaOptions(
    voice: clearVoice ? null : (voice ?? this.voice),
    speedMilli: clearSpeedMilli
        ? null
        : (speedMilli ?? this.speedMilli)?.clamp(250, 4000),
    outputFormat: clearOutputFormat
        ? null
        : (outputFormat ?? this.outputFormat),
    instructions: clearInstructions
        ? null
        : (instructions ?? this.instructions),
    durationS: clearDurationS
        ? null
        : (durationS ?? this.durationS)?.clamp(1, 300),
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'voice': ?voice,
    'speed_milli': ?speedMilli,
    'output_format': ?outputFormat,
    'instructions': ?instructions,
    'duration_s': ?durationS,
  };
}

/// Which media control mode applies to an active model.
enum MediaControlKind { image, video, audio }

/// Resolves the primary media control kind for [info] (video, else image, else audio).
MediaControlKind mediaControlKindFor(EngineModelCatalogInfo info) {
  if (info.writesVideo ||
      (!info.writesImages && !info.writesAudio && info.durationsS.isNotEmpty)) {
    return MediaControlKind.video;
  }
  if (info.writesAudio && !info.writesImages) {
    return MediaControlKind.audio;
  }
  return MediaControlKind.image;
}

/// Modality-scoped media generation options persisted under `settings.media_options`.
/// Migrates legacy flat `{aspect_ratio, resolution, duration_s}` JSON cleanly.
@immutable
class MediaOptions {
  const MediaOptions({
    this.image = const ImageMediaOptions(),
    this.video = const VideoMediaOptions(),
    this.audio = const AudioMediaOptions(),
  });

  factory MediaOptions.fromJson(Map<String, Object?> json) {
    final rawImg = json['image'];
    final rawVid = json['video'];
    final rawAud = json['audio'];
    var img = rawImg is Map<String, Object?>
        ? ImageMediaOptions.fromJson(rawImg)
        : const ImageMediaOptions();
    var vid = rawVid is Map<String, Object?>
        ? VideoMediaOptions.fromJson(rawVid)
        : const VideoMediaOptions();
    final aud = rawAud is Map<String, Object?>
        ? AudioMediaOptions.fromJson(rawAud)
        : const AudioMediaOptions();
    // Migrate legacy flat keys when scoped keys are absent.
    final legacyRatio = _optStr(json['aspect_ratio']);
    final legacyRes = _optStr(json['resolution']);
    final legacyDur = _optInt(json['duration_s']);
    if (legacyRatio != null || legacyRes != null) {
      img = img.copyWith(
        aspectRatio: img.aspectRatio ?? legacyRatio,
        resolution: img.resolution ?? legacyRes,
      );
    }
    if (legacyRatio != null || legacyRes != null || legacyDur != null) {
      vid = vid.copyWith(
        aspectRatio: vid.aspectRatio ?? legacyRatio,
        resolution: vid.resolution ?? legacyRes,
        durationS: vid.durationS ?? legacyDur,
      );
    }
    return MediaOptions(image: img, video: vid, audio: aud);
  }

  /// The settings key core reads (`media_gen::MEDIA_OPTIONS_KEY`).
  static const String kvKey = 'settings.media_options';

  final ImageMediaOptions image;
  final VideoMediaOptions video;
  final AudioMediaOptions audio;

  bool get isEmpty => image.isEmpty && video.isEmpty && audio.isEmpty;

  MediaOptions copyWith({
    ImageMediaOptions? image,
    VideoMediaOptions? video,
    AudioMediaOptions? audio,
  }) => MediaOptions(
    image: image ?? this.image,
    video: video ?? this.video,
    audio: audio ?? this.audio,
  );

  bool hasActiveFor(EngineModelCatalogInfo info) =>
      switch (mediaControlKindFor(info)) {
        MediaControlKind.image => !image.isEmpty,
        MediaControlKind.video => !video.isEmpty,
        MediaControlKind.audio => !audio.isEmpty,
      };

  /// Concise RTL-safe chip summary for [info]'s active modality.
  String summaryFor(
    BistreLocalizationController l10n,
    EngineModelCatalogInfo info,
  ) {
    final parts = switch (mediaControlKindFor(info)) {
      MediaControlKind.image => <String>[
        ?image.aspectRatio,
        ?image.resolution,
        if (image.quality case final q?) q,
        if (image.outputFormat case final f?) f.toUpperCase(),
        if (image.count case final c? when c > 1) '${c}x',
      ],
      MediaControlKind.video => <String>[
        ?video.aspectRatio,
        ?video.resolution,
        if (video.durationS case final d?)
          l10n.t(L10nKey.chatMediaSeconds, <String, Object?>{'seconds': '$d'}),
        if (video.fps case final f?)
          l10n.t(L10nKey.chatMediaFpsUnit, <String, Object?>{'fps': '$f'}),
      ],
      MediaControlKind.audio => <String>[
        ?audio.voice,
        if (audio.outputFormat case final f?) f.toUpperCase(),
        if (audio.speedMilli case final s?) formatSpeedMilli(s),
        if (audio.durationS case final d?)
          l10n.t(L10nKey.chatMediaSeconds, <String, Object?>{'seconds': '$d'}),
      ],
    };
    return parts.isEmpty
        ? l10n.t(L10nKey.chatMediaDefault)
        : l10n.joinMeta(parts.take(3).toList(growable: false));
  }

  Map<String, Object?> toJson() => <String, Object?>{
    if (!image.isEmpty) 'image': image.toJson(),
    if (!video.isEmpty) 'video': video.toJson(),
    if (!audio.isEmpty) 'audio': audio.toJson(),
  };
}

/// Formats fixed-point milli speed (`1250` -> `1.25x`, `1000` -> `1x`).
String formatSpeedMilli(int speedMilli) {
  final whole = speedMilli ~/ 1000;
  final frac = (speedMilli % 1000)
      .toString()
      .padLeft(3, '0')
      .replaceFirst(_kTrailingZeros, '');
  return frac.isEmpty ? '${whole}x' : '$whole.${frac}x';
}

/// Parses a custom playback speed multiplier into clamped fixed-point milli units (`250..4000`),
/// rejecting non-finite (`Infinity`, `NaN`, `1e309`) and non-positive values.
int? parseAudioSpeedMilli(String raw) {
  final v = double.tryParse(raw.trim());
  return isPositiveFinite(v) ? (v!.clamp(0.25, 4.0) * 1000).round() : null;
}

/// Width over height of a shape (`16:9`, `9:19.5`); null when invalid or non-finite.
double? aspectOf(String shape) {
  final parts = shape.split(':');
  if (parts.length != 2) return null;
  final w = double.tryParse(parts[0]);
  final h = double.tryParse(parts[1]);
  if (!isPositiveFinite(w) || !isPositiveFinite(h)) return null;
  final ratio = w! / h!;
  return isPositiveFinite(ratio) ? ratio : null;
}
