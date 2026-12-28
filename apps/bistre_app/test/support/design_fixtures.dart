import 'package:bistre_app/design/controls/bistre_color_picker.dart';
import 'package:bistre_app/design/controls/bistre_dropdown.dart';
import 'package:bistre_app/design/controls/bistre_scrollbar.dart';
import 'package:bistre_app/design/controls/press_feedback.dart';
import 'package:bistre_app/design/motion/bistre_motion_widgets.dart';
import 'package:bistre_app/design/motion/disclosure_reveal.dart';
import 'package:bistre_app/design/overlays/context_menu.dart';
import 'package:bistre_app/design/overlays/hover_hint.dart';
import 'package:bistre_app/design/primitives/bistre_icons.dart';
import 'package:bistre_app/design/primitives/ink_primitives.dart';
import 'package:bistre_app/design/theme/bistre_theme.dart';
import 'package:bistre_app/l10n/bistre_localizations.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'shell_harness.dart';
import 'test_helpers.dart';

void _noop() {}

/// WCAG contrast ratio between [fg] and [bg].
double contrastOf(Color fg, Color bg) =>
    BistreAccentOption.contrastRatio(fg, bg);

/// The four surface backgrounds checked for WCAG 2.1 AA contrast.
List<Color> themeFourSurfaces(BistreThemeData t) => [
  t.bgCanvas,
  t.bgSurface,
  t.bgElevated,
  Color.alphaBlend(t.hoverTint, t.bgSurface),
];

/// The eight foreground ink/status colors checked on every preset surface.
List<Color> themeWcagInks(BistreThemeData t) => [
  t.inkPrimary,
  t.inkSecondary,
  t.inkMuted,
  t.accentWax,
  t.accentBrass,
  t.statusOk,
  t.statusWarn,
  t.statusErr,
];

/// Foreground colors and minimum WCAG AA/AAA contrast ratios per theme.
List<(Color, double)> themeAaAaaSpecs(BistreThemeData t) => [
  (t.inkPrimary, 7.0),
  (t.inkSecondary, 7.0),
  (t.inkMuted, 4.5),
  (t.statusOk, 4.5),
  (t.statusErr, 4.5),
];

/// Overlay host that rebuilds its single entry when [child] updates.
class DynamicOverlayHost extends StatefulWidget {
  const DynamicOverlayHost({super.key, required this.child});
  final Widget child;

  @override
  State<DynamicOverlayHost> createState() => _DynamicOverlayHostState();
}

class _DynamicOverlayHostState extends State<DynamicOverlayHost> {
  late final OverlayEntry _entry = OverlayEntry(
    builder: (_) => Center(child: widget.child),
  );

  @override
  void didUpdateWidget(DynamicOverlayHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    _entry.markNeedsBuild();
  }

  @override
  Widget build(BuildContext context) => Overlay(initialEntries: [_entry]);
}

/// Minimal `MediaQuery` + `Directionality` + `BistreTheme` host.
Widget motionHost(
  Widget child, {
  Size size = const Size(400, 300),
  TextDirection direction = TextDirection.ltr,
  bool disableAnimations = false,
}) => MediaQuery(
  data: MediaQueryData(size: size, disableAnimations: disableAnimations),
  child: Directionality(
    textDirection: direction,
    child: BistreTheme(data: BistreThemeData.warmSepia, child: child),
  ),
);

/// Pumps [EngravedIcon] inside [DynamicOverlayHost] and settles.
Future<void> pumpOverlayEngravedIcon(
  WidgetTester t,
  BistreUiIcon icon,
  Color color,
) async {
  await t.pumpWidget(
    motionHost(
      DynamicOverlayHost(
        child: EngravedIcon(
          assetPath: icon.assetPath,
          semanticsLabel: '',
          size: 16,
          color: color,
        ),
      ),
    ),
  );
  await t.pumpAndSettle();
}

/// Pumps a [MediaQuery] with [data] and returns the value read from [BuildContext].
Future<T> readWithMediaQuery<T>(
  WidgetTester t,
  MediaQueryData data,
  T Function(BuildContext context) read,
) async {
  late T result;
  await t.pumpWidget(
    MediaQuery(
      data: data,
      child: Builder(
        builder: (c) {
          result = read(c);
          return const SizedBox.shrink();
        },
      ),
    ),
  );
  return result;
}

