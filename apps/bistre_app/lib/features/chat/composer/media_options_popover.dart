import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/motion/sliding_rubric_rail.dart'
    show VSyncDisclosureChevron;
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'media_options_control.dart';
import 'media_options_fields.dart';
import 'thinking_control.dart';

/// Scrollable popover body rendering modality-scoped Image, Video, or Audio controls
/// with IME-safe custom text inputs and progressive disclosure (`DisclosureReveal`).
class MediaOptionsPopoverBody extends StatefulWidget {
  const MediaOptionsPopoverBody({
    super.key,
    required this.info,
    required this.value,
    required this.onChanged,
    this.reduceMotionOverride = false,
  });

  final EngineModelCatalogInfo info;
  final MediaOptions value;
  final ValueChanged<MediaOptions> onChanged;
  final bool reduceMotionOverride;

  @override
  State<MediaOptionsPopoverBody> createState() =>
      _MediaOptionsPopoverBodyState();
}

enum _Field { ratio, size, dur, count, fps, seed, neg, voice, speed, instr }

class _MediaOptionsPopoverBodyState extends State<MediaOptionsPopoverBody> {
  final Map<_Field, (TextEditingController, FocusNode)> _fields = {
    for (final key in _Field.values)
      key: (TextEditingController(), FocusNode()),
  };
  bool _moreOpen = false;

  MediaControlKind get _kind => mediaControlKindFor(widget.info);

  @override
  void initState() {
    super.initState();
    _syncControllersFromValue();
  }

