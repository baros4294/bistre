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

enum _MediaField {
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

class _MediaOptionsPopoverBodyState extends State<MediaOptionsPopoverBody> {
  late BistreLocalizationController _l;
  final Map<_MediaField, (TextEditingController, FocusNode)> _fields = {
    for (final key in _MediaField.values)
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

  void _syncField(_MediaField field, String next) {
    final (ctrl, focus) = _fields[field]!;
    if (focus.hasFocus || isImeComposing(ctrl.value)) return;
    if (ctrl.text != next) ctrl.text = next;
  }

  void _syncControllersFromValue() {
    final v = widget.value;
    switch (_kind) {
      case MediaControlKind.image:
        _syncField(_MediaField.ratio, v.image.aspectRatio ?? '');
        _syncField(_MediaField.size, v.image.resolution ?? '');
        _syncField(_MediaField.count, v.image.count?.toString() ?? '');
        _syncField(_MediaField.seed, v.image.seed?.toString() ?? '');
        _syncField(_MediaField.neg, v.image.negativePrompt ?? '');
      case MediaControlKind.video:
        _syncField(_MediaField.ratio, v.video.aspectRatio ?? '');
        _syncField(_MediaField.size, v.video.resolution ?? '');
        _syncField(_MediaField.duration, v.video.durationS?.toString() ?? '');
        _syncField(_MediaField.fps, v.video.fps?.toString() ?? '');
        _syncField(_MediaField.seed, v.video.seed?.toString() ?? '');
        _syncField(_MediaField.neg, v.video.negativePrompt ?? '');
      case MediaControlKind.audio:
        _syncField(_MediaField.voice, v.audio.voice ?? '');
        _syncField(
          _MediaField.speed,
          v.audio.speedMilli != null
              ? (v.audio.speedMilli! / 1000.0).toString()
              : '',
        );
        _syncField(_MediaField.instr, v.audio.instructions ?? '');
        _syncField(_MediaField.duration, v.audio.durationS?.toString() ?? '');
    }
  }

  int? _parsePositiveClamped(String s, int max) {
    final parsed = int.tryParse(s);
    return parsed == null || parsed < 1 ? null : parsed.clamp(1, max);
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

  Widget _col(List<Widget> children) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: children,
  );

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    _l = BistreLocalizations.of(context);
    final hasActive = widget.value.hasActiveFor(widget.info);
    return SingleChildScrollView(
      child: _col([
        if (hasActive)
          BistreSpacing.only(b: BistreSpacing.s8).pad(
            EngravedButton(
              label: _l.t(L10nKey.chatMediaReset),
              compact: true,
              onPressed: _resetActive,
            ).align(AlignmentDirectional.centerEnd),
          ),
        switch (_kind) {
          MediaControlKind.image => _buildImageControls(theme),
          MediaControlKind.video => _buildVideoControls(),
          MediaControlKind.audio => _buildAudioControls(),
        },
        const SizedBox(height: BistreSpacing.s8),
        InkText.caption(_l.t(L10nKey.chatMediaHint)),
      ]),
    );
  }

  List<Widget> _buildShapeAndSizeGroups({
    required List<String> ratios,
    required List<String> sizes,
    required String? aspectRatio,
    required String? resolution,
    required void Function(String? next) onAspectRatio,
    required void Function(String? next) onResolution,
  }) => <Widget>[
    _chipGroup<String>(
      L10nKey.chatMediaShape,
      ratios,
      aspectRatio,
      (c) => c,
      onAspectRatio,
      leading: (c) => switch (aspectOf(c)) {
        final r? => MediaShapeGlyph(aspect: r),
        null => null,
      },
      customRow: _customApplyRow(
        _MediaField.ratio,
        L10nKey.chatMediaCustomShapePlaceholder,
        (s) => onAspectRatio(s.isEmpty ? null : s),
      ),
    ),
    _chipGroup<String>(
      L10nKey.chatMediaSize,
      sizes,
      resolution,
      (c) => c,
      onResolution,
      customRow: _customApplyRow(
        _MediaField.size,
        L10nKey.chatMediaCustomSizePlaceholder,
        (s) => onResolution(s.isEmpty ? null : s),
      ),
    ),
  ];

