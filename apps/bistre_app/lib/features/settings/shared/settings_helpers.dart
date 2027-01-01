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
    : ctrls = List.generate(
        count,
        (_) => TextEditingController(),
        growable: false,
      ),
      focus = List.generate(count, (_) => FocusNode(), growable: false);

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

/// Manages dirty state, IME composition guards, focus blur commits, and
/// teardown-safe `deactivate()` flushes for Settings forms.
mixin SettingsDraftLifecycleMixin<T extends StatefulWidget> on State<T> {
  Iterable<TextEditingController> get draftControllers;
  Iterable<FocusNode> get draftFocusNodes;

  /// Persists valid draft edits on focus blur or `deactivate()`.
  /// Implementations must skip `setState` when [fromDeactivate] is true.
  void onCommitDraft({required bool fromDeactivate});

  final Map<FocusNode, VoidCallback> _draftFocusListeners =
      <FocusNode, VoidCallback>{};
  bool _draftDirty = false;
  bool _draftDeactivating = false;

  bool get isDraftDirty => _draftDirty;
  bool get hasDraftFocus => draftFocusNodes.any((node) => node.hasFocus);
  bool get isDraftImeComposing =>
      draftControllers.any((ctrl) => isImeComposing(ctrl.value));
  bool get canSyncDraftFromExternal =>
      !_draftDirty && !hasDraftFocus && !isDraftImeComposing;

  void markDraftDirty() => _draftDirty = true;
  void clearDraftDirty() => _draftDirty = false;

  void _syncDraftFocusListeners() {
    final nextNodes = draftFocusNodes.toSet();
    final stale = <FocusNode>[
      for (final node in _draftFocusListeners.keys)
        if (!nextNodes.contains(node)) node,
    ];
    for (final node in stale) {
      final listener = _draftFocusListeners.remove(node);
      if (listener != null) node.removeListener(listener);
    }
    for (final node in nextNodes) {
      if (_draftFocusListeners.containsKey(node)) continue;
      void listener() {
        if (!mounted ||
            _draftDeactivating ||
            node.hasFocus ||
            isDraftImeComposing) {
          return;
        }
        onCommitDraft(fromDeactivate: false);
      }

      _draftFocusListeners[node] = listener;
      node.addListener(listener);
    }
  }

  void _detachDraftFocusListeners() {
    _draftFocusListeners.forEach((node, listener) {
      node.removeListener(listener);
    });
    _draftFocusListeners.clear();
  }

  @override
  void initState() {
    super.initState();
    _syncDraftFocusListeners();
  }

  @override
  void didUpdateWidget(covariant T oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncDraftFocusListeners();
  }

  @override
  void activate() {
    super.activate();
    _draftDeactivating = false;
  }

  @override
  void deactivate() {
    _draftDeactivating = true;
    if (!isDraftImeComposing) {
      onCommitDraft(fromDeactivate: true);
    }
    super.deactivate();
  }

  @override
  void dispose() {
    _detachDraftFocusListeners();
    super.dispose();
  }
}