  @override
  void didUpdateWidget(covariant MediaOptionsPopoverBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.value != widget.value || oldWidget.info != widget.info) {
      _syncControllersFromValue();
    }
  }

  @override
  void dispose() {
    for (final (ctrl, focus) in _fields.values) {
      ctrl.dispose();
      focus.dispose();
    }
    super.dispose();
  }

  void _syncControllersFromValue() {
    final v = widget.value, sp = v.audio.speedMilli;
    final desired = switch (_kind) {
      MediaControlKind.image => {
        _Field.ratio: v.image.aspectRatio,
        _Field.size: v.image.resolution,
        _Field.count: v.image.count?.toString(),
        _Field.seed: v.image.seed?.toString(),
        _Field.neg: v.image.negativePrompt,
      },
      MediaControlKind.video => {
        _Field.ratio: v.video.aspectRatio,
        _Field.size: v.video.resolution,
        _Field.dur: v.video.durationS?.toString(),
        _Field.fps: v.video.fps?.toString(),
        _Field.seed: v.video.seed?.toString(),
        _Field.neg: v.video.negativePrompt,
      },
      MediaControlKind.audio => {
        _Field.voice: v.audio.voice,
        _Field.speed: sp == null ? null : '${sp / 1000.0}',
        _Field.instr: v.audio.instructions,
        _Field.dur: v.audio.durationS?.toString(),
      },
    };
    for (final MapEntry(:key, :value) in desired.entries) {
      final (ctrl, focus) = _fields[key]!;
      final next = value ?? '';
      if (!focus.hasFocus && !isImeComposing(ctrl.value) && ctrl.text != next) {
        ctrl.text = next;
      }
    }
  }

  void _resetActive() {
    final v = widget.value;
    widget.onChanged(switch (_kind) {
      MediaControlKind.image => v.copyWith(image: const ImageMediaOptions()),
      MediaControlKind.video => v.copyWith(video: const VideoMediaOptions()),
      MediaControlKind.audio => v.copyWith(audio: const AudioMediaOptions()),
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final kit = MediaOptionFormKit<_Field>(
      l10n,
      _fields,
      reduceMotionOverride: widget.reduceMotionOverride,
    );
    return SingleChildScrollView(
      child: bistreColumn([
        if (widget.value.hasActiveFor(widget.info))
          BistreSpacing.only(b: BistreSpacing.s8).pad(
            EngravedButton(
              label: l10n.t(L10nKey.chatMediaReset),
              compact: true,
              onPressed: _resetActive,
            ).align(AlignmentDirectional.centerEnd),
          ),
        switch (_kind) {
          MediaControlKind.image => _buildVisualControls(
            theme,
            kit,
            isVid: false,
          ),
          MediaControlKind.video => _buildVisualControls(
            theme,
            kit,
            isVid: true,
          ),
          MediaControlKind.audio => _buildAudioControls(theme, kit),
        },
      ]),
    );
  }

  Widget _moreDisclosure(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    List<Widget> children,
  ) => bistreColumn([
    EngravedButton(
      key: const ValueKey<String>('media_options_more_toggle'),
      label: l10n.t(L10nKey.chatMediaMoreOptions),
      trailing: VSyncDisclosureChevron(
        open: _moreOpen,
        vertical: true,
        size: 12,
        color: theme.inkSecondary,
        reduceMotionOverride: widget.reduceMotionOverride,
      ),
      expanded: _moreOpen,
      compact: true,
      onPressed: () => setState(() => _moreOpen = !_moreOpen),
    ),
    DisclosureReveal(
      open: _moreOpen,
      reduceMotionOverride: widget.reduceMotionOverride,
      child: BistreSpacing.only(t: BistreSpacing.s12)
          .pad(bistreColumn(children)),
    ),
  ]);

  Widget _buildVisualControls(
    BistreThemeData theme,
    MediaOptionFormKit<_Field> kit, {
    required bool isVid,
  }) {
    final img = widget.value.image, vid = widget.value.video;
    void emitImg(ImageMediaOptions x) =>
        widget.onChanged(widget.value.copyWith(image: x));
    void emitVid(VideoMediaOptions x) =>
        widget.onChanged(widget.value.copyWith(video: x));
    void setRatio(String? c) => isVid
        ? emitVid(vid.copyWith(aspectRatio: c))
        : emitImg(img.copyWith(aspectRatio: c));
    void setRes(String? c) => isVid
        ? emitVid(vid.copyWith(resolution: c))
        : emitImg(img.copyWith(resolution: c));
    return bistreColumn([
      kit.dropdown(
        L10nKey.chatMediaShape,
        mediaChoicesOrDefault(
          widget.info.aspectRatios,
          isVid ? kDefaultVideoRatios : kDefaultImageRatios,
        ),
        isVid ? vid.aspectRatio : img.aspectRatio,
        setRatio,
        leading: (c) {
          final r = aspectOf(c);
          return r == null ? null : MediaShapeGlyph(aspect: r);
        },
        customRow: kit.applyRow(
          _Field.ratio,
          L10nKey.chatMediaCustomShapePlaceholder,
          (s) => setRatio(nonEmptyOrNull(s)),
        ),
      ),
      kit.dropdown(
        L10nKey.chatMediaSize,
        mediaChoicesOrDefault(
          widget.info.resolutions,
          isVid ? kDefaultVideoSizes : kDefaultImageSizes,
        ),
        isVid ? vid.resolution : img.resolution,
        setRes,
        customRow: kit.applyRow(
          _Field.size,
          L10nKey.chatMediaCustomSizePlaceholder,
          (s) => setRes(nonEmptyOrNull(s)),
        ),
      ),
      if (isVid) ...[
        kit.clampedIntGroup(
          L10nKey.chatMediaLength,
          mediaChoicesOrDefault(widget.info.durationsS, kDefaultVideoDurations),
          vid.durationS,
          _Field.dur,
          120,
          (n) => emitVid(vid.copyWith(durationS: n)),
          label: (c) => kit.l10n.t(L10nKey.chatMediaSeconds, {'seconds': '$c'}),
          placeholder: L10nKey.chatMediaCustomLengthPlaceholder,
        ),
        kit.triBool(
          L10nKey.chatMediaGenerateAudio,
          vid.generateAudio,
          (v) => emitVid(vid.copyWith(generateAudio: v)),
        ),
      ] else ...[
        kit.dropdown(
          L10nKey.chatMediaQuality,
          const ['low', 'medium', 'high', 'xhigh', 'max'],
          img.quality,
          (c) => emitImg(img.copyWith(quality: c)),
          label: (c) => thinkingDisplayLabel(kit.l10n, c),
        ),
        kit.dropdown(
          L10nKey.chatMediaOutputFormat,
          kImageFormats,
          img.outputFormat,
          (c) => emitImg(img.copyWith(outputFormat: c)),
          label: (c) => c.toUpperCase(),
        ),
      ],
      _moreDisclosure(theme, kit.l10n, [
        if (isVid) ...[
          kit.triBool(
            L10nKey.chatMediaCameraFixed,
            vid.cameraFixed,
            (v) => emitVid(vid.copyWith(cameraFixed: v)),
          ),
          kit.clampedIntGroup(
            L10nKey.chatMediaFps,
            const [24, 30],
            vid.fps,
            _Field.fps,
            120,
            (n) => emitVid(vid.copyWith(fps: n)),
            label: (c) => kit.l10n.t(L10nKey.chatMediaFpsUnit, {'fps': '$c'}),
          ),
        ] else ...[
          kit.dropdown(
            L10nKey.chatMediaBackground,
            const ['transparent', 'opaque'],
            img.background,
            (c) => emitImg(img.copyWith(background: c)),
            label: (c) => kit.l10n.t(
              c == 'transparent'
                  ? L10nKey.chatMediaBgTransparent
                  : L10nKey.chatMediaBgOpaque,
            ),
          ),
          if (img.background == 'transparent')
            BistreSpacing.only(b: BistreSpacing.s8).pad(
              InkText.caption(
                kit.l10n.t(L10nKey.chatMediaTransparentPngNote),
                color: theme.accentBrass,
              ),
            ),
          kit.clampedIntGroup(
            L10nKey.chatMediaCount,
            const [1, 2, 3, 4],
            img.count,
            _Field.count,
            10,
            (n) => emitImg(img.copyWith(count: n)),
          ),
        ],
        kit.triBool(
          L10nKey.chatMediaWatermark,
          isVid ? vid.watermark : img.watermark,
          (v) => isVid
              ? emitVid(vid.copyWith(watermark: v))
              : emitImg(img.copyWith(watermark: v)),
        ),
        if (!isVid)
          kit.dropdown(
            L10nKey.chatMediaModeration,
            const ['low'],
            img.moderation,
            (c) => emitImg(img.copyWith(moderation: c)),
            label: (_) => kit.l10n.t(L10nKey.chatEffortLow),
          ),
        kit.labeledField(
          L10nKey.chatMediaSeed,
          _Field.seed,
          L10nKey.chatMediaSeedPlaceholder,
          (s) {
            final p = switch (int.tryParse(s)) {
              final n? when n >= 0 => n,
              _ => null,
            };
            isVid
                ? emitVid(vid.copyWith(seed: p))
                : emitImg(img.copyWith(seed: p));
          },
        ),
        kit.labeledField(
          L10nKey.chatMediaNegativePrompt,
          _Field.neg,
          L10nKey.chatMediaNegativePromptPlaceholder,
          (s) => isVid
              ? emitVid(vid.copyWith(negativePrompt: nonEmptyOrNull(s)))
              : emitImg(img.copyWith(negativePrompt: nonEmptyOrNull(s))),
        ),
      ]),
    ]);
  }

  Widget _buildAudioControls(
    BistreThemeData theme,
    MediaOptionFormKit<_Field> kit,
  ) {
    final aud = widget.value.audio;
    void emit(AudioMediaOptions next) =>
        widget.onChanged(widget.value.copyWith(audio: next));
    return bistreColumn([
      kit.labeledField(
        L10nKey.chatMediaVoice,
        _Field.voice,
        L10nKey.chatMediaVoicePlaceholder,
        (s) => emit(aud.copyWith(voice: nonEmptyOrNull(s))),
      ),
      kit.dropdown<String>(
        L10nKey.chatMediaOutputFormat,
        kAudioFormats,
        aud.outputFormat,
        (c) => emit(aud.copyWith(outputFormat: c)),
        label: (c) => c.toUpperCase(),
      ),
      kit.dropdown<int>(
        L10nKey.chatMediaSpeed,
        kSpeedPresetsMilli,
        aud.speedMilli,
        (c) => emit(aud.copyWith(speedMilli: c)),
        label: formatSpeedMilli,
        customRow: kit.applyRow(
          _Field.speed,
          L10nKey.chatMediaSpeed,
          (s) => emit(aud.copyWith(speedMilli: parseAudioSpeedMilli(s))),
        ),
      ),
      _moreDisclosure(theme, kit.l10n, [
        kit.labeledField(
          L10nKey.chatMediaInstructions,
          _Field.instr,
          L10nKey.chatMediaInstructionsPlaceholder,
          (s) => emit(aud.copyWith(instructions: nonEmptyOrNull(s))),
          maxLines: 2,
        ),
        kit.labeledField(
          L10nKey.chatMediaLength,
          _Field.dur,
          L10nKey.chatMediaCustomLengthPlaceholder,
          (s) => emit(aud.copyWith(durationS: parsePositiveClamped(s, 300))),
        ),
      ]),
    ]);
  }
}
