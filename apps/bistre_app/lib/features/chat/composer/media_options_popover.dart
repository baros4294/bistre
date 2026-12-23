import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'media_options_control.dart';

final _kDefaultImageRatios = '1:1 16:9 9:16 4:3 3:4 3:2 2:3 21:9'.split(' ');
final _kDefaultImageSizes = '1K 2K 4K 1024x1024 1536x1024 1024x1536'.split(' ');
const _kDefaultVideoRatios = ['16:9', '9:16', '1:1', '4:3', '3:4', '21:9'];
const _kDefaultVideoSizes = ['480p', '720p', '1080p', '4k'];
const _kDefaultVideoDurations = [4, 5, 8, 10, 15];
const _kSpeedPresetsMilli = [750, 1000, 1250, 1500, 2000];
const _kImageFormats = ['png', 'webp', 'jpeg'];
const _kAudioFormats = ['wav', 'mp3', 'flac', 'opus', 'aac'];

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

enum _Field { ratio, size, dur, count, fps, seed, neg, voice, speed, instr }

class _MediaOptionsPopoverBodyState extends State<MediaOptionsPopoverBody> {
  final Map<_Field, (TextEditingController, FocusNode)> _fields = {
    for (final key in _Field.values)
      key: (TextEditingController(), FocusNode()),
  };

  bool _moreOpen = false;

  BistreLocalizationController get _l => BistreLocalizations.of(context);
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

  void _syncField(_Field field, String next) {
    final (ctrl, focus) = _fields[field]!;
    if (!focus.hasFocus && !isImeComposing(ctrl.value) && ctrl.text != next) {
      ctrl.text = next;
    }
  }

  void _syncControllersFromValue() {
    final v = widget.value, sp = v.audio.speedMilli;
    final pairs = switch (_kind) {
      MediaControlKind.image => [
        (_Field.ratio, v.image.aspectRatio),
        (_Field.size, v.image.resolution),
        (_Field.count, v.image.count?.toString()),
        (_Field.seed, v.image.seed?.toString()),
        (_Field.neg, v.image.negativePrompt),
      ],
      MediaControlKind.video => [
        (_Field.ratio, v.video.aspectRatio),
        (_Field.size, v.video.resolution),
        (_Field.dur, v.video.durationS?.toString()),
        (_Field.fps, v.video.fps?.toString()),
        (_Field.seed, v.video.seed?.toString()),
        (_Field.neg, v.video.negativePrompt),
      ],
      MediaControlKind.audio => [
        (_Field.voice, v.audio.voice),
        (_Field.speed, sp == null ? null : '${sp / 1000.0}'),
        (_Field.instr, v.audio.instructions),
        (_Field.dur, v.audio.durationS?.toString()),
      ],
    };
    for (final (f, val) in pairs) {
      _syncField(f, val ?? '');
    }
  }

  int? _parsePositiveClamped(String s, int max) => switch (int.tryParse(s)) {
    final p? when p >= 1 => p.clamp(1, max),
    _ => null,
  };

  void _resetActive() {
    final v = widget.value;
    widget.onChanged(switch (_kind) {
      MediaControlKind.image => v.copyWith(image: const ImageMediaOptions()),
      MediaControlKind.video => v.copyWith(video: const VideoMediaOptions()),
      MediaControlKind.audio => v.copyWith(audio: const AudioMediaOptions()),
    });
  }

  List<T> _or<T>(List<T> a, List<T> b) => a.isNotEmpty ? a : b;

