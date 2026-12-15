import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'media_options_control.dart';

const List<String> _kDefaultImageRatios = <String>[
  '1:1',
  '16:9',
  '9:16',
  '4:3',
  '3:4',
  '3:2',
  '2:3',
  '21:9',
];
const List<String> _kDefaultImageSizes = <String>[
  '1K',
  '2K',
  '4K',
  '1024x1024',
  '1536x1024',
  '1024x1536',
];
const List<String> _kDefaultVideoRatios = <String>[
  '16:9',
  '9:16',
  '1:1',
  '4:3',
  '3:4',
  '21:9',
];
const List<String> _kDefaultVideoSizes = <String>[
  '480p',
  '720p',
  '1080p',
  '4k',
];
const List<int> _kDefaultVideoDurations = <int>[4, 5, 8, 10, 15];
const List<int> _kSpeedPresetsMilli = <int>[750, 1000, 1250, 1500, 2000];
const List<String> _kImageFormats = <String>['png', 'webp', 'jpeg'];
const List<String> _kAudioFormats = <String>[
  'wav',
  'mp3',
  'flac',
  'opus',
  'aac',
];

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
  final TextEditingController _ratioCtrl = TextEditingController();
  final TextEditingController _sizeCtrl = TextEditingController();
  final TextEditingController _durationCtrl = TextEditingController();
  final TextEditingController _countCtrl = TextEditingController();
  final TextEditingController _fpsCtrl = TextEditingController();
  final TextEditingController _seedCtrl = TextEditingController();
  final TextEditingController _negCtrl = TextEditingController();
  final TextEditingController _voiceCtrl = TextEditingController();
  final TextEditingController _speedCtrl = TextEditingController();
  final TextEditingController _instrCtrl = TextEditingController();

  final FocusNode _ratioFocus = FocusNode();
  final FocusNode _sizeFocus = FocusNode();
  final FocusNode _durationFocus = FocusNode();
  final FocusNode _countFocus = FocusNode();
  final FocusNode _fpsFocus = FocusNode();
  final FocusNode _seedFocus = FocusNode();
  final FocusNode _negFocus = FocusNode();
  final FocusNode _voiceFocus = FocusNode();
  final FocusNode _speedFocus = FocusNode();
  final FocusNode _instrFocus = FocusNode();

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
    for (final c in <TextEditingController>[
      _ratioCtrl,
      _sizeCtrl,
      _durationCtrl,
      _countCtrl,
      _fpsCtrl,
      _seedCtrl,
      _negCtrl,
      _voiceCtrl,
      _speedCtrl,
      _instrCtrl,
    ]) {
      c.dispose();
    }
    for (final f in <FocusNode>[
      _ratioFocus,
      _sizeFocus,
      _durationFocus,
      _countFocus,
      _fpsFocus,
      _seedFocus,
      _negFocus,
      _voiceFocus,
      _speedFocus,
      _instrFocus,
    ]) {
      f.dispose();
    }
    super.dispose();
  }

  void _syncField(TextEditingController ctrl, FocusNode focus, String next) {
    if (focus.hasFocus || ctrl.value.composing.isValid) return;
    if (ctrl.text != next) ctrl.text = next;
  }

  void _syncControllersFromValue() {
    final v = widget.value;
    switch (_kind) {
      case MediaControlKind.image:
        _syncField(_ratioCtrl, _ratioFocus, v.image.aspectRatio ?? '');
        _syncField(_sizeCtrl, _sizeFocus, v.image.resolution ?? '');
        _syncField(_countCtrl, _countFocus, v.image.count?.toString() ?? '');
        _syncField(_seedCtrl, _seedFocus, v.image.seed?.toString() ?? '');
        _syncField(_negCtrl, _negFocus, v.image.negativePrompt ?? '');
      case MediaControlKind.video:
        _syncField(_ratioCtrl, _ratioFocus, v.video.aspectRatio ?? '');
        _syncField(_sizeCtrl, _sizeFocus, v.video.resolution ?? '');
        _syncField(
          _durationCtrl,
          _durationFocus,
          v.video.durationS?.toString() ?? '',
        );
        _syncField(_fpsCtrl, _fpsFocus, v.video.fps?.toString() ?? '');
        _syncField(_seedCtrl, _seedFocus, v.video.seed?.toString() ?? '');
        _syncField(_negCtrl, _negFocus, v.video.negativePrompt ?? '');
      case MediaControlKind.audio:
        _syncField(_voiceCtrl, _voiceFocus, v.audio.voice ?? '');
        _syncField(
          _speedCtrl,
          _speedFocus,
          v.audio.speedMilli != null
              ? (v.audio.speedMilli! / 1000.0).toString()
              : '',
        );
        _syncField(_instrCtrl, _instrFocus, v.audio.instructions ?? '');
        _syncField(
          _durationCtrl,
          _durationFocus,
          v.audio.durationS?.toString() ?? '',
        );
    }
  }

  void _resetActive() {
    switch (_kind) {
      case MediaControlKind.image:
        widget.onChanged(
          widget.value.copyWith(image: const ImageMediaOptions()),
        );
      case MediaControlKind.video:
        widget.onChanged(
          widget.value.copyWith(video: const VideoMediaOptions()),
        );
      case MediaControlKind.audio:
        widget.onChanged(
          widget.value.copyWith(audio: const AudioMediaOptions()),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final l10n = BistreLocalizations.of(context);
    final hasActive = widget.value.hasActiveFor(widget.info);
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (hasActive)
            Padding(
              padding: const EdgeInsetsDirectional.only(
                bottom: BistreSpacing.s8,
              ),
              child: Align(
                alignment: AlignmentDirectional.centerEnd,
                child: EngravedButton(
                  label: l10n.t(L10nKey.chatMediaReset),
                  compact: true,
                  onPressed: _resetActive,
                ),
              ),
            ),
          switch (_kind) {
            MediaControlKind.image => _buildImageControls(theme, l10n),
            MediaControlKind.video => _buildVideoControls(theme, l10n),
            MediaControlKind.audio => _buildAudioControls(theme, l10n),
          },
          const SizedBox(height: BistreSpacing.s8),
          InkText(
            l10n.t(L10nKey.chatMediaHint),
            role: InkTextRole.captionMeta,
            color: theme.inkMuted,
          ),
        ],
      ),
    );
  }

  Widget _buildImageControls(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final img = widget.value.image;
    final ratios = widget.info.aspectRatios.isNotEmpty
        ? widget.info.aspectRatios
        : _kDefaultImageRatios;
    final sizes = widget.info.resolutions.isNotEmpty
        ? widget.info.resolutions
        : _kDefaultImageSizes;
    void emit(ImageMediaOptions next) =>
        widget.onChanged(widget.value.copyWith(image: next));

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _chipGroup<String>(
          l10n,
          L10nKey.chatMediaShape,
          ratios,
          img.aspectRatio,
          (c) => c,
          (c) => emit(
            c == null
                ? img.copyWith(clearAspectRatio: true)
                : img.copyWith(aspectRatio: c),
          ),
          leading: (c) => switch (aspectOf(c)) {
            final r? => MediaShapeGlyph(aspect: r),
            null => null,
          },
          customRow: _customApplyRow(
            l10n,
            _ratioCtrl,
            _ratioFocus,
            L10nKey.chatMediaCustomShapePlaceholder,
            (s) => emit(
              s.isEmpty
                  ? img.copyWith(clearAspectRatio: true)
                  : img.copyWith(aspectRatio: s),
            ),
          ),
        ),
        _chipGroup<String>(
          l10n,
          L10nKey.chatMediaSize,
          sizes,
          img.resolution,
          (c) => c,
          (c) => emit(
            c == null
                ? img.copyWith(clearResolution: true)
                : img.copyWith(resolution: c),
          ),
          customRow: _customApplyRow(
            l10n,
            _sizeCtrl,
            _sizeFocus,
            L10nKey.chatMediaCustomSizePlaceholder,
            (s) => emit(
              s.isEmpty
                  ? img.copyWith(clearResolution: true)
                  : img.copyWith(resolution: s),
            ),
          ),
        ),
        _chipGroup<String>(
          l10n,
          L10nKey.chatMediaQuality,
          const <String>['low', 'medium', 'high', 'xhigh', 'max'],
          img.quality,
          (c) => _qualityLabel(l10n, c),
          (c) => emit(
            c == null
                ? img.copyWith(clearQuality: true)
                : img.copyWith(quality: c),
          ),
        ),
        _chipGroup<String>(
          l10n,
          L10nKey.chatMediaOutputFormat,
          _kImageFormats,
          img.outputFormat,
          (c) => c.toUpperCase(),
          (c) => emit(
            c == null
                ? img.copyWith(clearOutputFormat: true)
                : img.copyWith(outputFormat: c),
          ),
        ),
        _moreDisclosure(
          theme,
          l10n,
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _chipGroup<String>(
                l10n,
                L10nKey.chatMediaBackground,
                const <String>['transparent', 'opaque'],
                img.background,
                (c) => l10n.t(
                  c == 'transparent'
                      ? L10nKey.chatMediaBgTransparent
                      : L10nKey.chatMediaBgOpaque,
                ),
                (c) => emit(
                  c == null
                      ? img.copyWith(clearBackground: true)
                      : img.copyWith(background: c),
                ),
              ),
              if (img.background == 'transparent')
                Padding(
                  padding: const EdgeInsetsDirectional.only(
                    bottom: BistreSpacing.s8,
                  ),
                  child: InkText(
                    l10n.t(L10nKey.chatMediaTransparentPngNote),
                    role: InkTextRole.captionMeta,
                    color: theme.accentBrass,
                  ),
                ),
              _chipGroup<int>(
                l10n,
                L10nKey.chatMediaCount,
                const <int>[1, 2, 3, 4],
                img.count,
                (c) => '$c',
                (c) => emit(
                  c == null
                      ? img.copyWith(clearCount: true)
                      : img.copyWith(count: c),
                ),
                customRow: _customApplyRow(
                  l10n,
                  _countCtrl,
                  _countFocus,
                  L10nKey.chatMediaCount,
                  (s) {
                    final parsed = int.tryParse(s);
                    emit(
                      parsed == null || parsed < 1
                          ? img.copyWith(clearCount: true)
                          : img.copyWith(count: parsed.clamp(1, 10)),
                    );
                  },
                ),
              ),
              _triBoolGroup(
                l10n,
                L10nKey.chatMediaWatermark,
                img.watermark,
                (v) => emit(
                  v == null
                      ? img.copyWith(clearWatermark: true)
                      : img.copyWith(watermark: v),
                ),
              ),
              _chipGroup<String>(
                l10n,
                L10nKey.chatMediaModeration,
                const <String>['low'],
                img.moderation,
                (c) => l10n.t(L10nKey.chatEffortLow),
                (c) => emit(
                  c == null
                      ? img.copyWith(clearModeration: true)
                      : img.copyWith(moderation: c),
                ),
              ),
              _labeledCustomField(
                l10n,
                L10nKey.chatMediaSeed,
                _seedCtrl,
                _seedFocus,
                L10nKey.chatMediaSeedPlaceholder,
                (s) {
                  final parsed = int.tryParse(s);
                  emit(
                    parsed == null || parsed < 0
                        ? img.copyWith(clearSeed: true)
                        : img.copyWith(seed: parsed),
                  );
                },
              ),
              _labeledCustomField(
                l10n,
                L10nKey.chatMediaNegativePrompt,
                _negCtrl,
                _negFocus,
                L10nKey.chatMediaNegativePromptPlaceholder,
                (s) => emit(
                  s.isEmpty
                      ? img.copyWith(clearNegativePrompt: true)
                      : img.copyWith(negativePrompt: s),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildVideoControls(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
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

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _chipGroup<String>(
          l10n,
          L10nKey.chatMediaShape,
          ratios,
          vid.aspectRatio,
          (c) => c,
          (c) => emit(
            c == null
                ? vid.copyWith(clearAspectRatio: true)
                : vid.copyWith(aspectRatio: c),
          ),
          leading: (c) => switch (aspectOf(c)) {
            final r? => MediaShapeGlyph(aspect: r),
            null => null,
          },
          customRow: _customApplyRow(
            l10n,
            _ratioCtrl,
            _ratioFocus,
            L10nKey.chatMediaCustomShapePlaceholder,
            (s) => emit(
              s.isEmpty
                  ? vid.copyWith(clearAspectRatio: true)
                  : vid.copyWith(aspectRatio: s),
            ),
          ),
        ),
        _chipGroup<String>(
          l10n,
          L10nKey.chatMediaSize,
          sizes,
          vid.resolution,
          (c) => c,
          (c) => emit(
            c == null
                ? vid.copyWith(clearResolution: true)
                : vid.copyWith(resolution: c),
          ),
          customRow: _customApplyRow(
            l10n,
            _sizeCtrl,
            _sizeFocus,
            L10nKey.chatMediaCustomSizePlaceholder,
            (s) => emit(
              s.isEmpty
                  ? vid.copyWith(clearResolution: true)
                  : vid.copyWith(resolution: s),
            ),
          ),
        ),
        _chipGroup<int>(
          l10n,
          L10nKey.chatMediaLength,
          durations,
          vid.durationS,
          (c) => l10n.t(L10nKey.chatMediaSeconds, <String, Object?>{
            'seconds': '$c',
          }),
          (c) => emit(
            c == null
                ? vid.copyWith(clearDurationS: true)
                : vid.copyWith(durationS: c),
          ),
          customRow: _customApplyRow(
            l10n,
            _durationCtrl,
            _durationFocus,
            L10nKey.chatMediaCustomLengthPlaceholder,
            (s) {
              final parsed = int.tryParse(s);
              emit(
                parsed == null || parsed < 1
                    ? vid.copyWith(clearDurationS: true)
                    : vid.copyWith(durationS: parsed.clamp(1, 120)),
              );
            },
          ),
        ),
        _triBoolGroup(
          l10n,
          L10nKey.chatMediaGenerateAudio,
          vid.generateAudio,
          (v) => emit(
            v == null
                ? vid.copyWith(clearGenerateAudio: true)
                : vid.copyWith(generateAudio: v),
          ),
        ),
        _moreDisclosure(
          theme,
          l10n,
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _triBoolGroup(
                l10n,
                L10nKey.chatMediaCameraFixed,
                vid.cameraFixed,
                (v) => emit(
                  v == null
                      ? vid.copyWith(clearCameraFixed: true)
                      : vid.copyWith(cameraFixed: v),
                ),
              ),
              _chipGroup<int>(
                l10n,
                L10nKey.chatMediaFps,
                const <int>[24, 30],
                vid.fps,
                (c) => l10n.t(L10nKey.chatMediaFpsUnit, <String, Object?>{
                  'fps': '$c',
                }),
                (c) => emit(
                  c == null
                      ? vid.copyWith(clearFps: true)
                      : vid.copyWith(fps: c),
                ),
                customRow: _customApplyRow(
                  l10n,
                  _fpsCtrl,
                  _fpsFocus,
                  L10nKey.chatMediaFps,
                  (s) {
                    final parsed = int.tryParse(s);
                    emit(
                      parsed == null || parsed < 1
                          ? vid.copyWith(clearFps: true)
                          : vid.copyWith(fps: parsed.clamp(1, 120)),
                    );
                  },
                ),
              ),
              _triBoolGroup(
                l10n,
                L10nKey.chatMediaWatermark,
                vid.watermark,
                (v) => emit(
                  v == null
                      ? vid.copyWith(clearWatermark: true)
                      : vid.copyWith(watermark: v),
                ),
              ),
              _labeledCustomField(
                l10n,
                L10nKey.chatMediaSeed,
                _seedCtrl,
                _seedFocus,
                L10nKey.chatMediaSeedPlaceholder,
                (s) {
                  final parsed = int.tryParse(s);
                  emit(
                    parsed == null || parsed < 0
                        ? vid.copyWith(clearSeed: true)
                        : vid.copyWith(seed: parsed),
                  );
                },
              ),
              _labeledCustomField(
                l10n,
                L10nKey.chatMediaNegativePrompt,
                _negCtrl,
                _negFocus,
                L10nKey.chatMediaNegativePromptPlaceholder,
                (s) => emit(
                  s.isEmpty
                      ? vid.copyWith(clearNegativePrompt: true)
                      : vid.copyWith(negativePrompt: s),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildAudioControls(
    BistreThemeData theme,
    BistreLocalizationController l10n,
  ) {
    final aud = widget.value.audio;
    void emit(AudioMediaOptions next) =>
        widget.onChanged(widget.value.copyWith(audio: next));

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _labeledCustomField(
          l10n,
          L10nKey.chatMediaVoice,
          _voiceCtrl,
          _voiceFocus,
          L10nKey.chatMediaVoicePlaceholder,
          (s) => emit(
            s.isEmpty ? aud.copyWith(clearVoice: true) : aud.copyWith(voice: s),
          ),
        ),
        _chipGroup<String>(
          l10n,
          L10nKey.chatMediaOutputFormat,
          _kAudioFormats,
          aud.outputFormat,
          (c) => c.toUpperCase(),
          (c) => emit(
            c == null
                ? aud.copyWith(clearOutputFormat: true)
                : aud.copyWith(outputFormat: c),
          ),
        ),
        _chipGroup<int>(
          l10n,
          L10nKey.chatMediaSpeed,
          _kSpeedPresetsMilli,
          aud.speedMilli,
          formatSpeedMilli,
          (c) => emit(
            c == null
                ? aud.copyWith(clearSpeedMilli: true)
                : aud.copyWith(speedMilli: c),
          ),
          customRow: _customApplyRow(
            l10n,
            _speedCtrl,
            _speedFocus,
            L10nKey.chatMediaSpeed,
            (s) {
              final parsed = double.tryParse(s);
              emit(
                parsed == null || parsed <= 0
                    ? aud.copyWith(clearSpeedMilli: true)
                    : aud.copyWith(
                        speedMilli: (parsed * 1000).round().clamp(250, 4000),
                      ),
              );
            },
          ),
        ),
        _moreDisclosure(
          theme,
          l10n,
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _labeledCustomField(
                l10n,
                L10nKey.chatMediaInstructions,
                _instrCtrl,
                _instrFocus,
                L10nKey.chatMediaInstructionsPlaceholder,
                (s) => emit(
                  s.isEmpty
                      ? aud.copyWith(clearInstructions: true)
                      : aud.copyWith(instructions: s),
                ),
                maxLines: 2,
              ),
              _labeledCustomField(
                l10n,
                L10nKey.chatMediaLength,
                _durationCtrl,
                _durationFocus,
                L10nKey.chatMediaCustomLengthPlaceholder,
                (s) {
                  final parsed = int.tryParse(s);
                  emit(
                    parsed == null || parsed < 1
                        ? aud.copyWith(clearDurationS: true)
                        : aud.copyWith(durationS: parsed.clamp(1, 300)),
                  );
                },
              ),
            ],
          ),
        ),
      ],
    );
  }

  String _qualityLabel(BistreLocalizationController l10n, String key) =>
      switch (key) {
        'low' => l10n.t(L10nKey.chatEffortLow),
        'medium' => l10n.t(L10nKey.chatEffortMedium),
        'high' => l10n.t(L10nKey.chatEffortHigh),
        'xhigh' => l10n.t(L10nKey.chatEffortExtra),
        'max' => l10n.t(L10nKey.chatEffortMax),
        _ => key,
      };

  Widget _moreDisclosure(
    BistreThemeData theme,
    BistreLocalizationController l10n,
    Widget child,
  ) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      EngravedButton(
        label: l10n.t(L10nKey.chatMediaMoreOptions),
        compact: true,
        onPressed: () => setState(() => _moreOpen = !_moreOpen),
      ),
      DisclosureReveal(
        open: _moreOpen,
        child: Padding(
          padding: const EdgeInsetsDirectional.only(top: BistreSpacing.s12),
          child: child,
        ),
      ),
    ],
  );

  Widget _triBoolGroup(
    BistreLocalizationController l10n,
    L10nKey title,
    bool? chosen,
    ValueChanged<bool?> onSelect,
  ) => _chipGroup<bool>(
    l10n,
    title,
    const <bool>[true, false],
    chosen,
    (b) => l10n.t(b ? L10nKey.chatMediaOptionOn : L10nKey.chatMediaOptionOff),
    onSelect,
  );

  Widget _chipGroup<T>(
    BistreLocalizationController l10n,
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
      InkText(l10n.t(title), role: InkTextRole.labelStrong),
      const SizedBox(height: BistreSpacing.s4),
      Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          InkChip(
            label: l10n.t(L10nKey.chatMediaDefault),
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
    BistreLocalizationController l10n,
    TextEditingController ctrl,
    FocusNode focus,
    L10nKey placeholderKey,
    ValueChanged<String> onApply, {
    int maxLines = 1,
  }) => Row(
    children: [
      Expanded(
        child: QuillInput(
          controller: ctrl,
          focusNode: focus,
          placeholder: l10n.t(placeholderKey),
          maxLines: maxLines,
          compact: true,
          submitOnEnter: maxLines == 1,
          onSubmitted: () => onApply(ctrl.text.trim()),
        ),
      ),
      const SizedBox(width: BistreSpacing.s8),
      EngravedButton(
        label: l10n.t(L10nKey.chatThinkingCustomApply),
        compact: true,
        onPressed: () => onApply(ctrl.text.trim()),
      ),
    ],
  );

  Widget _labeledCustomField(
    BistreLocalizationController l10n,
    L10nKey title,
    TextEditingController ctrl,
    FocusNode focus,
    L10nKey placeholderKey,
    ValueChanged<String> onApply, {
    int maxLines = 1,
  }) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      InkText(l10n.t(title), role: InkTextRole.labelStrong),
      const SizedBox(height: BistreSpacing.s4),
      _customApplyRow(
        l10n,
        ctrl,
        focus,
        placeholderKey,
        onApply,
        maxLines: maxLines,
      ),
      const SizedBox(height: BistreSpacing.s12),
    ],
  );
}