/// Pumps a centered 340 px [BistreColorPicker] and settles.
Future<BistreLocalizationController> pumpColorPicker(
  WidgetTester t,
  ValueChanged<String> onChanged,
) => pumpThemed(
  t,
  Center(
    child: SizedBox(
      width: 340,
      child: BistreColorPicker(
        color: BistreThemeData.warmSepia.accentWax,
        contrastAgainst: BistreThemeData.warmSepia.bgCanvas,
        onChanged: onChanged,
      ),
    ),
  ),
  settle: true,
);

/// Measures the horizontal offset delta of [FolioFadeSlide] at 1 ms vs settled.
Future<double> measureFadeSlideDeltaX(WidgetTester t, TextDirection dir) async {
  await t.pumpWidget(const SizedBox());
  await t.pumpWidget(
    motionHost(
      const Center(
        child: FolioFadeSlide(
          beginOffset: Offset(0.5, 0),
          child: SizedBox(key: ValueKey('panel'), width: 100, height: 40),
        ),
      ),
      direction: dir,
    ),
  );
  await t.pump(const Duration(milliseconds: 1));
  final x = t.getTopLeft(find.byKey(const ValueKey('panel'))).dx;
  await t.pumpAndSettle();
  return x - t.getTopLeft(find.byKey(const ValueKey('panel'))).dx;
}

T _firstDescendant<T extends Widget>(WidgetTester t, Type of) => t.widget<T>(
  find.descendant(of: find.byType(of), matching: find.byType(T)).first,
);

/// Reads the current X scale transform inside the first [PressFeedback].
double pressFeedbackScale(WidgetTester t) =>
    _firstDescendant<Transform>(t, PressFeedback).transform.entry(0, 0);

/// Reads the current [BoxDecoration.color] inside the first [EaseDecoration].
Color? easeDecorationColor(WidgetTester t) =>
    (_firstDescendant<DecoratedBox>(t, EaseDecoration).decoration
            as BoxDecoration)
        .color;

/// Pumps a [DisclosureReveal] with a 200 px `'body'` child inside [motionHost].
Future<void> pumpDisclosureReveal(
  WidgetTester t, {
  required bool open,
  required bool reduce,
}) => t.pumpWidget(
  motionHost(
    Align(
      alignment: Alignment.topCenter,
      child: DisclosureReveal(
        open: open,
        child: const SizedBox(key: Key('body'), height: 200),
      ),
    ),
    disableAnimations: reduce,
  ),
);

/// Pumps a 200-item [ListView] with [BistreScrollBehavior].
Future<void> pumpSmoothScrollList(
  WidgetTester t, {
  required ScrollController controller,
  required bool reduceMotion,
  required VoidCallback onScrollEnd,
}) => t.pumpWidget(
  motionHost(
    ScrollConfiguration(
      behavior: const BistreScrollBehavior(),
      child: NotificationListener<ScrollNotification>(
        onNotification: (n) {
          if (n is ScrollEndNotification) onScrollEnd();
          return false;
        },
        child: ListView.builder(
          controller: controller,
          itemCount: 200,
          itemExtent: 40,
          itemBuilder: (_, i) => Text('r$i'),
        ),
      ),
    ),
    size: const Size(600, 400),
    disableAnimations: reduceMotion,
  ),
);

/// Sends a vertical mouse-wheel scroll event of [dy] at the center of [ListView].
Future<void> sendWheelScroll(
  WidgetTester t,
  TestPointer mouse,
  double dy,
) async {
  mouse.hover(t.getCenter(find.byType(ListView)));
  await t.sendEventToBinding(mouse.scroll(Offset(0, dy)));
}

/// Mocks platform clipboard `getData` and `hasStrings` for paste menu checks.
void mockPasteableClipboard(WidgetTester t, String text) {
  final messenger = t.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async => switch (call.method) {
      'Clipboard.getData' => <String, Object?>{'text': text},
      'Clipboard.hasStrings' => <String, Object?>{'value': text.isNotEmpty},
      _ => null,
    },
  );
  addTearDown(
    () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
  );
}

/// Pumps [QuillInput] inside either `WidgetsApp` (when [appL10n] is set) or [pumpFresh].
Future<void> pumpQuill(
  WidgetTester t,
  TextEditingController ctrl,
  FocusNode focus,
  String hint, {
  BistreLocalizationController? appL10n,
  double? width = 320,
  int maxLines = 5,
  bool submitOnEnter = true,
  VoidCallback onSubmitted = _noop,
  bool settle = false,
}) async {
  final input = QuillInput(
    controller: ctrl,
    focusNode: focus,
    placeholder: hint,
    semanticsLabel: hint,
    maxLines: maxLines,
    submitOnEnter: submitOnEnter,
    onSubmitted: onSubmitted,
  );
  final box = Center(
    child: width == null ? input : SizedBox(width: width, child: input),
  );
  if (appL10n == null) return pumpFresh(t, box, settle: settle).then((_) {});
  await t.pumpWidget(const SizedBox.shrink());
  await t.pumpWidget(
    WidgetsApp(
      color: const Color(0xFF000000),
      builder: (_, _) => BistreTheme(
        data: BistreThemeData.warmSepia,
        child: BistreLocalizations(
          controller: appL10n,
          child: Overlay(initialEntries: [OverlayEntry(builder: (_) => box)]),
        ),
      ),
    ),
  );
}