  List<Widget> _buildSeedAndNegativeFields({
    required void Function(int? next) onSeed,
    required void Function(String? next) onNegativePrompt,
  }) => <Widget>[
    _labeledCustomField(
      L10nKey.chatMediaSeed,
      _MediaField.seed,
      L10nKey.chatMediaSeedPlaceholder,
      (s) {
        final parsed = int.tryParse(s);
        onSeed(parsed == null || parsed < 0 ? null : parsed);
      },
    ),
    _labeledCustomField(
      L10nKey.chatMediaNegativePrompt,
      _MediaField.neg,
      L10nKey.chatMediaNegativePromptPlaceholder,
      (s) => onNegativePrompt(s.isEmpty ? null : s),
    ),
  ];

  Widget _buildImageControls(BistreThemeData theme) {
    final img = widget.value.image;
    final ratios = widget.info.aspectRatios.isNotEmpty
        ? widget.info.aspectRatios
        : _kDefaultImageRatios;
    final sizes = widget.info.resolutions.isNotEmpty
        ? widget.info.resolutions
        : _kDefaultImageSizes;
    void emit(ImageMediaOptions next) =>
        widget.onChanged(widget.value.copyWith(image: next));

    return _col([
      ..._buildShapeAndSizeGroups(
        ratios: ratios,
        sizes: sizes,
        aspectRatio: img.aspectRatio,
        resolution: img.resolution,
        onAspectRatio: (c) =>
            emit(img.copyWith(aspectRatio: c, clearAspectRatio: c == null)),
        onResolution: (c) =>
            emit(img.copyWith(resolution: c, clearResolution: c == null)),
      ),
      _chipGroup<String>(
        L10nKey.chatMediaQuality,
        const <String>['low', 'medium', 'high', 'xhigh', 'max'],
        img.quality,
        _qualityLabel,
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
          const <String>['transparent', 'opaque'],
          img.background,
          (c) => _l.t(
            c == 'transparent'
                ? L10nKey.chatMediaBgTransparent
                : L10nKey.chatMediaBgOpaque,
          ),
          (c) => emit(img.copyWith(background: c, clearBackground: c == null)),
        ),
        if (img.background == 'transparent')
          BistreSpacing.only(b: BistreSpacing.s8).pad(
            InkText.caption(
              _l.t(L10nKey.chatMediaTransparentPngNote),
              color: theme.accentBrass,
            ),
          ),
        _clampedIntGroup(
          L10nKey.chatMediaCount,
          const <int>[1, 2, 3, 4],
          img.count,
          (c) => '$c',
          _MediaField.count,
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
          const <String>['low'],
          img.moderation,
          (c) => _l.t(L10nKey.chatEffortLow),
          (c) => emit(img.copyWith(moderation: c, clearModeration: c == null)),
        ),
        ..._buildSeedAndNegativeFields(
          onSeed: (v) => emit(img.copyWith(seed: v, clearSeed: v == null)),
          onNegativePrompt: (v) => emit(
            img.copyWith(negativePrompt: v, clearNegativePrompt: v == null),
          ),
        ),
      ]),
    ]);
  }

  Widget _buildVideoControls() {
    final vid = widget.value.video;
    final ratios = widget.info.aspectRatios.isNotEmpty
        ? widget.info.aspectRatios
        : _kDefaultVideoRatios;
    final sizes = widget.info.resolutions.isNotEmpty
        ? widget.info.resolutions
        : _kDefaultVideoSizes;
    final durations = widget.info.durationsS.isNotEmpty
        ? widget.info.durationsS
        : _kDefaultVideoDurations;
    void emit(VideoMediaOptions next) =>
        widget.onChanged(widget.value.copyWith(video: next));

    return _col([
      ..._buildShapeAndSizeGroups(
        ratios: ratios,
        sizes: sizes,
        aspectRatio: vid.aspectRatio,
        resolution: vid.resolution,
        onAspectRatio: (c) =>
            emit(vid.copyWith(aspectRatio: c, clearAspectRatio: c == null)),
        onResolution: (c) =>
            emit(vid.copyWith(resolution: c, clearResolution: c == null)),
      ),
      _clampedIntGroup(
        L10nKey.chatMediaLength,
        durations,
        vid.durationS,
        (c) => _l.t(L10nKey.chatMediaSeconds, {'seconds': '$c'}),
        _MediaField.duration,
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
          const <int>[24, 30],
          vid.fps,
          (c) => _l.t(L10nKey.chatMediaFpsUnit, {'fps': '$c'}),
          _MediaField.fps,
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
          onSeed: (v) => emit(vid.copyWith(seed: v, clearSeed: v == null)),
          onNegativePrompt: (v) => emit(
            vid.copyWith(negativePrompt: v, clearNegativePrompt: v == null),
          ),
        ),
      ]),
    ]);
  }

  Widget _buildAudioControls() {
    final aud = widget.value.audio;
    void emit(AudioMediaOptions next) =>
        widget.onChanged(widget.value.copyWith(audio: next));

    return _col([
      _labeledCustomField(
        L10nKey.chatMediaVoice,
        _MediaField.voice,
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
        customRow: _customApplyRow(_MediaField.speed, L10nKey.chatMediaSpeed, (
          s,
        ) {
          final milli = parseAudioSpeedMilli(s);
          emit(aud.copyWith(speedMilli: milli, clearSpeedMilli: milli == null));
        }),
      ),
      _moreDisclosure([
        _labeledCustomField(
          L10nKey.chatMediaInstructions,
          _MediaField.instr,
          L10nKey.chatMediaInstructionsPlaceholder,
          (s) =>
              emit(aud.copyWith(instructions: s, clearInstructions: s.isEmpty)),
          maxLines: 2,
        ),
        _labeledCustomField(
          L10nKey.chatMediaLength,
          _MediaField.duration,
          L10nKey.chatMediaCustomLengthPlaceholder,
          (s) {
            final n = _parsePositiveClamped(s, 300);
            emit(aud.copyWith(durationS: n, clearDurationS: n == null));
          },
        ),
      ]),
    ]);
  }

  String _qualityLabel(String key) => switch (key) {
    'low' => _l.t(L10nKey.chatEffortLow),
    'medium' => _l.t(L10nKey.chatEffortMedium),
    'high' => _l.t(L10nKey.chatEffortHigh),
    'xhigh' => _l.t(L10nKey.chatEffortExtra),
    'max' => _l.t(L10nKey.chatEffortMax),
    _ => key,
  };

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
    _MediaField field,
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
    const <bool>[true, false],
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
    final optionLabel = _l.t(title);
    return _col([
      InkText.label(optionLabel),
      const SizedBox(height: BistreSpacing.s4),
      Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          InkChip(
            label: _l.t(L10nKey.chatMediaDefault),
            tooltip: _l.t(L10nKey.chatMediaDefaultHint, {
              'option': optionLabel,
            }),
            selected: chosen == null,
            onSelected: () => onSelect(null),
          ),
          for (final c in choices)
            InkChip(
              label: label(c),
              tooltip: _l.t(L10nKey.chatMediaChoiceHint, {
                'option': optionLabel,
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
    _MediaField field,
    L10nKey placeholderKey,
    ValueChanged<String> onApply, {
    int maxLines = 1,
  }) {
    final (ctrl, focus) = _fields[field]!;
    return Row(
      spacing: BistreSpacing.s8,
      children: [
        QuillInput(
          controller: ctrl,
          focusNode: focus,
          placeholder: _l.t(placeholderKey),
          semanticsLabel: _l.t(placeholderKey),
          maxLines: maxLines,
          compact: true,
          submitOnEnter: maxLines == 1,
          onSubmitted: () => onApply(ctrl.text.trim()),
        ).exp,
        EngravedButton(
          label: _l.t(L10nKey.chatThinkingCustomApply),
          compact: true,
          onPressed: () => onApply(ctrl.text.trim()),
        ),
      ],
    );
  }

  Widget _labeledCustomField(
    L10nKey title,
    _MediaField field,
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
