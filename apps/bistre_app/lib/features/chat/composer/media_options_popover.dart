import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'media_options_control.dart';

const _kDefaultImageRatios = [
  '1:1',
  '16:9',
  '9:16',
  '4:3',
  '3:4',
  '3:2',
  '2:3',
  '21:9',
];
const _kDefaultImageSizes = [
  '1K',
  '2K',
  '4K',
  '1024x1024',
  '1536x1024',
  '1024x1536',
];
const _kDefaultVideoRatios = ['16:9', '9:16', '1:1', '4:3', '3:4', '21:9'];
const _kDefaultVideoSizes = ['480p', '720p', '1080p', '4k'];
const _kDefaultVideoDurations = [4, 5, 8, 10, 15];
const _kSpeedPresetsMilli = [750, 1000, 1250, 1500, 2000];
const _kImageFormats = ['png', 'webp', 'jpeg'];
const _kAudioFormats = ['wav', 'mp3', 'flac', 'opus', 'aac'];

enum _Field {
  ratio,
  size,
  duration,
  count,
  fps,
  seed,
  neg,
  voice,
  speed,
  instr,
}

/// Scrollable popover body rendering modality-scoped Image, Video, or Audio controls with
/// IME-safe custom text inputs and progressive disclosure (`DisclosureReveal`).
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

class _MediaOptionsPopoverBodyState extends State<MediaOptionsPopoverBody> {
  late final Map<_Field, TextEditingController> _ctrls = {
    for (final f in _Field.values) f: TextEditingController(),
  };
  late final Map<_Field, FocusNode> _focus = {
    for (final f in _Field.values) f: FocusNode(),
  };
  bool _moreOpen = false;