/// Returns [child] directly when [embedded], or wrapped in a `720 dp`-railed [ScrollEdgeFade] page.
Widget settingsScrollPage(
  BuildContext context, {
  required Widget child,
  ScrollController? controller,
  bool embedded = false,
  double top = 22,
  double bottom = 40,
}) {
  if (embedded) return child;
  final railed = child.rail();
  final scrolled = ScrollEdgeFade.singleChild(
    controller: controller,
    fadeColor: BistreTheme.of(context).bgCanvas,
    padding: settingsPagePadding(context, top: top, bottom: bottom),
    child: railed,
  );
  return controller == null
      ? scrolled
      : SettingsScrollAnchorHost(controller: controller, child: scrolled);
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

/// End-aligned secondary + primary footer action pair shared by Settings modal dialogs.
Widget buildSettingsDialogFooter({
  required String secondaryLabel,
  required VoidCallback? onSecondary,
  required String primaryLabel,
  required VoidCallback? onPrimary,
  Key? secondaryKey,
  Key? primaryKey,
  bool wrapTapTarget = true,
  bool compactTarget = true,
}) {
  Widget wrap(Widget child) => wrapTapTarget
      ? AdaptiveTapTarget(compact: compactTarget, child: child)
      : child;
  return bistreWrap(
    [
      wrap(
        EngravedButton(
          key: secondaryKey,
          label: secondaryLabel,
          compact: true,
          onPressed: onSecondary,
        ),
      ),
      wrap(
        EngravedButton(
          key: primaryKey,
          label: primaryLabel,
          primary: true,
          compact: true,
          onPressed: onPrimary,
        ),
      ),
    ],
    spacing: BistreSpacing.s8,
    alignment: WrapAlignment.end,
    center: true,
  );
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
      FolioSurface(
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
  P? activeSubpage;
  bool _collapsedExplicitly = false;
  int _hubNavSeq = -1;

  FolioController get hubController;
  SettingsTab get hubTab;
  @override
  Listenable get listenedController => hubController.stores.settings;
  P? resolveHubPage(String? sec, String? anc);

  @override
  bool Function()? get registeredBackHandler => null;

  void openSubpage(P page) {
    if (activeSubpage == page && !_collapsedExplicitly) return;
    setState(() {
      _collapsedExplicitly = false;
      activeSubpage = page;
    });
  }

  void toggleSubpage(P page, {required P defaultExpanded}) {
    final current = _collapsedExplicitly
        ? null
        : (activeSubpage ?? defaultExpanded);
    setState(() {
      _collapsedExplicitly = current == page;
      activeSubpage = current == page ? null : page;
    });
  }

  void closeSubpage() {
    if (activeSubpage == null && _collapsedExplicitly) return;
    setState(() {
      _collapsedExplicitly = true;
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
    final sec = c.settingsController.pendingSettingsSectionKey,
        anc = p.pendingSettingsAnchorKey;
    if (p.settingsNavigationSeq == _hubNavSeq && sec == null && anc == null) {
      return;
    }
    _hubNavSeq = p.settingsNavigationSeq;
    final next = resolveHubPage(sec, anc);
    if (sec != null) c.settingsController.clearPendingSettingsSectionKey();
    if (next == null || next == activeSubpage) return;
    void apply() {
      _collapsedExplicitly = false;
      activeSubpage = next;
    }

    if (fromInit) {
      apply();
    } else if (mounted) {
      setState(apply);
      if (anc == null) scrollHubTop();
    }
  }

  void disposeHub() => hubScroll.dispose();

  Widget buildHubScrollView(
    BuildContext context, {
    required List<Widget> children,
    double top = 22,
    double bottom = 36,
  }) => settingsScrollPage(
    context,
    controller: hubScroll,
    top: top,
    bottom: bottom,
    child: bistreColumn(
      children,
      spacing: isPhoneWidth(context) || textScaleOf(context) >= 1.5
          ? 14.0
          : 20.0,
      max: true,
    ),
  );

  Widget buildHubPageView(
    BuildContext context, {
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
        bistreColumn(
          [
            for (var i = 0; i < items.length; i++)
              SettingsExpandableSection(
                headerKey: ValueKey<String>(items[i].$1),
                icon: items[i].$2,
                label: l10n.t(items[i].$3),
                description: l10n.t(items[i].$4),
                expanded: expandedPage == items[i].$5,
                reduceMotionOverride: hubController.reduceMotionOverride,
                onToggle: () => toggleSubpage(
                  items[i].$5,
                  defaultExpanded: defaultExpanded,
                ),
                childBuilder: (_) => bistreColumn(
                  buildPage(items[i].$5),
                  spacing: spacing,
                  max: true,
                ),
              ),
          ],
          spacing: 12,
          max: true,
        ),
      ],
    );
  }
}
