import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/bistre_motion_widgets.dart';
import '../../../design/overlays/popover_placement.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'composer_phone_controls.dart';
import 'media_options_popover.dart';

String? _optStr(Object? v) {
  if (v is! String) return null;
  final s = v.trim();
  return s.isEmpty ? null : s;
}

int? _optInt(Object? v) => v is num ? v.toInt() : null;
bool? _optBool(Object? v) => v is bool ? v : null;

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
    if (legacyRatio != null) {
      if (img.aspectRatio == null) img = img.copyWith(aspectRatio: legacyRatio);
      if (vid.aspectRatio == null) vid = vid.copyWith(aspectRatio: legacyRatio);
    }
    if (legacyRes != null) {
      if (img.resolution == null) img = img.copyWith(resolution: legacyRes);
      if (vid.resolution == null) vid = vid.copyWith(resolution: legacyRes);
    }
    if (legacyDur != null && vid.durationS == null) {
      vid = vid.copyWith(durationS: legacyDur);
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
      .replaceFirst(RegExp(r'0+$'), '');
  return frac.isEmpty ? '${whole}x' : '$whole.${frac}x';
}

/// Width over height of a shape (`16:9`, `9:19.5`); null when it is not one.
double? aspectOf(String shape) {
  final parts = shape.split(':');
  if (parts.length != 2) return null;
  final w = double.tryParse(parts[0]);
  final h = double.tryParse(parts[1]);
  if (w == null || h == null || w <= 0 || h <= 0) return null;
  return w / h;
}

/// Composer chip `Format: ...` opening modality-scoped Image, Video, or Audio options.
class MediaOptionsControl extends StatefulWidget {
  const MediaOptionsControl({
    super.key,
    required this.info,
    required this.value,
    required this.onChanged,
    this.reduceMotionOverride = false,
    this.compact = false,
  });

  final EngineModelCatalogInfo info;
  final MediaOptions value;
  final ValueChanged<MediaOptions> onChanged;
  final bool reduceMotionOverride;
  final bool compact;

  @override
  State<MediaOptionsControl> createState() => _MediaOptionsControlState();
}

class _MediaOptionsControlState extends State<MediaOptionsControl> {
  final FolioOverlayController _popover = FolioOverlayController();
  final LayerLink _link = LayerLink();

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final summary = widget.value.summaryFor(l10n, widget.info);
    final full = l10n.t(L10nKey.chatMediaChip, <String, Object?>{
      'value': summary,
    });
    final active = widget.value.hasActiveFor(widget.info);
    return FolioOverlay(
      controller: _popover,
      overlayBuilder: _buildPopover,
      child: CompositedTransformTarget(
        link: _link,
        child: ComposerGhostChip(
          label: widget.compact ? summary : full,
          semanticsLabel: widget.compact ? full : l10n.t(L10nKey.chatMediaHint),
          active: active,
          leading: BistreIcon(
            BistreUiIcon.sliders,
            size: 13,
            color: active ? theme.accentBrass : theme.inkSecondary,
          ),
          onPressed: _popover.toggle,
        ),
      ),
    );
  }

  Widget _buildPopover(BuildContext context) {
    final theme = BistreTheme.of(context);
    final dir = Directionality.of(context);
    final width = PopoverPlacement.popoverWidthFor(context, 360);
    final shift = PopoverPlacement.popoverShiftFor(
      this.context,
      width: width,
      alignStart: true,
    );
    final vertical = PopoverPlacement.verticalPlacementFor(
      this.context,
      preferredMaxHeight: MediaQuery.sizeOf(context).height * 0.65,
    );
    final isPhone = isPhoneWidth(context);
    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _popover.hide,
            child: isPhone
                ? ColoredBox(color: theme.scrim.withValues(alpha: 0.45))
                : const SizedBox.expand(),
          ),
        ),
        CompositedTransformFollower(
          link: _link,
          showWhenUnlinked: false,
          targetAnchor:
              (vertical.openBelow
                      ? AlignmentDirectional.bottomStart
                      : AlignmentDirectional.topStart)
                  .resolve(dir),
          followerAnchor:
              (vertical.openBelow
                      ? AlignmentDirectional.topStart
                      : AlignmentDirectional.bottomStart)
                  .resolve(dir),
          offset: Offset(shift, vertical.openBelow ? 8 : -8),
          child: FolioFadeSlide(
            beginOffset: Offset(0, vertical.openBelow ? -0.06 : 0.06),
            fade: false,
            reduceMotionOverride: widget.reduceMotionOverride,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                minWidth: width,
                maxWidth: width,
                maxHeight: vertical.maxHeight,
              ),
              child: FolioSurface(
                tone: FolioTone.elevated,
                padding: const EdgeInsetsDirectional.fromSTEB(14, 12, 14, 12),
                borderRadius: 12,
                boxShadow: theme.floatingShadow,
                child: MediaOptionsPopoverBody(
                  info: widget.info,
                  value: widget.value,
                  reduceMotionOverride: widget.reduceMotionOverride,
                  onChanged: widget.onChanged,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// A frame drawn at the shape's true proportions inside a 16 px square.
class MediaShapeGlyph extends StatelessWidget {
  const MediaShapeGlyph({super.key, required this.aspect});

  final double aspect;
  static const double _box = 16;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final w = aspect >= 1 ? _box : (_box * aspect).clamp(3.0, _box);
    final h = aspect >= 1 ? (_box / aspect).clamp(3.0, _box) : _box;
    return ExcludeSemantics(
      child: SizedBox.square(
        dimension: _box,
        child: Center(
          child: SizedBox(
            width: w,
            height: h,
            child: DecoratedBox(
              decoration: BoxDecoration(
                borderRadius: BistreRadius.tiny,
                border: Border.all(color: theme.inkSecondary, width: 1.2),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
