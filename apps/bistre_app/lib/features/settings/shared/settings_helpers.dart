import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';

import '../../../bridge/bistre_engine.dart';
import '../../../design/controls/bistre_settings_section.dart';
import '../../../design/motion/scroll_edge_fade.dart';
import '../../../design/primitives/bistre_icons.dart';
import '../../../design/primitives/ink_primitives.dart';
import '../../../design/theme/bistre_decorations.dart';
import '../../../design/theme/bistre_theme.dart';
import '../../../l10n/bistre_localizations.dart';
import '../../../l10n/l10n_keys.g.dart';
import '../../shell/controller/folio_controller.dart';
import 'settings_layout_surface.dart';
import 'settings_master_detail.dart' show SettingsExpandableSection;

export 'settings_master_detail.dart'
    show SettingsEntityTile, SettingsExpandableSection, buildSettingsHoverTile;

const int _kMaxShareCodeBytes = 16 * 1024;
int _uniqueIdCounter = 0;

/// Builds a [LabIcon] configured from an [EngineProvider]'s icon fields.
Widget providerLabIcon(
  EngineProvider? provider, {
  double size = 16,
  String? modelId,
  bool framed = false,
}) => LabIcon(
  iconSlug: provider?.iconSlug,
  customIconPath: provider?.customIconPath,
  dialect: provider?.dialect,
  providerName: provider?.name,
  modelId: modelId,
  size: size,
  framed: framed,
);

/// Disposes a batch of [ChangeNotifier] controllers / focus nodes in `State.dispose`.
void disposeNotifiers(Iterable<ChangeNotifier> items) {
  for (final item in items) {
    item.dispose();
  }
}

/// Paired [TextEditingController]s and [FocusNode]s allocated and disposed together.
class SettingsTextFields {
  SettingsTextFields(int count)
    : ctrls = List<TextEditingController>.generate(
        count,
        (_) => TextEditingController(),
        growable: false,
      ),
      focus = List<FocusNode>.generate(
        count,
        (_) => FocusNode(),
        growable: false,
      );

  final List<TextEditingController> ctrls;
  final List<FocusNode> focus;

  TextEditingController ctrl(Enum field) => ctrls[field.index];
  FocusNode node(Enum field) => focus[field.index];

  void clear() {
    for (final c in ctrls) {
      c.clear();
    }
  }

  void dispose() => disposeNotifiers(<ChangeNotifier>[...ctrls, ...focus]);
}

/// Rebinds [listener] when a widget's [Listenable] instance changes in `didUpdateWidget`.
void rebindListenable(
  Listenable oldListenable,
  Listenable newListenable,
  VoidCallback listener,
) {
  if (identical(oldListenable, newListenable)) return;
  oldListenable.removeListener(listener);
  newListenable.addListener(listener);
}

/// Manages [Listenable] controller subscriptions and optional mobile/subpage back-handler
/// registration across `initState`, `didUpdateWidget`, and `dispose` for Settings views.
mixin SettingsControllerListenerMixin<T extends StatefulWidget> on State<T> {
  Listenable get listenedController;
  void onListenedControllerChanged();
  void Function(bool Function()? handler)? get backHandlerRegistrar => null;
  bool Function()? get registeredBackHandler => null;

  Listenable? _attachedController;
  void Function(bool Function()? handler)? _attachedBackRegistrar;

  @override
  void initState() {
    super.initState();
    _attachedController = listenedController
      ..addListener(onListenedControllerChanged);
    _attachedBackRegistrar = backHandlerRegistrar;
    _attachedBackRegistrar?.call(registeredBackHandler);
  }

  @override
  void didUpdateWidget(covariant T oldWidget) {
    super.didUpdateWidget(oldWidget);
    final next = listenedController;
    if (!identical(_attachedController, next)) {
      _attachedController?.removeListener(onListenedControllerChanged);
      _attachedController = next..addListener(onListenedControllerChanged);
    }
    final nextRegistrar = backHandlerRegistrar;
    if (_attachedBackRegistrar != nextRegistrar) {
      _attachedBackRegistrar?.call(null);
      _attachedBackRegistrar = nextRegistrar;
      _attachedBackRegistrar?.call(registeredBackHandler);
    }
  }

  @override
  void dispose() {
    _attachedController?.removeListener(onListenedControllerChanged);
    _attachedBackRegistrar?.call(null);
    super.dispose();
  }
}