  MediaControlKind get _kind => mediaControlKindFor(widget.info);
  BistreLocalizationController get _l10n => BistreLocalizations.of(context);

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
    for (final n in [..._ctrls.values, ..._focus.values]) {
      n.dispose();
    }
    super.dispose();
  }

  void _sync(_Field field, String next) {
    final ctrl = _ctrls[field]!;
    if (_focus[field]!.hasFocus || isImeComposing(ctrl.value)) return;
    if (ctrl.text != next) ctrl.text = next;
  }

  void _syncControllersFromValue() {
    final v = widget.value;
    switch (_kind) {
      case MediaControlKind.image:
        _sync(_Field.ratio, v.image.aspectRatio ?? '');
        _sync(_Field.size, v.image.resolution ?? '');
        _sync(_Field.count, '${v.image.count ?? ''}');
        _sync(_Field.seed, '${v.image.seed ?? ''}');
        _sync(_Field.neg, v.image.negativePrompt ?? '');
      case MediaControlKind.video:
        _sync(_Field.ratio, v.video.aspectRatio ?? '');
        _sync(_Field.size, v.video.resolution ?? '');
        _sync(_Field.duration, '${v.video.durationS ?? ''}');
        _sync(_Field.fps, '${v.video.fps ?? ''}');
        _sync(_Field.seed, '${v.video.seed ?? ''}');
        _sync(_Field.neg, v.video.negativePrompt ?? '');
      case MediaControlKind.audio:
        _sync(_Field.voice, v.audio.voice ?? '');
        _sync(
          _Field.speed,
          v.audio.speedMilli == null ? '' : '${v.audio.speedMilli! / 1000.0}',
        );
        _sync(_Field.instr, v.audio.instructions ?? '');
        _sync(_Field.duration, '${v.audio.durationS ?? ''}');
    }
  }

  void _resetActive() => widget.onChanged(switch (_kind) {
    MediaControlKind.image => widget.value.copyWith(
      image: const ImageMediaOptions(),
    ),
    MediaControlKind.video => widget.value.copyWith(
      video: const VideoMediaOptions(),
    ),
    MediaControlKind.audio => widget.value.copyWith(
      audio: const AudioMediaOptions(),
    ),
  });

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.value.hasActiveFor(widget.info))
            Padding(
              padding: const EdgeInsetsDirectional.only(
                bottom: BistreSpacing.s8,
              ),
              child: Align(
                alignment: AlignmentDirectional.centerEnd,
                child: EngravedButton(
                  label: _l10n.t(L10nKey.chatMediaReset),
                  compact: true,
                  onPressed: _resetActive,
                ),
              ),
            ),
          switch (_kind) {
            MediaControlKind.image => _buildImageControls(theme),
            MediaControlKind.video => _buildVideoControls(),
            MediaControlKind.audio => _buildAudioControls(),
          },
          const SizedBox(height: BistreSpacing.s8),
          InkText(
            _l10n.t(L10nKey.chatMediaHint),
            role: InkTextRole.captionMeta,
            color: theme.inkMuted,
          ),
        ],
      ),
    );
  }

  Widget _ratioAndSizeGroup(
    L10nKey title,
    List<String> choices,
    String? chosen,
    _Field field,
    L10nKey placeholder,
    ValueChanged<String?> onSelect, {
    bool showShapeGlyph = false,
  }) => _chipGroup<String>(
    title,
    choices,
    chosen,
    (c) => c,
    onSelect,
    leading: showShapeGlyph
        ? (c) => switch (aspectOf(c)) {
            final r? => MediaShapeGlyph(aspect: r),
            null => null,
          }
        : null,
    customRow: _customApplyRow(
      field,
      placeholder,
      (s) => onSelect(s.isEmpty ? null : s),
    ),
  );

  List<Widget> _seedAndNegFields(
    ValueChanged<int?> onSeed,
    ValueChanged<String?> onNeg,
  ) => [
    _labeledCustomField(
      L10nKey.chatMediaSeed,
      _Field.seed,
      L10nKey.chatMediaSeedPlaceholder,
      (s) {
        final parsed = int.tryParse(s);
        onSeed(parsed == null || parsed < 0 ? null : parsed);
      },
    ),
    _labeledCustomField(
      L10nKey.chatMediaNegativePrompt,
      _Field.neg,
      L10nKey.chatMediaNegativePromptPlaceholder,
      (s) => onNeg(s.isEmpty ? null : s),
    ),
  ];

  Widget _buildImageControls(BistreThemeData theme) {
    final img = widget.value.image;
    void emit(ImageMediaOptions next) =>
        widget.onChanged(widget.value.copyWith(image: next));
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _ratioAndSizeGroup(
          L10nKey.chatMediaShape,
          widget.info.aspectRatios.isNotEmpty
              ? widget.info.aspectRatios
              : _kDefaultImageRatios,
          img.aspectRatio,
          _Field.ratio,
          L10nKey.chatMediaCustomShapePlaceholder,
          (c) => emit(img.copyWith(aspectRatio: c)),
          showShapeGlyph: true,
        ),
        _ratioAndSizeGroup(
          L10nKey.chatMediaSize,
          widget.info.resolutions.isNotEmpty
              ? widget.info.resolutions
              : _kDefaultImageSizes,
          img.resolution,
          _Field.size,
          L10nKey.chatMediaCustomSizePlaceholder,
          (c) => emit(img.copyWith(resolution: c)),
        ),
        _chipGroup<String>(
          L10nKey.chatMediaQuality,
          const ['low', 'medium', 'high', 'xhigh', 'max'],
          img.quality,
          _qualityLabel,
          (c) => emit(img.copyWith(quality: c)),
        ),
        _chipGroup<String>(
          L10nKey.chatMediaOutputFormat,
          _kImageFormats,
          img.outputFormat,
          (c) => c.toUpperCase(),
          (c) => emit(img.copyWith(outputFormat: c)),
        ),
        _moreDisclosure([
          _chipGroup<String>(
            L10nKey.chatMediaBackground,
            const ['transparent', 'opaque'],
            img.background,
            (c) => _l10n.t(
              c == 'transparent'
                  ? L10nKey.chatMediaBgTransparent
                  : L10nKey.chatMediaBgOpaque,
            ),
            (c) => emit(img.copyWith(background: c)),
          ),
          if (img.background == 'transparent')
            Padding(
              padding: const EdgeInsetsDirectional.only(
                bottom: BistreSpacing.s8,
              ),
              child: InkText(
                _l10n.t(L10nKey.chatMediaTransparentPngNote),
                role: InkTextRole.captionMeta,
                color: theme.accentBrass,
              ),
            ),
          _intRangeGroup(
            L10nKey.chatMediaCount,
            const [1, 2, 3, 4],
            img.count,
            (c) => '$c',
            _Field.count,
            L10nKey.chatMediaCount,
            10,
            (c) => emit(img.copyWith(count: c)),
          ),
          _triBoolGroup(
            L10nKey.chatMediaWatermark,
            img.watermark,
            (v) => emit(img.copyWith(watermark: v)),
          ),
          _chipGroup<String>(
            L10nKey.chatMediaModeration,
            const ['low'],
            img.moderation,
            (_) => _l10n.t(L10nKey.chatEffortLow),
            (c) => emit(img.copyWith(moderation: c)),
          ),
          ..._seedAndNegFields(
            (p) => emit(img.copyWith(seed: p)),
            (s) => emit(img.copyWith(negativePrompt: s)),
          ),
        ]),
      ],
    );
  }

  Widget _buildVideoControls() {
    final vid = widget.value.video;
    void emit(VideoMediaOptions next) =>
        widget.onChanged(widget.value.copyWith(video: next));
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _ratioAndSizeGroup(
          L10nKey.chatMediaShape,
          widget.info.aspectRatios.isNotEmpty
              ? widget.info.aspectRatios
              : _kDefaultVideoRatios,
          vid.aspectRatio,
          _Field.ratio,
          L10nKey.chatMediaCustomShapePlaceholder,
          (c) => emit(vid.copyWith(aspectRatio: c)),
          showShapeGlyph: true,
        ),
        _ratioAndSizeGroup(
          L10nKey.chatMediaSize,
          widget.info.resolutions.isNotEmpty
              ? widget.info.resolutions
              : _kDefaultVideoSizes,
          vid.resolution,
          _Field.size,
          L10nKey.chatMediaCustomSizePlaceholder,
          (c) => emit(vid.copyWith(resolution: c)),
        ),
        _intRangeGroup(
          L10nKey.chatMediaLength,
          widget.info.durationsS.isNotEmpty
              ? widget.info.durationsS
              : _kDefaultVideoDurations,
          vid.durationS,
          (c) => _l10n.t(L10nKey.chatMediaSeconds, {'seconds': '$c'}),
          _Field.duration,
          L10nKey.chatMediaCustomLengthPlaceholder,
          120,
          (c) => emit(vid.copyWith(durationS: c)),
        ),
        _triBoolGroup(
          L10nKey.chatMediaGenerateAudio,
          vid.generateAudio,
          (v) => emit(vid.copyWith(generateAudio: v)),
        ),
        _moreDisclosure([
          _triBoolGroup(
            L10nKey.chatMediaCameraFixed,
            vid.cameraFixed,
            (v) => emit(vid.copyWith(cameraFixed: v)),
          ),
          _intRangeGroup(
            L10nKey.chatMediaFps,
            const [24, 30],
            vid.fps,
            (c) => _l10n.t(L10nKey.chatMediaFpsUnit, {'fps': '$c'}),
            _Field.fps,
            L10nKey.chatMediaFps,
            120,
            (c) => emit(vid.copyWith(fps: c)),
          ),
          _triBoolGroup(
            L10nKey.chatMediaWatermark,
            vid.watermark,
            (v) => emit(vid.copyWith(watermark: v)),
          ),
          ..._seedAndNegFields(
            (p) => emit(vid.copyWith(seed: p)),
            (s) => emit(vid.copyWith(negativePrompt: s)),
          ),
        ]),
      ],
    );
  }

  Widget _buildAudioControls() {
    final aud = widget.value.audio;
    void emit(AudioMediaOptions next) =>
        widget.onChanged(widget.value.copyWith(audio: next));
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _labeledCustomField(
          L10nKey.chatMediaVoice,
          _Field.voice,
          L10nKey.chatMediaVoicePlaceholder,
          (s) => emit(aud.copyWith(voice: s.isEmpty ? null : s)),
        ),
        _chipGroup<String>(
          L10nKey.chatMediaOutputFormat,
          _kAudioFormats,
          aud.outputFormat,
          (c) => c.toUpperCase(),
          (c) => emit(aud.copyWith(outputFormat: c)),
        ),
        _chipGroup<int>(
          L10nKey.chatMediaSpeed,
          _kSpeedPresetsMilli,
          aud.speedMilli,
          formatSpeedMilli,
          (c) => emit(aud.copyWith(speedMilli: c)),
          customRow: _customApplyRow(
            _Field.speed,
            L10nKey.chatMediaSpeed,
            (s) => emit(aud.copyWith(speedMilli: parseAudioSpeedMilli(s))),
          ),
        ),
        _moreDisclosure([
          _labeledCustomField(
            L10nKey.chatMediaInstructions,
            _Field.instr,
            L10nKey.chatMediaInstructionsPlaceholder,
            (s) => emit(aud.copyWith(instructions: s.isEmpty ? null : s)),
            maxLines: 2,
          ),
          _labeledCustomField(
            L10nKey.chatMediaLength,
            _Field.duration,
            L10nKey.chatMediaCustomLengthPlaceholder,
            (s) {
              final parsed = int.tryParse(s);
              emit(
                aud.copyWith(
                  durationS: parsed == null || parsed < 1
                      ? null
                      : parsed.clamp(1, 300),
                ),
              );
            },
          ),
        ]),
      ],
    );
  }

  Widget _intRangeGroup(
    L10nKey title,
    List<int> choices,
    int? chosen,
    String Function(int) label,
    _Field field,
    L10nKey placeholder,
    int max,
    ValueChanged<int?> onSelect,
  ) => _chipGroup<int>(
    title,
    choices,
    chosen,
    label,
    onSelect,
    customRow: _customApplyRow(field, placeholder, (s) {
      final parsed = int.tryParse(s);
      onSelect(parsed == null || parsed < 1 ? null : parsed.clamp(1, max));
    }),
  );

  String _qualityLabel(String key) => switch (key) {
    'low' => _l10n.t(L10nKey.chatEffortLow),
    'medium' => _l10n.t(L10nKey.chatEffortMedium),
    'high' => _l10n.t(L10nKey.chatEffortHigh),
    'xhigh' => _l10n.t(L10nKey.chatEffortExtra),
    'max' => _l10n.t(L10nKey.chatEffortMax),
    _ => key,
  };

  Widget _moreDisclosure(List<Widget> children) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      EngravedButton(
        label: _l10n.t(L10nKey.chatMediaMoreOptions),
        compact: true,
        onPressed: () => setState(() => _moreOpen = !_moreOpen),
      ),
      DisclosureReveal(
        open: _moreOpen,
        child: Padding(
          padding: const EdgeInsetsDirectional.only(top: BistreSpacing.s12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: children,
          ),
        ),
      ),
    ],
  );

  Widget _triBoolGroup(
    L10nKey title,
    bool? chosen,
    ValueChanged<bool?> onSelect,
  ) => _chipGroup<bool>(
    title,
    const [true, false],
    chosen,
    (b) => _l10n.t(b ? L10nKey.chatMediaOptionOn : L10nKey.chatMediaOptionOff),
    onSelect,
  );

  Widget _chipGroup<T>(
    L10nKey title,
    List<T> choices,
    T? chosen,
    String Function(T) label,
    ValueChanged<T?> onSelect, {
    Widget? Function(T)? leading,
    Widget? customRow,
  }) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      InkText(_l10n.t(title), role: InkTextRole.labelStrong),
      const SizedBox(height: BistreSpacing.s4),
      Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          InkChip(
            label: _l10n.t(L10nKey.chatMediaDefault),
            selected: chosen == null,
            onSelected: () => onSelect(null),
          ),
          for (final c in choices)
            InkChip(
              label: label(c),
              leading: leading?.call(c),
              selected: c == chosen,
              onSelected: () => onSelect(c),
            ),
        ],
      ),
      if (customRow != null) ...[
        const SizedBox(height: BistreSpacing.s8),
        customRow,
      ],
      const SizedBox(height: BistreSpacing.s12),
    ],
  );

  Widget _customApplyRow(
    _Field field,
    L10nKey placeholderKey,
    ValueChanged<String> onApply, {
    int maxLines = 1,
  }) {
    final ctrl = _ctrls[field]!;
    return Row(
      children: [
        Expanded(
          child: QuillInput(
            controller: ctrl,
            focusNode: _focus[field]!,
            placeholder: _l10n.t(placeholderKey),
            maxLines: maxLines,
            compact: true,
            submitOnEnter: maxLines == 1,
            onSubmitted: () => onApply(ctrl.text.trim()),
          ),
        ),
        const SizedBox(width: BistreSpacing.s8),
        EngravedButton(
          label: _l10n.t(L10nKey.chatThinkingCustomApply),
          compact: true,
          onPressed: () => onApply(ctrl.text.trim()),
        ),
      ],
    );
  }

  Widget _labeledCustomField(
    L10nKey title,
    _Field field,
    L10nKey placeholderKey,
    ValueChanged<String> onApply, {
    int maxLines = 1,
  }) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      InkText(_l10n.t(title), role: InkTextRole.labelStrong),
      const SizedBox(height: BistreSpacing.s4),
      _customApplyRow(field, placeholderKey, onApply, maxLines: maxLines),
      const SizedBox(height: BistreSpacing.s12),
    ],
  );
}