  Widget _col(List<Widget> children) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: children,
  );

  @override
  Widget build(BuildContext context) {
    final l = _l;
    return SingleChildScrollView(
      child: _col([
        if (widget.value.hasActiveFor(widget.info))
          BistreSpacing.only(b: BistreSpacing.s8).pad(
            EngravedButton(
              label: l.t(L10nKey.chatMediaReset),
              compact: true,
              onPressed: _resetActive,
            ).align(AlignmentDirectional.centerEnd),
          ),
        switch (_kind) {
          MediaControlKind.image => _buildImageControls(
            BistreTheme.of(context),
          ),
          MediaControlKind.video => _buildVideoControls(),
          MediaControlKind.audio => _buildAudioControls(),
        },
        const SizedBox(height: BistreSpacing.s8),
        InkText.caption(l.t(L10nKey.chatMediaHint)),
      ]),
    );
  }

  List<Widget> _buildShapeAndSizeGroups(
    List<String> defaultRatios,
    List<String> defaultSizes,
    String? aspectRatio,
    String? resolution,
    ValueChanged<String?> onAspectRatio,
    ValueChanged<String?> onResolution,
  ) => [
    _chipGroup<String>(
      L10nKey.chatMediaShape,
      _or(widget.info.aspectRatios, defaultRatios),
      aspectRatio,
      (c) => c,
      onAspectRatio,
      leading: (c) =>
          aspectOf(c) == null ? null : MediaShapeGlyph(aspect: aspectOf(c)!),
      customRow: _customApplyRow(
        _Field.ratio,
        L10nKey.chatMediaCustomShapePlaceholder,
        (s) => onAspectRatio(s.isEmpty ? null : s),
      ),
    ),
    _chipGroup<String>(
      L10nKey.chatMediaSize,
      _or(widget.info.resolutions, defaultSizes),
      resolution,
      (c) => c,
      onResolution,
      customRow: _customApplyRow(
        _Field.size,
        L10nKey.chatMediaCustomSizePlaceholder,
        (s) => onResolution(s.isEmpty ? null : s),
      ),
    ),
  ];

  List<Widget> _buildSeedAndNegativeFields(
    ValueChanged<int?> onSeed,
    ValueChanged<String?> onNegativePrompt,
  ) => [
    _labeledCustomField(
      L10nKey.chatMediaSeed,
      _Field.seed,
      L10nKey.chatMediaSeedPlaceholder,
      (s) {
        final p = int.tryParse(s);
        onSeed(p == null || p < 0 ? null : p);
      },
    ),
    _labeledCustomField(
      L10nKey.chatMediaNegativePrompt,
      _Field.neg,
      L10nKey.chatMediaNegativePromptPlaceholder,
      (s) => onNegativePrompt(s.isEmpty ? null : s),
    ),
  ];

  Widget _buildImageControls(BistreThemeData theme) {
    final img = widget.value.image, l = _l;
    void emit(ImageMediaOptions n) =>
        widget.onChanged(widget.value.copyWith(image: n));
    const qKeys = {
      'low': L10nKey.chatEffortLow,
      'medium': L10nKey.chatEffortMedium,
      'high': L10nKey.chatEffortHigh,
      'xhigh': L10nKey.chatEffortExtra,
      'max': L10nKey.chatEffortMax,
    };
    return _col([
      ..._buildShapeAndSizeGroups(
        _kDefaultImageRatios,
        _kDefaultImageSizes,
        img.aspectRatio,
        img.resolution,
        (c) => emit(img.copyWith(aspectRatio: c, clearAspectRatio: c == null)),
        (c) => emit(img.copyWith(resolution: c, clearResolution: c == null)),
      ),
      _chipGroup<String>(
        L10nKey.chatMediaQuality,
        qKeys.keys.toList(),
        img.quality,
        (c) => qKeys[c] == null ? c : l.t(qKeys[c]!),
        (c) => emit(img.copyWith(quality: c, clearQuality: c == null)),
      ),
      _chipGroup<String>(
        L10nKey.chatMediaOutputFormat,
        _kImageFormats,
        img.outputFormat,
        (c) => c.toUpperCase(),
        (c) =>
            emit(img.copyWith(outputFormat: c, clearOutputFormat: c == null)),
      ),
      _moreDisclosure([
        _chipGroup<String>(
          L10nKey.chatMediaBackground,
          const ['transparent', 'opaque'],
          img.background,
          (c) => l.t(
            c == 'transparent'
                ? L10nKey.chatMediaBgTransparent
                : L10nKey.chatMediaBgOpaque,
          ),
          (c) => emit(img.copyWith(background: c, clearBackground: c == null)),
        ),
        if (img.background == 'transparent')
          BistreSpacing.only(b: BistreSpacing.s8).pad(
            InkText.caption(
              l.t(L10nKey.chatMediaTransparentPngNote),
              color: theme.accentBrass,
            ),
          ),
        _clampedIntGroup(
          L10nKey.chatMediaCount,
          const [1, 2, 3, 4],
          img.count,
          (c) => '$c',
          _Field.count,
          L10nKey.chatMediaCount,
          10,
          (n) => emit(img.copyWith(count: n, clearCount: n == null)),
        ),
        _triBoolGroup(
          L10nKey.chatMediaWatermark,
          img.watermark,
          (v) => emit(img.copyWith(watermark: v, clearWatermark: v == null)),
        ),
        _chipGroup<String>(
          L10nKey.chatMediaModeration,
          const ['low'],
          img.moderation,
          (c) => l.t(L10nKey.chatEffortLow),
          (c) => emit(img.copyWith(moderation: c, clearModeration: c == null)),
        ),
        ..._buildSeedAndNegativeFields(
          (v) => emit(img.copyWith(seed: v, clearSeed: v == null)),
          (v) => emit(
            img.copyWith(negativePrompt: v, clearNegativePrompt: v == null),
          ),
        ),
      ]),
    ]);
  }

  Widget _buildVideoControls() {
    final vid = widget.value.video, l = _l;
    void emit(VideoMediaOptions n) =>
        widget.onChanged(widget.value.copyWith(video: n));
    return _col([
      ..._buildShapeAndSizeGroups(
        _kDefaultVideoRatios,
        _kDefaultVideoSizes,
        vid.aspectRatio,
        vid.resolution,
        (c) => emit(vid.copyWith(aspectRatio: c, clearAspectRatio: c == null)),
        (c) => emit(vid.copyWith(resolution: c, clearResolution: c == null)),
      ),
      _clampedIntGroup(
        L10nKey.chatMediaLength,
        _or(widget.info.durationsS, _kDefaultVideoDurations),
        vid.durationS,
        (c) => l.t(L10nKey.chatMediaSeconds, {'seconds': '$c'}),
        _Field.dur,
        L10nKey.chatMediaCustomLengthPlaceholder,
        120,
        (n) => emit(vid.copyWith(durationS: n, clearDurationS: n == null)),
      ),
      _triBoolGroup(
        L10nKey.chatMediaGenerateAudio,
        vid.generateAudio,
        (v) =>
            emit(vid.copyWith(generateAudio: v, clearGenerateAudio: v == null)),
      ),
      _moreDisclosure([
        _triBoolGroup(
          L10nKey.chatMediaCameraFixed,
          vid.cameraFixed,
          (v) =>
              emit(vid.copyWith(cameraFixed: v, clearCameraFixed: v == null)),
        ),
        _clampedIntGroup(
          L10nKey.chatMediaFps,
          const [24, 30],
          vid.fps,
          (c) => l.t(L10nKey.chatMediaFpsUnit, {'fps': '$c'}),
          _Field.fps,
          L10nKey.chatMediaFps,
          120,
          (n) => emit(vid.copyWith(fps: n, clearFps: n == null)),
        ),
        _triBoolGroup(
          L10nKey.chatMediaWatermark,
          vid.watermark,
          (v) => emit(vid.copyWith(watermark: v, clearWatermark: v == null)),
        ),
        ..._buildSeedAndNegativeFields(
          (v) => emit(vid.copyWith(seed: v, clearSeed: v == null)),
          (v) => emit(
            vid.copyWith(negativePrompt: v, clearNegativePrompt: v == null),
          ),
        ),
      ]),
    ]);
  }

  Widget _buildAudioControls() {
    final aud = widget.value.audio;
    void emit(AudioMediaOptions n) =>
        widget.onChanged(widget.value.copyWith(audio: n));
    return _col([
      _labeledCustomField(
        L10nKey.chatMediaVoice,
        _Field.voice,
        L10nKey.chatMediaVoicePlaceholder,
        (s) => emit(aud.copyWith(voice: s, clearVoice: s.isEmpty)),
      ),
      _chipGroup<String>(
        L10nKey.chatMediaOutputFormat,
        _kAudioFormats,
        aud.outputFormat,
        (c) => c.toUpperCase(),
        (c) =>
            emit(aud.copyWith(outputFormat: c, clearOutputFormat: c == null)),
      ),
      _chipGroup<int>(
        L10nKey.chatMediaSpeed,
        _kSpeedPresetsMilli,
        aud.speedMilli,
        formatSpeedMilli,
        (c) => emit(aud.copyWith(speedMilli: c, clearSpeedMilli: c == null)),
        customRow: _customApplyRow(_Field.speed, L10nKey.chatMediaSpeed, (s) {
          final m = parseAudioSpeedMilli(s);
          emit(aud.copyWith(speedMilli: m, clearSpeedMilli: m == null));
        }),
      ),
      _moreDisclosure([
        _labeledCustomField(
          L10nKey.chatMediaInstructions,
          _Field.instr,
          L10nKey.chatMediaInstructionsPlaceholder,
          (s) =>
              emit(aud.copyWith(instructions: s, clearInstructions: s.isEmpty)),
          maxLines: 2,
        ),
        _labeledCustomField(
          L10nKey.chatMediaLength,
          _Field.dur,
          L10nKey.chatMediaCustomLengthPlaceholder,
          (s) {
            final n = _parsePositiveClamped(s, 300);
            emit(aud.copyWith(durationS: n, clearDurationS: n == null));
          },
        ),
      ]),
    ]);
  }

  Widget _moreDisclosure(List<Widget> children) => _col([
    EngravedButton(
      label: _l.t(L10nKey.chatMediaMoreOptions),
      expanded: _moreOpen,
      compact: true,
      onPressed: () => setState(() => _moreOpen = !_moreOpen),
    ),
    DisclosureReveal(
      open: _moreOpen,
      child: BistreSpacing.only(t: BistreSpacing.s12).pad(_col(children)),
    ),
  ]);

  Widget _clampedIntGroup(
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
    customRow: _customApplyRow(
      field,
      placeholder,
      (s) => onSelect(_parsePositiveClamped(s, max)),
    ),
  );

  Widget _triBoolGroup(
    L10nKey title,
    bool? chosen,
    ValueChanged<bool?> onSelect,
  ) => _chipGroup<bool>(
    title,
    const [true, false],
    chosen,
    (b) => _l.t(b ? L10nKey.chatMediaOptionOn : L10nKey.chatMediaOptionOff),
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
  }) {
    final l = _l, opt = l.t(title);
    return _col([
      InkText.label(opt),
      const SizedBox(height: BistreSpacing.s4),
      Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          InkChip(
            label: l.t(L10nKey.chatMediaDefault),
            tooltip: l.t(L10nKey.chatMediaDefaultHint, {'option': opt}),
            selected: chosen == null,
            onSelected: () => onSelect(null),
          ),
          for (final c in choices)
            InkChip(
              label: label(c),
              tooltip: l.t(L10nKey.chatMediaChoiceHint, {
                'option': opt,
                'value': label(c),
              }),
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
    ]);
  }

  Widget _customApplyRow(
    _Field field,
    L10nKey placeholderKey,
    ValueChanged<String> onApply, {
    int maxLines = 1,
  }) {
    final (ctrl, focus) = _fields[field]!;
    final l = _l, ph = l.t(placeholderKey);
    return Row(
      spacing: BistreSpacing.s8,
      children: [
        QuillInput(
          controller: ctrl,
          focusNode: focus,
          placeholder: ph,
          semanticsLabel: ph,
          maxLines: maxLines,
          compact: true,
          submitOnEnter: maxLines == 1,
          onSubmitted: () => onApply(ctrl.text.trim()),
        ).exp,
        EngravedButton(
          label: l.t(L10nKey.chatThinkingCustomApply),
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
  }) => _col([
    InkText.label(_l.t(title)),
    const SizedBox(height: BistreSpacing.s4),
    _customApplyRow(field, placeholderKey, onApply, maxLines: maxLines),
    const SizedBox(height: BistreSpacing.s12),
  ]);
}