/// Secondary-clicks the center of [finder] with a mouse pointer and settles.
Future<void> secondaryClickCenter(WidgetTester t, Finder finder) async {
  final mouse = await t.startGesture(
    t.getCenter(finder),
    kind: PointerDeviceKind.mouse,
    buttons: kSecondaryButton,
  );
  await mouse.up();
  await t.pumpAndSettle();
}

/// Double-clicks [pt] with a mouse pointer (50 ms interval) and settles.
Future<void> doubleClickAt(WidgetTester t, Offset pt) async {
  final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
  await mouse.down(pt);
  await mouse.up();
  await t.pump(const Duration(milliseconds: 50));
  await mouse.down(pt);
  await mouse.up();
  await t.pumpAndSettle();
}

/// Sends `Ctrl+<key>` and settles.
Future<void> sendCtrlKey(WidgetTester t, LogicalKeyboardKey key) async {
  await t.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await t.sendKeyEvent(key);
  await t.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
  await t.pumpAndSettle();
}

/// Pumps a [BistreDropdown] with `preferAbove: true` in the lower half of the viewport.
Future<BistreLocalizationController> pumpPreferAboveDropdown(
  WidgetTester t, {
  required String selected,
  required ValueChanged<String> onSelected,
}) => pumpThemed(
  t,
  Align(
    alignment: const Alignment(0, 0.35),
    child: BistreDropdown<String>(
      preferAbove: true,
      selected: selected,
      onSelected: onSelected,
      options: const [
        BistreDropdownOption(value: 'a', label: 'Sepia Warm'),
        BistreDropdownOption(value: 'b', label: 'GitHub Light'),
      ],
    ),
  ),
  settle: true,
);

/// Creates a mouse [TestGesture] added at [Offset.zero] with teardown removal.
Future<TestGesture> createMouseAtOrigin(WidgetTester t) async {
  final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
  addTearDown(mouse.removePointer);
  await mouse.addPointer(location: Offset.zero);
  return mouse;
}

/// Pumps a [HoverHint] at `(100, 100)` and returns a callback shifting it to `(400, 100)`.
Future<VoidCallback> pumpShiftableHoverHint(WidgetTester t, String msg) async {
  var shifted = false;
  late StateSetter setHost;
  await pumpFresh(
    t,
    StatefulBuilder(
      builder: (_, setState) {
        setHost = setState;
        return Align(
          alignment: Alignment.topLeft,
          child: Padding(
            padding: EdgeInsets.only(left: shifted ? 400 : 100, top: 100),
            child: HoverHint(
              message: msg,
              child: const SizedBox(width: 40, height: 40),
            ),
          ),
        );
      },
    ),
  );
  return () => setHost(() => shifted = true);
}

/// Pumps two adjacent 24 px [BistreIconButton]s separated by an 8 px gap.
Future<BistreLocalizationController> pumpAdjacentTinyButtons(
  WidgetTester t,
  ValueChanged<String> onTap,
) => pumpFresh(
  t,
  Center(
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final name in const ['first', 'second']) ...[
          if (name == 'second') const SizedBox(width: 8),
          BistreIconButton(
            key: ValueKey(name),
            icon: BistreUiIcon.edit,
            size: 13,
            dimension: 24,
            semanticsLabel: name,
            onPressed: () => onTap(name),
          ),
        ],
      ],
    ),
  ),
);

/// Pumps a bottom-right [ContextMenuRegion] with Pin/Rename/Delete at 200% text scale.
Future<BistreLocalizationController> pumpBottomRightContextMenu(
  WidgetTester t,
) => pumpFresh(
  t,
  Align(
    alignment: Alignment.bottomRight,
    child: ContextMenuRegion(
      entriesBuilder: () => [
        for (final label in const ['Pin', 'Rename', 'Delete'])
          ContextMenuEntry(
            label: label,
            icon: BistreUiIcon.edit,
            onSelected: _noop,
          ),
      ],
      child: const SizedBox.square(dimension: 40),
    ),
  ),
  size: const Size(390, 600),
  textScale: 2.0,
);
