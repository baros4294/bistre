import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_dropdown.dart';
import '../../../design/motion/disclosure_reveal.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import 'media_options_control.dart';
import 'thinking_control.dart';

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
    switch (_kind) {
      case MediaControlKind.image:
        _syncField(_Field.ratio, v.image.aspectRatio ?? '');
        _syncField(_Field.size, v.image.resolution ?? '');
        _syncField(_Field.count, v.image.count?.toString() ?? '');
        _syncField(_Field.seed, v.image.seed?.toString() ?? '');
        _syncField(_Field.neg, v.image.negativePrompt ?? '');
      case MediaControlKind.video:
        _syncField(_Field.ratio, v.video.aspectRatio ?? '');
        _syncField(_Field.size, v.video.resolution ?? '');
        _syncField(_Field.dur, v.video.durationS?.toString() ?? '');
        _syncField(_Field.fps, v.video.fps?.toString() ?? '');
        _syncField(_Field.seed, v.video.seed?.toString() ?? '');
        _syncField(_Field.neg, v.video.negativePrompt ?? '');
      case MediaControlKind.audio:
        _syncField(_Field.voice, v.audio.voice ?? '');
        _syncField(_Field.speed, sp == null ? '' : '${sp / 1000.0}');
        _syncField(_Field.instr, v.audio.instructions ?? '');
        _syncField(_Field.dur, v.audio.durationS?.toString() ?? '');
    }
  }

  int? _parsePositiveClamped(String s, int max) => switch (int.tryParse(s)) {
    final p? when p >= 1 => p.clamp(1, max),
    _ => null,
  };

  String? _nonEmpty(String s) => s.isEmpty ? null : s;

  void _resetActive() {
    final v = widget.value;
    widget.onChanged(switch (_kind) {
      MediaControlKind.image => v.copyWith(image: const ImageMediaOptions()),
      MediaControlKind.video => v.copyWith(video: const VideoMediaOptions()),
      MediaControlKind.audio => v.copyWith(audio: const AudioMediaOptions()),
    });
  }

  List<T> _orDefault<T>(List<T> values, List<T> fallback) =>
      values.isNotEmpty ? values : fallback;

  @override
  Widget build(BuildContext context) {
    final theme = BistreTheme.of(context);
    final hasActive = widget.value.hasActiveFor(widget.info);
    return SingleChildScrollView(
      child: bistreColumn([
        if (hasActive)
          BistreSpacing.only(b: BistreSpacing.s8).pad(
            EngravedButton(
              label: _l10n.t(L10nKey.chatMediaReset),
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
        InkText.caption(_l10n.t(L10nKey.chatMediaHint)),
      ]),
    );
  }

  Widget _buildVisualControls({
    required List<Widget> primary,
    required List<Widget> moreBeforeWatermark,
    List<Widget> moreAfterWatermark = const [],
  }) {
    final isVid = _kind == MediaControlKind.video;
    final img = widget.value.image, vid = widget.value.video;
    void patch(
      ImageMediaOptions Function(ImageMediaOptions) onImg,
      VideoMediaOptions Function(VideoMediaOptions) onVid,
    ) => widget.onChanged(
      isVid
          ? widget.value.copyWith(video: onVid(vid))
          : widget.value.copyWith(image: onImg(img)),
    );
    void onRatio(String? c) => patch(
      (x) => x.copyWith(aspectRatio: c),
      (x) => x.copyWith(aspectRatio: c),
    );
    void onRes(String? c) => patch(
      (x) => x.copyWith(resolution: c),
      (x) => x.copyWith(resolution: c),
    );
    return bistreColumn([
      _chipGroup<String>(
        L10nKey.chatMediaShape,
        _orDefault(
          widget.info.aspectRatios,
          isVid ? _kDefaultVideoRatios : _kDefaultImageRatios,
        ),
        isVid ? vid.aspectRatio : img.aspectRatio,
        onRatio,
        leading: (c) => switch (aspectOf(c)) {
          final r? => MediaShapeGlyph(aspect: r),
          null => null,
        },
        customRow: _customApplyRow(
          _Field.ratio,
          L10nKey.chatMediaCustomShapePlaceholder,
          (s) => onRatio(_nonEmpty(s)),
        ),
      ),
      _chipGroup<String>(
        L10nKey.chatMediaSize,
        _orDefault(
          widget.info.resolutions,
          isVid ? _kDefaultVideoSizes : _kDefaultImageSizes,
        ),
        isVid ? vid.resolution : img.resolution,
        onRes,
        customRow: _customApplyRow(
          _Field.size,
          L10nKey.chatMediaCustomSizePlaceholder,
          (s) => onRes(_nonEmpty(s)),
        ),
      ),
      ...primary,
      _moreDisclosure([
        ...moreBeforeWatermark,
        _triBoolGroup(
          L10nKey.chatMediaWatermark,
          isVid ? vid.watermark : img.watermark,
          (v) => patch(
            (x) => x.copyWith(watermark: v),
            (x) => x.copyWith(watermark: v),
          ),
        ),
        ...moreAfterWatermark,
        _labeledCustomField(
          L10nKey.chatMediaSeed,
          _Field.seed,
          L10nKey.chatMediaSeedPlaceholder,
          (s) {
            final p = switch (int.tryParse(s)) {
              final n? when n >= 0 => n,
              _ => null,
            };
            patch((x) => x.copyWith(seed: p), (x) => x.copyWith(seed: p));
          },
        ),
        _labeledCustomField(
          L10nKey.chatMediaNegativePrompt,
          _Field.neg,
          L10nKey.chatMediaNegativePromptPlaceholder,
          (s) => patch(
            (x) => x.copyWith(negativePrompt: _nonEmpty(s)),
            (x) => x.copyWith(negativePrompt: _nonEmpty(s)),
          ),
        ),
      ]),
    ]);
  }

  Widget _buildImageControls(BistreThemeData theme) {
    final img = widget.value.image;
    void emit(ImageMediaOptions next) =>
        widget.onChanged(widget.value.copyWith(image: next));

    return _buildVisualControls(
      primary: [
        _chipGroup<String>(
          L10nKey.chatMediaQuality,
          const ['low', 'medium', 'high', 'xhigh', 'max'],
          img.quality,
          (c) => emit(img.copyWith(quality: c)),
          label: (c) => thinkingDisplayLabel(_l10n, c),
        ),
        _chipGroup<String>(
          L10nKey.chatMediaOutputFormat,
          _kImageFormats,
          img.outputFormat,
          (c) => emit(img.copyWith(outputFormat: c)),
          label: (c) => c.toUpperCase(),
        ),
      ],
      moreBeforeWatermark: [
        _chipGroup<String>(
          L10nKey.chatMediaBackground,
          const ['transparent', 'opaque'],
          img.background,
          (c) => emit(img.copyWith(background: c)),
          label: (c) => _l10n.t(
            c == 'transparent'
                ? L10nKey.chatMediaBgTransparent
                : L10nKey.chatMediaBgOpaque,
          ),
        ),
        if (img.background == 'transparent')
          BistreSpacing.only(b: BistreSpacing.s8).pad(
            InkText.caption(
              _l10n.t(L10nKey.chatMediaTransparentPngNote),
              color: theme.accentBrass,
            ),
          ),
        _clampedIntGroup(
          L10nKey.chatMediaCount,
          const [1, 2, 3, 4],
          img.count,
          _Field.count,
          10,
          (n) => emit(img.copyWith(count: n)),
        ),
      ],
      moreAfterWatermark: [
        _chipGroup<String>(
          L10nKey.chatMediaModeration,
          const ['low'],
          img.moderation,
          (c) => emit(img.copyWith(moderation: c)),
          label: (_) => _l10n.t(L10nKey.chatEffortLow),
        ),
      ],
    );
  }

  Widget _buildVideoControls() {
    final vid = widget.value.video;
    void emit(VideoMediaOptions next) =>
        widget.onChanged(widget.value.copyWith(video: next));

    return _buildVisualControls(
      primary: [
        _clampedIntGroup(
          L10nKey.chatMediaLength,
          _orDefault(widget.info.durationsS, _kDefaultVideoDurations),
          vid.durationS,
          _Field.dur,
          120,
          (n) => emit(vid.copyWith(durationS: n)),
          label: (c) => _l10n.t(L10nKey.chatMediaSeconds, {'seconds': '$c'}),
          placeholder: L10nKey.chatMediaCustomLengthPlaceholder,
        ),
        _triBoolGroup(
          L10nKey.chatMediaGenerateAudio,
          vid.generateAudio,
          (v) => emit(vid.copyWith(generateAudio: v)),
        ),
      ],
      moreBeforeWatermark: [
        _triBoolGroup(
          L10nKey.chatMediaCameraFixed,
          vid.cameraFixed,
          (v) => emit(vid.copyWith(cameraFixed: v)),
        ),
        _clampedIntGroup(
          L10nKey.chatMediaFps,
          const [24, 30],
          vid.fps,
          _Field.fps,
          120,
          (n) => emit(vid.copyWith(fps: n)),
          label: (c) => _l10n.t(L10nKey.chatMediaFpsUnit, {'fps': '$c'}),
        ),
      ],
    );
  }

  Widget _buildAudioControls() {
    final aud = widget.value.audio;
    void emit(AudioMediaOptions next) =>
        widget.onChanged(widget.value.copyWith(audio: next));

    return bistreColumn([
      _labeledCustomField(
        L10nKey.chatMediaVoice,
        _Field.voice,
        L10nKey.chatMediaVoicePlaceholder,
        (s) => emit(aud.copyWith(voice: _nonEmpty(s))),
      ),
      _chipGroup<String>(
        L10nKey.chatMediaOutputFormat,
        _kAudioFormats,
        aud.outputFormat,
        (c) => emit(aud.copyWith(outputFormat: c)),
        label: (c) => c.toUpperCase(),
      ),
      _chipGroup<int>(
        L10nKey.chatMediaSpeed,
        _kSpeedPresetsMilli,
        aud.speedMilli,
        (c) => emit(aud.copyWith(speedMilli: c)),
        label: formatSpeedMilli,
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
          (s) => emit(aud.copyWith(instructions: _nonEmpty(s))),
          maxLines: 2,
        ),
        _labeledCustomField(
          L10nKey.chatMediaLength,
          _Field.dur,
          L10nKey.chatMediaCustomLengthPlaceholder,
          (s) => emit(aud.copyWith(durationS: _parsePositiveClamped(s, 300))),
        ),
      ]),
    ]);
  }

  Widget _moreDisclosure(List<Widget> children) => bistreColumn([
    EngravedButton(
      label: _l10n.t(L10nKey.chatMediaMoreOptions),
      expanded: _moreOpen,
      compact: true,
      onPressed: () => setState(() => _moreOpen = !_moreOpen),
    ),
    DisclosureReveal(
      open: _moreOpen,
      child: BistreSpacing.only(t: BistreSpacing.s12)
          .pad(bistreColumn(children)),
    ),
  ]);

  Widget _clampedIntGroup(
    L10nKey title,
    List<int> choices,
    int? chosen,
    _Field field,
    int max,
    ValueChanged<int?> onSelect, {
    String Function(int)? label,
    L10nKey? placeholder,
  }) => _chipGroup<int>(
    title,
    choices,
    chosen,
    onSelect,
    label: label,
    customRow: _customApplyRow(
      field,
      placeholder ?? title,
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
    onSelect,
    label: (b) =>
        _l10n.t(b ? L10nKey.chatMediaOptionOn : L10nKey.chatMediaOptionOff),
  );

  Widget _chipGroup<T>(
    L10nKey title,
    List<T> choices,
    T? chosen,
    ValueChanged<T?> onSelect, {
    String Function(T)? label,
    Widget? Function(T)? leading,
    Widget? customRow,
  }) {
    final optionLabel = _l10n.t(title);
    String fmt(T c) => label != null ? label(c) : '$c';
    final useDropdown = choices.length > 3;
    return BistreSpacing.only(b: BistreSpacing.s12).pad(
      bistreColumn([
        InkText.label(optionLabel, isHeader: true),
        if (useDropdown)
          BistreDropdown<T?>(
            expand: true,
            alignStart: true,
            formField: true,
            searchable: true,
            reduceMotionOverride: widget.reduceMotionOverride,
            semanticsLabel: optionLabel,
            selected: chosen,
            onSelected: onSelect,
            options: [
              BistreDropdownOption<T?>(
                value: null,
                label: _l10n.t(L10nKey.chatMediaDefault),
              ),
              if (chosen != null && !choices.contains(chosen))
                BistreDropdownOption<T?>(
                  value: chosen,
                  label: fmt(chosen),
                  leading: leading?.call(chosen),
                ),
              for (final c in choices)
                BistreDropdownOption<T?>(
                  value: c,
                  label: fmt(c),
                  leading: leading?.call(c),
                ),
            ],
          )
        else
          bistreWrap([
            InkChip(
              label: _l10n.t(L10nKey.chatMediaDefault),
              tooltip: _l10n.t(L10nKey.chatMediaDefaultHint, {
                'option': optionLabel,
              }),
              selected: chosen == null,
              onSelected: () => onSelect(null),
            ),
            for (final c in choices)
              InkChip(
                label: fmt(c),
                tooltip: _l10n.t(L10nKey.chatMediaChoiceHint, {
                  'option': optionLabel,
                  'value': fmt(c),
                }),
                leading: leading?.call(c),
                selected: c == chosen,
                onSelected: () => onSelect(c),
              ),
          ], spacing: 6),
        if (customRow != null)
          BistreSpacing.only(t: BistreSpacing.s4).pad(customRow),
      ], spacing: BistreSpacing.s4),
    );
  }

  Widget _customApplyRow(
    _Field field,
    L10nKey placeholderKey,
    ValueChanged<String> onApply, {
    int maxLines = 1,
  }) {
    final (ctrl, focus) = _fields[field]!;
    final hint = _l10n.t(placeholderKey);
    void submit() => onApply(ctrl.text.trim());
    return bistreRow(
      [
        QuillInput(
          controller: ctrl,
          focusNode: focus,
          placeholder: hint,
          semanticsLabel: hint,
          maxLines: maxLines,
          compact: true,
          submitOnEnter: maxLines == 1,
          onSubmitted: submit,
        ).exp,
        EngravedButton(
          label: _l10n.t(L10nKey.chatThinkingCustomApply),
          compact: true,
          onPressed: submit,
        ),
      ],
      spacing: BistreSpacing.s8,
      max: true,
    );
  }

  Widget _labeledCustomField(
    L10nKey title,
    _Field field,
    L10nKey placeholderKey,
    ValueChanged<String> onApply, {
    int maxLines = 1,
  }) => BistreSpacing.only(b: BistreSpacing.s12).pad(
    bistreColumn([
      InkText.label(_l10n.t(title), isHeader: true),
      _customApplyRow(field, placeholderKey, onApply, maxLines: maxLines),
    ], spacing: BistreSpacing.s4),
  );
}