/// Returns [child] directly when [embedded], or wrapped in a full-width padded [ScrollEdgeFade] scroll page.
Widget settingsScrollPage(
  BuildContext context, {
  required Widget child,
  bool embedded = false,
  double bottom = 40,
}) => embedded
    ? child
    : ScrollEdgeFade.singleChild(
        fadeColor: BistreTheme.of(context).bgCanvas,
        padding: settingsPagePadding(context, top: 22, bottom: bottom),
        child: child,
      );

/// Scrolls a Settings view to the target [sectionKey] (`GlobalKey`) when [pendingKey] matches,
/// jumping to the bottom of [scrollController] across frames until the sliver mounts (e.g. at 200%).
void scrollToPendingSettingsSection({
  required BuildContext Function() contextOf,
  required bool Function() isMounted,
  required String? Function() pendingKey,
  required String expectedKey,
  required GlobalKey targetKey,
  required ScrollController Function() scrollController,
  required bool reduceMotionOverride,
  required VoidCallback clearPending,
  int attempt = 0,
}) {
  if (pendingKey() != expectedKey) return;
  WidgetsBinding.instance.addPostFrameCallback((_) {
    if (!isMounted() || pendingKey() != expectedKey) return;
    final ctx = targetKey.currentContext;
    if (ctx != null) {
      final dur =
          BistreMotion.shouldReduceMotion(
            contextOf(),
            reduceMotionOverride: reduceMotionOverride,
          )
          ? Duration.zero
          : BistreMotion.travelling;
      unawaited(Scrollable.ensureVisible(ctx, duration: dur, alignment: 0.05));
      clearPending();
      return;
    }
    final sc = scrollController();
    if (sc.hasClients && attempt < 6) {
      sc.jumpTo(sc.position.maxScrollExtent);
      scrollToPendingSettingsSection(
        contextOf: contextOf,
        isMounted: isMounted,
        pendingKey: pendingKey,
        expectedKey: expectedKey,
        targetKey: targetKey,
        scrollController: scrollController,
        reduceMotionOverride: reduceMotionOverride,
        clearPending: clearPending,
        attempt: attempt + 1,
      );
    } else {
      clearPending();
    }
  });
}

/// Returns a guaranteed-unique Settings entity ID not present in [existingIds].
String uniqueSettingsId(String prefix, Iterable<String> existingIds) {
  final taken = existingIds.toSet();
  final base = '${prefix}_${DateTime.now().millisecondsSinceEpoch}';
  if (!taken.contains(base)) return base;
  var attempt = ++_uniqueIdCounter;
  while (taken.contains('${base}_$attempt')) {
    attempt = ++_uniqueIdCounter;
  }
  return '${base}_$attempt';
}

/// Accepts `https://` URLs or loopback `http://` (`localhost`, `127.0.0.1`, `::1`).
bool isValidSettingsHttpUrl(String raw) {
  final clean = raw.trim();
  if (clean.isEmpty || RegExp(r'\s').hasMatch(clean)) return false;
  final uri = Uri.tryParse(clean);
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) return false;
  final scheme = uri.scheme.toLowerCase();
  if (scheme == 'https') return true;
  if (scheme != 'http') return false;
  final host = uri.host.toLowerCase();
  return host == 'localhost' || host == '127.0.0.1' || host == '::1';
}

/// Accepts an empty string (default), a `owner/repo` slug, or a valid settings HTTP(S) URL.
bool isValidOtaFeedInput(String raw) {
  final clean = raw.trim();
  if (clean.isEmpty) return true;
  if (RegExp(r'^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$').hasMatch(clean)) return true;
  return isValidSettingsHttpUrl(clean);
}

/// Parses a positive integer within `[1, max]`, or returns `null` when malformed or out of range.
int? parsePositiveSettingsInt(String raw, {int max = 100000000}) {
  final clean = raw.trim();
  if (!RegExp(r'^\d+$').hasMatch(clean)) return null;
  final parsed = int.tryParse(clean);
  if (parsed == null || parsed <= 0 || parsed > max) return null;
  return parsed;
}

int _appendQuotedChar(String raw, int index, int quote, StringBuffer buf) {
  final ch = raw.codeUnitAt(index);
  if (quote == 34 && ch == 92 && index + 1 < raw.length) {
    final next = raw.codeUnitAt(index + 1);
    if (next == 34 || next == 92) {
      buf.writeCharCode(next);
      return index + 1;
    }
  }
  buf.writeCharCode(ch);
  return index;
}

void _flushToken(List<String> out, StringBuffer buf) {
  out.add(buf.toString());
  buf.clear();
}

/// Tokenizes a stdio command line honoring single/double quotes and `\"` / `\\` escapes.
/// Returns `null` when empty or when quotes are unbalanced.
List<String>? tokenizeCommandArgs(String raw) {
  final out = <String>[];
  final buf = StringBuffer();
  var quote = 0;
  var hasToken = false;
  for (var i = 0; i < raw.length; i++) {
    final ch = raw.codeUnitAt(i);
    if (quote != 0) {
      if (ch == quote) {
        quote = 0;
      } else {
        i = _appendQuotedChar(raw, i, quote, buf);
      }
      continue;
    }
    if (ch == 39 || ch == 34) {
      quote = ch;
      hasToken = true;
    } else if (ch <= 32) {
      if (hasToken) _flushToken(out, buf);
      hasToken = false;
    } else {
      buf.writeCharCode(ch);
      hasToken = true;
    }
  }
  if (quote != 0) return null;
  if (hasToken) out.add(buf.toString());
  return out.isEmpty ? null : out;
}

/// Inspects a pasted `ai-provider:v1:` share code to detect whether it carries an API key.
bool shareCodeIncludesApiKey(String raw) {
  const prefix = 'ai-provider:v1:';
  final clean = raw.trim();
  if (!clean.startsWith(prefix) || clean.length > _kMaxShareCodeBytes) {
    return false;
  }
  try {
    final normalized = base64Url.normalize(clean.substring(prefix.length));
    final decoded = jsonDecode(utf8.decode(base64Url.decode(normalized)));
    if (decoded is! Map) return false;
    final key = decoded['apiKey'];
    return key is String && key.trim().isNotEmpty;
  } on FormatException catch (e) {
    debugPrint(
      '[bistre] shareCodeIncludesApiKey invalid share code: ${e.message}',
    );
    return false;
  }
}

/// Explicit inline unsaved-changes Save / Discard bar for Settings editors.
class SettingsDirtyBar extends StatelessWidget {
  const SettingsDirtyBar({
    super.key,
    required this.onSave,
    required this.onDiscard,
  });

  final VoidCallback onSave, onDiscard;

  @override
  Widget build(BuildContext context) {
    final l10n = BistreLocalizations.of(context);
    return BistreSpacing.only(b: BistreSpacing.s12).pad(
      SettingsEditorialPanel(
        tone: FolioTone.elevated,
        padding: BistreSpacing.xy(BistreSpacing.s12, BistreSpacing.s8),
        child: bistreWrap(
          [
            SettingsStatusIndicator(
              label: l10n.t(L10nKey.settingsUnsavedChanges),
              tone: SettingsStatusTone.accent,
            ),
            bistreWrap([
              EngravedButton(
                label: l10n.t(L10nKey.settingsDiscardChanges),
                compact: true,
                onPressed: onDiscard,
              ),
              EngravedButton(
                label: l10n.t(L10nKey.threadSave),
                primary: true,
                compact: true,
                icon: BistreUiIcon.check,
                onPressed: onSave,
              ),
            ], spacing: BistreSpacing.s8),
          ],
          spacing: BistreSpacing.s8,
          alignment: WrapAlignment.spaceBetween,
          center: true,
        ),
      ),
    );
  }
}

/// Shared vertical drill-down state, back handler, and section/anchor routing for Settings hubs.
mixin SettingsHubMixin<W extends StatefulWidget, P>
    on State<W>, SettingsControllerListenerMixin<W> {
  final ScrollController hubScroll = ScrollController();
  final FocusNode subpageHeadingFocus = FocusNode();
  P? activeSubpage;
  bool _collapsedExplicitly = false;
  int _hubNavSeq = -1;
  int _hubTransitionGen = 0;
  bool _hubNavBack = false;

  /// Horizontal slide offset for GPU-composited transitions (zero on initial mount).
  Offset get hubTransitionOffset => _hubTransitionGen == 0
      ? Offset.zero
      : (_hubNavBack ? const Offset(-0.04, 0) : const Offset(0.04, 0));

  FolioController get hubController;
  SettingsTab get hubTab;
  @override
  Listenable get listenedController => hubController;
  P? resolveHubPage(String? sec, String? anc);

  @override
  bool Function()? get registeredBackHandler => null;

  void openSubpage(P page) {
    if (activeSubpage == page && !_collapsedExplicitly) return;
    setState(() {
      _collapsedExplicitly = false;
      _hubNavBack = false;
      _hubTransitionGen++;
      activeSubpage = page;
    });
  }

  void toggleSubpage(P page, {required P defaultExpanded}) {
    final current = _collapsedExplicitly
        ? null
        : (activeSubpage ?? defaultExpanded);
    setState(() {
      _hubTransitionGen++;
      if (current == page) {
        _collapsedExplicitly = true;
        activeSubpage = null;
      } else {
        _collapsedExplicitly = false;
        activeSubpage = page;
      }
    });
  }

  void closeSubpage() {
    if (activeSubpage == null && _collapsedExplicitly) return;
    setState(() {
      _collapsedExplicitly = true;
      _hubNavBack = true;
      _hubTransitionGen++;
      activeSubpage = null;
    });
  }

  void scrollHubTop() {
    if (hubScroll.hasClients && hubScroll.position.pixels > 0) {
      hubScroll.jumpTo(0.0);
    }
  }

  void syncHubTarget({bool fromInit = false}) {
    final c = hubController, p = c.prefs;
    if (c.settingsTab != hubTab) return;
    final sec = c.pendingSettingsSectionKey, anc = p.pendingSettingsAnchorKey;
    if (p.settingsNavigationSeq == _hubNavSeq && sec == null && anc == null) {
      return;
    }
    _hubNavSeq = p.settingsNavigationSeq;
    final next = resolveHubPage(sec, anc);
    if (sec != null) c.clearPendingSettingsSectionKey();
    if (next == null || next == activeSubpage) return;
    if (fromInit) {
      _collapsedExplicitly = false;
      activeSubpage = next;
    } else if (mounted) {
      setState(() {
        _collapsedExplicitly = false;
        _hubNavBack = false;
        _hubTransitionGen++;
        activeSubpage = next;
      });
      if (anc == null) scrollHubTop();
    }
  }

  void disposeHub() =>
      disposeNotifiers(<ChangeNotifier>[hubScroll, subpageHeadingFocus]);

  Widget buildHubScrollView(
    BuildContext context, {
    required List<Widget> children,
    double top = 22,
    double bottom = 36,
  }) {
    return SettingsScrollAnchorHost(
      controller: hubScroll,
      child: ScrollEdgeFade(
        fadeColor: BistreTheme.of(context).bgCanvas,
        child: SingleChildScrollView(
          controller: hubScroll,
          padding: settingsPagePadding(context, top: top, bottom: bottom),
          child: bistreColumn(
            children,
            spacing: isPhoneWidth(context) || textScaleOf(context) >= 1.5
                ? 14.0
                : 20.0,
            max: true,
          ),
        ),
      ),
    );
  }

  Widget buildHubPageView(
    BuildContext context, {
    required L10nKey hubTitle,
    required List<(String, BistreUiIcon, L10nKey, L10nKey, P)> items,
    required List<Widget> Function(P page) buildPage,
    double bottom = 36,
  }) {
    final l10n = BistreLocalizations.of(context);
    final spacing = isPhoneWidth(context) || textScaleOf(context) >= 1.5
        ? 14.0
        : 20.0;
    final defaultExpanded = items.first.$5;
    final expandedPage = _collapsedExplicitly
        ? null
        : (activeSubpage ?? defaultExpanded);
    return buildHubScrollView(
      context,
      bottom: bottom,
      children: [
        InkText(
          l10n.t(hubTitle),
          role: InkTextRole.sectionEyebrow,
          color: BistreTheme.of(context).inkMuted,
        ),
        bistreColumn([
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0) const FolioDivider(),
            SettingsExpandableSection(
              headerKey: ValueKey<String>(items[i].$1),
              icon: items[i].$2,
              label: l10n.t(items[i].$3),
              description: l10n.t(items[i].$4),
              expanded: expandedPage == items[i].$5,
              reduceMotionOverride: hubController.reduceMotionOverride,
              onToggle: () =>
                  toggleSubpage(items[i].$5, defaultExpanded: defaultExpanded),
              child: expandedPage == items[i].$5
                  ? Padding(
                      padding: BistreSpacing.steb(0, 12, 0, 16),
                      child: bistreColumn(
                        buildPage(items[i].$5),
                        spacing: spacing,
                        max: true,
                      ),
                    )
                  : const SizedBox.shrink(),
            ),
          ],
        ], max: true),
      ],
    );
  }
}
