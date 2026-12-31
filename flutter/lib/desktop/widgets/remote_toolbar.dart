import 'dart:convert';
import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common/widgets/audio_input.dart';
import 'package:flutter_hbb/common/widgets/dialog.dart';
import 'package:flutter_hbb/common/widgets/keyboard_shortcuts/display.dart';
import 'package:flutter_hbb/common/widgets/toolbar.dart';
import 'package:flutter_hbb/models/chat_model.dart';
import 'package:flutter_hbb/models/shortcut_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:get/get.dart';
import 'package:provider/provider.dart';
import 'package:debounce_throttle/debounce_throttle.dart';
import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:window_size/window_size.dart' as window_size;

import '../../common.dart';
import '../../models/model.dart';
import '../../models/platform_model.dart';
import '../../common/shared_state.dart';
import '../pages/remote_page.dart';
import './popup_menu.dart';
import './kb_layout_type_chooser.dart';
import './tabbar_widget.dart';
import 'package:flutter_hbb/utils/scale.dart';
import 'package:flutter_hbb/common/widgets/custom_scale_base.dart';

enum _ToolbarEdge { top, right, bottom, left }

_ToolbarEdge _parseToolbarEdge(String? s) {
  switch (s) {
    case 'right':
      return _ToolbarEdge.right;
    case 'bottom':
      return _ToolbarEdge.bottom;
    case 'left':
      return _ToolbarEdge.left;
    default:
      return _ToolbarEdge.top;
  }
}

String _toolbarEdgeToString(_ToolbarEdge e) {
  switch (e) {
    case _ToolbarEdge.top:
      return 'top';
    case _ToolbarEdge.right:
      return 'right';
    case _ToolbarEdge.bottom:
      return 'bottom';
    case _ToolbarEdge.left:
      return 'left';
  }
}

bool _isHorizontalEdge(_ToolbarEdge e) =>
    e == _ToolbarEdge.top || e == _ToolbarEdge.bottom;

const _legacyRemoteMenubarDragX = 'remote-menubar-drag-x';

double _clampToolbarFraction(double fraction, double left, double right) {
  if (fraction < left) fraction = left;
  if (fraction > right) fraction = right;
  return fraction;
}

Size _toolbarSizeForEdge(_ToolbarEdge edge, Size? measured) {
  final isHorizontal = _isHorizontalEdge(edge);
  final fallback = isHorizontal ? const Size(360, 40) : const Size(40, 360);
  final size = measured ?? fallback;
  final long = size.longestSide;
  final short = size.shortestSide;
  return Size(isHorizontal ? long : short, isHorizontal ? short : long);
}

Offset _toolbarOffsetForEdge({
  required _ToolbarEdge edge,
  required double fraction,
  required Size parentSize,
  required Size toolbarSize,
}) {
  final xTravel = parentSize.width - toolbarSize.width;
  final yTravel = parentSize.height - toolbarSize.height;
  switch (edge) {
    case _ToolbarEdge.top:
      return Offset(xTravel * fraction, 0);
    case _ToolbarEdge.bottom:
      return Offset(xTravel * fraction, yTravel);
    case _ToolbarEdge.left:
      return Offset(0, yTravel * fraction);
    case _ToolbarEdge.right:
      return Offset(xTravel, yTravel * fraction);
  }
}

double _fractionForAlignedDrag({
  required double cursor,
  required double grabOffset,
  required double parentExtent,
  required double toolbarExtent,
  required double left,
  required double right,
}) {
  final travelExtent = parentExtent - toolbarExtent;
  if (travelExtent <= 0) {
    return _clampToolbarFraction(0.5, left, right);
  }
  return _clampToolbarFraction(
      (cursor - grabOffset) / travelExtent, left, right);
}

({double left, double right}) _fractionBoundsForEdge(
  _ToolbarEdge edge,
  double left,
  double right,
) {
  return _isHorizontalEdge(edge)
      ? (left: left, right: right)
      : (left: 0, right: 1);
}

String _toolbarRawFraction({
  required bool multiEdgeEnabled,
  required _ToolbarEdge edge,
  required String? savedFraction,
  required String? legacyFraction,
}) {
  if (!multiEdgeEnabled) {
    return (legacyFraction != null && legacyFraction.isNotEmpty)
        ? legacyFraction
        : '0.5';
  }
  if (savedFraction != null && savedFraction.isNotEmpty) {
    return savedFraction;
  }
  if (edge == _ToolbarEdge.top &&
      legacyFraction != null &&
      legacyFraction.isNotEmpty) {
    return legacyFraction;
  }
  return '0.5';
}

// Returns the alignment for the wrapper Align that positions the entire
// toolbar against the given edge at the given fraction along that edge.
// Alignment uses [-1, 1] coordinates (0 = center).
Alignment _alignmentForEdge(_ToolbarEdge edge, double fraction) {
  final f = fraction * 2 - 1;
  switch (edge) {
    case _ToolbarEdge.top:
      return Alignment(f, -1);
    case _ToolbarEdge.bottom:
      return Alignment(f, 1);
    case _ToolbarEdge.left:
      return Alignment(-1, f);
    case _ToolbarEdge.right:
      return Alignment(1, f);
  }
}

// Collapsed edge tab sits flush against the docked edge with rounded
// interior corners so it stays compact and unobtrusive.
BorderRadius _collapseHandleBorderRadius(_ToolbarEdge edge) {
  const r = Radius.circular(8);
  switch (edge) {
    case _ToolbarEdge.top:
      return const BorderRadius.vertical(bottom: r);
    case _ToolbarEdge.bottom:
      return const BorderRadius.vertical(top: r);
    case _ToolbarEdge.left:
      return const BorderRadius.horizontal(right: r);
    case _ToolbarEdge.right:
      return const BorderRadius.horizontal(left: r);
  }
}

int _monitorMenuQuarterTurns(_ToolbarEdge edge) {
  switch (edge) {
    case _ToolbarEdge.left:
      return 1;
    case _ToolbarEdge.right:
      return 3;
    case _ToolbarEdge.top:
    case _ToolbarEdge.bottom:
      return 0;
  }
}

IconData _toolbarCollapseIcon(_ToolbarEdge edge, bool isCollapsed) {
  switch (edge) {
    case _ToolbarEdge.top:
      return isCollapsed ? Icons.expand_more : Icons.expand_less;
    case _ToolbarEdge.bottom:
      return isCollapsed ? Icons.expand_less : Icons.expand_more;
    case _ToolbarEdge.left:
      return isCollapsed ? Icons.chevron_right : Icons.chevron_left;
    case _ToolbarEdge.right:
      return isCollapsed ? Icons.chevron_left : Icons.chevron_right;
  }
}

class _ToolbarDockingOptions {
  _ToolbarDockingOptions({
    required this.edge,
    required this.fraction,
    required this.multiEdgeEnabled,
  });

  _ToolbarEdge edge;
  double fraction;
  bool multiEdgeEnabled;
}

final _toolbarDockingOptionsBySession = <String, _ToolbarDockingOptions>{};

String _toolbarDockingCacheKey(SessionID sessionId) => sessionId.toString();

_ToolbarDockingOptions? _cachedToolbarDockingOptions(SessionID sessionId) =>
    _toolbarDockingOptionsBySession[_toolbarDockingCacheKey(sessionId)];

void _cacheToolbarDockingOptions({
  required SessionID sessionId,
  required _ToolbarEdge edge,
  required double fraction,
  required bool multiEdgeEnabled,
}) {
  final key = _toolbarDockingCacheKey(sessionId);
  final cached = _toolbarDockingOptionsBySession[key];
  if (cached == null) {
    _toolbarDockingOptionsBySession[key] = _ToolbarDockingOptions(
      edge: edge,
      fraction: fraction,
      multiEdgeEnabled: multiEdgeEnabled,
    );
    return;
  }
  cached.edge = edge;
  cached.fraction = fraction;
  cached.multiEdgeEnabled = multiEdgeEnabled;
}

/// Whether desktop remote sessions embed session controls into the custom
/// window titlebar (zero floating overlay inside windowed remote canvas, and
/// zero-overlay fullscreen by default with top-edge peek fallback).
bool useDesktopTitlebarControls(FFI ffi) =>
    isDesktop &&
    !isWeb &&
    !kUseCompatibleUiMode &&
    ffi.connType == ConnType.defaultConn;

String? _builtinShortcutHint(
  String actionId,
  String defaultWinLinux,
  String defaultMac,
) {
  if (ShortcutModel.isPassThrough()) return null;
  if (ShortcutModel.isEnabled()) {
    return ShortcutDisplay.formatFor(actionId);
  }
  return isMacOS ? defaultMac : defaultWinLinux;
}

String _formatSessionDuration(Duration d) {
  final totalSeconds = d.inSeconds < 0 ? 0 : d.inSeconds;
  final h = (totalSeconds ~/ 3600).toString().padLeft(2, '0');
  final m = ((totalSeconds % 3600) ~/ 60).toString().padLeft(2, '0');
  final s = (totalSeconds % 60).toString().padLeft(2, '0');
  return '$h:$m:$s';
}

class ToolbarState {
  late RxBool _pin;
  late RxBool hideInFullscreen;
  final DateTime sessionStartedAt = DateTime.now();

  RxBool collapse = false.obs;
  RxBool hide = false.obs;

  // Track initialization state to prevent flickering
  final RxBool initialized = false.obs;
  bool _isInitializing = false;

  ToolbarState() {
    _pin = RxBool(false);
    hideInFullscreen = RxBool(true);
    final s = bind.getLocalFlutterOption(k: kOptionRemoteMenubarState);
    if (s.isEmpty) {
      return;
    }

    try {
      final m = jsonDecode(s);
      if (m is Map) {
        _pin = RxBool(m['pin'] ?? false);
        hideInFullscreen = RxBool(m['hideInFullscreen'] ?? true);
      }
    } catch (e) {
      debugPrint('Failed to decode toolbar state ${e.toString()}');
    }
  }

  bool get pin => _pin.value;

  /// Initialize all toolbar states from session options.
  /// This should be called once when the toolbar is first created.
  Future<void> init(SessionID sessionId) async {
    if (initialized.value || _isInitializing) return;
    _isInitializing = true;

    try {
      // Load both states in parallel for better performance
      final results = await Future.wait([
        bind.sessionGetToggleOption(
            sessionId: sessionId, arg: kOptionCollapseToolbar),
        bind.sessionGetToggleOption(
            sessionId: sessionId, arg: kOptionHideToolbar),
      ]);

      collapse.value = results[0] ?? false;
      hide.value = results[1] ?? false;
    } finally {
      _isInitializing = false;
      initialized.value = true;
    }
  }

  switchCollapse(SessionID sessionId) async {
    bind.sessionToggleOption(
        sessionId: sessionId, value: kOptionCollapseToolbar);
    collapse.value = !collapse.value;
  }

  // Switch hide state for entire toolbar visibility
  switchHide(SessionID sessionId) async {
    bind.sessionToggleOption(sessionId: sessionId, value: kOptionHideToolbar);
    hide.value = !hide.value;
  }

  Future<void> switchHideInFullscreen() async {
    hideInFullscreen.value = !hideInFullscreen.value;
    await _saveState();
  }

  Future<void> setHideInFullscreen(bool v) async {
    if (hideInFullscreen.value != v) {
      hideInFullscreen.value = v;
      await _saveState();
    }
  }

  switchPin() async {
    _pin.value = !_pin.value;
    // Save every time changed, as this func will not be called frequently
    await _saveState();
  }

  setPin(bool v) async {
    if (_pin.value != v) {
      _pin.value = v;
      // Save every time changed, as this func will not be called frequently
      await _saveState();
    }
  }

  Future<void> _saveState() async {
    bind.setLocalFlutterOption(
      k: kOptionRemoteMenubarState,
      v: jsonEncode({
        'pin': _pin.value,
        'hideInFullscreen': hideInFullscreen.value,
      }),
    );
  }
}

enum _ToolbarButtonTone {
  normal,
  active,
  recording,
  danger,
}

class _ToolbarTheme {
  static const Color blueColor = Color(0xFF2B7DE9);

  static const Color redColor = Color(0xFFEF4444);
  static const Color hoverRedColor = Color(0xFFDC2626);
  // kMinInteractiveDimension
  static const double height = 20.0;
  static const double dividerHeight = 12.0;

  static const double buttonSize = 28;
  static const double iconSize = 22;
  static const double materialIconSize = 17;
  static const double collapsedIconSize = 16;
  static const double buttonHMargin = 1.5;
  static const double buttonVMargin = 0;
  static const double iconRadius = 7;
  static const double capsuleRadius = 10;
  static const double capsulePaddingH = 6;
  static const double capsulePaddingV = 4;
  static const double edgeMargin = 4;

  static double dividerSpaceToAction = isWindows ? 8 : 14;

  static double menuBorderRadius = 8.0;
  static EdgeInsets menuPadding = isWindows
      ? const EdgeInsets.fromLTRB(4, 8, 4, 8)
      : const EdgeInsets.fromLTRB(6, 10, 6, 10);
  static const double menuButtonBorderRadius = 5.0;

  static bool isDark(BuildContext context) =>
      Theme.of(context).brightness == Brightness.dark;

  static Color surfaceColor(BuildContext context) => isDark(context)
      ? const Color(0xDE161D2A)
      : const Color(0xEBFFFFFF);

  static Color collapsedSurfaceColor(BuildContext context) => isDark(context)
      ? const Color(0xCC161D2A)
      : const Color(0xDCFFFFFF);

  static Color glassBorderColor(BuildContext context) => isDark(context)
      ? const Color(0x2BFFFFFF)
      : const Color(0x220F172A);

  static Color shadowColor(BuildContext context) => isDark(context)
      ? const Color(0x66000000)
      : const Color(0x260F172A);

  static Color hairlineColor(BuildContext context) => isDark(context)
      ? const Color(0x24FFFFFF)
      : const Color(0x1C0F172A);

  static Color iconColor(BuildContext context) => isDark(context)
      ? const Color(0xFFE2E8F0)
      : const Color(0xFF334155);

  static Color mutedIconColor(BuildContext context) => isDark(context)
      ? const Color(0xFF94A3B8)
      : const Color(0xFF64748B);

  static Color inverseIconColor(BuildContext context) => isDark(context)
      ? const Color(0xFF141B26)
      : Colors.white;

  static Color accentColor(BuildContext context) => isDark(context)
      ? const Color(0xFF60A5FA)
      : const Color(0xFF2B7DE9);

  static Color hoverFillColor(BuildContext context) => isDark(context)
      ? const Color(0x1FFFFFFF)
      : const Color(0x120F172A);

  static Color activeFillColor(BuildContext context) => isDark(context)
      ? const Color(0xFF3B82F6).withOpacity(0.24)
      : const Color(0xFF2B7DE9).withOpacity(0.14);

  static Color activeHoverFillColor(BuildContext context) => isDark(context)
      ? const Color(0xFF3B82F6).withOpacity(0.34)
      : const Color(0xFF2B7DE9).withOpacity(0.22);

  static Color dangerIdleIconColor(BuildContext context) => isDark(context)
      ? const Color(0xFFF87171)
      : const Color(0xFFDC2626);

  static ({Color bg, Color fg}) buttonColors(
    BuildContext context,
    _ToolbarButtonTone tone,
    bool hovered,
  ) {
    switch (tone) {
      case _ToolbarButtonTone.normal:
        return (
          bg: hovered ? hoverFillColor(context) : Colors.transparent,
          fg: iconColor(context),
        );
      case _ToolbarButtonTone.active:
        return (
          bg: hovered
              ? activeHoverFillColor(context)
              : activeFillColor(context),
          fg: accentColor(context),
        );
      case _ToolbarButtonTone.recording:
        return (
          bg: hovered ? hoverRedColor : redColor,
          fg: Colors.white,
        );
      case _ToolbarButtonTone.danger:
        return (
          bg: hovered ? redColor : Colors.transparent,
          fg: hovered ? Colors.white : dangerIdleIconColor(context),
        );
    }
  }

  static Color? dividerColor(BuildContext context) =>
      MyTheme.color(context).divider;

  static MenuStyle defaultMenuStyle(BuildContext context) {
    final dark = isDark(context);
    return MenuStyle(
      backgroundColor: WidgetStatePropertyAll(
        dark ? const Color(0xF51E2736) : const Color(0xFAFFFFFF),
      ),
      surfaceTintColor: const WidgetStatePropertyAll(Colors.transparent),
      elevation: const WidgetStatePropertyAll(8),
      shadowColor: WidgetStatePropertyAll(shadowColor(context)),
      side: WidgetStateProperty.all(BorderSide(
        width: 1,
        color: glassBorderColor(context),
      )),
      shape: WidgetStatePropertyAll(RoundedRectangleBorder(
          borderRadius:
              BorderRadius.circular(_ToolbarTheme.menuBorderRadius))),
      padding: WidgetStateProperty.all(_ToolbarTheme.menuPadding),
    );
  }

  static final defaultMenuButtonStyle = ButtonStyle(
    backgroundColor: const WidgetStatePropertyAll(Colors.transparent),
    padding: const WidgetStatePropertyAll(EdgeInsets.zero),
    overlayColor: const WidgetStatePropertyAll(Colors.transparent),
    minimumSize: const WidgetStatePropertyAll(Size.zero),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  );

  static Widget frostedCapsule({
    required BuildContext context,
    required Widget child,
    required BorderRadius borderRadius,
    bool collapsed = false,
  }) {
    final bg = collapsed
        ? collapsedSurfaceColor(context)
        : surfaceColor(context);
    return Container(
      decoration: BoxDecoration(
        borderRadius: borderRadius,
        boxShadow: [
          BoxShadow(
            color: shadowColor(context),
            blurRadius: collapsed ? 8 : 16,
            offset: Offset(0, collapsed ? 2 : 4),
            spreadRadius: collapsed ? -1 : -2,
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: borderRadius,
        child: BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 16.0, sigmaY: 16.0),
          child: Container(
            decoration: BoxDecoration(
              color: bg,
              border: Border.all(
                color: glassBorderColor(context),
                width: 1,
              ),
              borderRadius: borderRadius,
            ),
            child: child,
          ),
        ),
      ),
    );
  }
}

typedef DismissFunc = void Function();

class RemoteMenuEntry {
  static MenuEntryButton<String> insertLock(
    SessionID sessionId,
    EdgeInsets? padding, {
    DismissFunc? dismissFunc,
    DismissCallback? dismissCallback,
  }) {
    return MenuEntryButton<String>(
      childBuilder: (TextStyle? style) => Text(
        translate('Insert Lock'),
        style: style,
      ),
      proc: () {
        bind.sessionLockScreen(sessionId: sessionId);
        if (dismissFunc != null) {
          dismissFunc();
        }
      },
      padding: padding,
      dismissOnClicked: true,
      dismissCallback: dismissCallback,
    );
  }

  static insertCtrlAltDel(
    SessionID sessionId,
    EdgeInsets? padding, {
    DismissFunc? dismissFunc,
    DismissCallback? dismissCallback,
  }) {
    return MenuEntryButton<String>(
      childBuilder: (TextStyle? style) => Text(
        translate("Insert Ctrl + Alt + Del"),
        style: style,
      ),
      proc: () {
        bind.sessionCtrlAltDel(sessionId: sessionId);
        if (dismissFunc != null) {
          dismissFunc();
        }
      },
      padding: padding,
      dismissOnClicked: true,
      dismissCallback: dismissCallback,
    );
  }
}

class RemoteToolbar extends StatefulWidget {
  final String id;
  final FFI ffi;
  final ToolbarState state;
  final Function(int, Function(bool)) onEnterOrLeaveImageSetter;
  final Function(int) onEnterOrLeaveImageCleaner;
  final Function(VoidCallback) setRemoteState;

  RemoteToolbar({
    Key? key,
    required this.id,
    required this.ffi,
    required this.state,
    required this.onEnterOrLeaveImageSetter,
    required this.onEnterOrLeaveImageCleaner,
    required this.setRemoteState,
  }) : super(key: key);

  @override
  State<RemoteToolbar> createState() => _RemoteToolbarState();
}

class _RemoteToolbarState extends State<RemoteToolbar> {
  late Debouncer<int> _debouncerHide;
  bool _isCursorOverImage = false;
  final _fraction = 0.5.obs;
  final _edge = _ToolbarEdge.top.obs;
  final _dragging = false.obs;
  // Live drag preview: where the toolbar would dock if the user dropped now.
  final _previewEdge = Rxn<_ToolbarEdge>();
  final _previewFraction = Rxn<double>();
  // Measured size of the live toolbar, so the preview ghost matches reality
  // (collapsed handle vs expanded toolbar). Updated after every layout pass.
  final _toolbarSize = Rxn<Size>();
  final _toolbarKey = GlobalKey(debugLabel: 'remote_toolbar_root');
  // When false (default), the toolbar stays on the top edge and the drag
  // handle just slides it horizontally — preserving long-standing UX while
  // still fixing the bug where dragging only moved the handle. When true,
  // the user has opted into multi-edge docking with nearest-edge snap.
  // Kept in sync after settings-triggered rebuilds.
  final _multiEdgeEnabled = false.obs;
  final _dockingOptionsInitialized = false.obs;
  bool _pendingDockingOptionSync = false;
  int _dockingOptionSyncSerial = 0;
  int _dragEpoch = 0;

  // Zero-overlay fullscreen peek & entry hint state
  Worker? _fullscreenWorker;
  Timer? _peekDelayTimer;
  Timer? _peekHideTimer;
  Timer? _entryHintTimer;
  final _peeking = false.obs;
  final _showEntryHint = false.obs;
  bool _pointerOnPeekToolbar = false;
  int _openPeekMenuCount = 0;

  int get windowId => stateGlobal.windowId;

  void _setFullscreen(bool v) {
    stateGlobal.setFullscreen(v);
    // stateGlobal.fullscreen is RxBool now, no need to call setState.
    // setState(() {});
  }

  RxBool get collapse => widget.state.collapse;
  RxBool get hide => widget.state.hide;
  bool get pin => widget.state.pin;

  PeerInfo get pi => widget.ffi.ffiModel.pi;
  FfiModel get ffiModel => widget.ffi.ffiModel;

  triggerAutoHide() => _debouncerHide.value = _debouncerHide.value + 1;

  void _minimize() async =>
      await WindowController.fromWindowId(windowId).minimize();

  Future<void> _syncDockingOptions({required bool force}) async {
    final syncSerial = ++_dockingOptionSyncSerial;
    if (_dragging.isTrue) {
      _deferDockingOptionsSync();
      return;
    }
    final dragEpoch = _dragEpoch;

    // Use the canonical helper so the option's documented default semantics
    // apply (allow-* prefix => default false). Keeping it raw-string would
    // diverge from how _OptionCheckBox displays the same key.
    final multiEdgeEnabled =
        mainGetLocalBoolOptionSync(kOptionAllowMultiEdgeToolbarDock);
    final cached = _cachedToolbarDockingOptions(widget.ffi.sessionId);
    if (cached == null && pi.isSet.isFalse) {
      return;
    }
    final hadDockingOptions = cached != null;
    final wasMultiEdgeEnabled =
        cached?.multiEdgeEnabled ?? _multiEdgeEnabled.value;
    if (!force &&
        hadDockingOptions &&
        wasMultiEdgeEnabled == multiEdgeEnabled) {
      _pendingDockingOptionSync = false;
      return;
    }

    final savedFraction = await bind.sessionGetOption(
        sessionId: widget.ffi.sessionId, arg: kOptionRemoteMenubarFraction);
    // Backward compat: legacy horizontal-only position.
    final legacyFraction = await bind.sessionGetOption(
        sessionId: widget.ffi.sessionId, arg: _legacyRemoteMenubarDragX);
    if (!mounted || syncSerial != _dockingOptionSyncSerial) return;

    var nextEdge = _edge.value;
    var savedFractionForNextEdge = savedFraction;
    var keepCurrentPosition = false;
    if (!multiEdgeEnabled) {
      nextEdge = _ToolbarEdge.top;
    } else if (force || wasMultiEdgeEnabled || cached == null) {
      final edgeStr = await bind.sessionGetOption(
          sessionId: widget.ffi.sessionId, arg: kOptionRemoteMenubarEdge);
      if (!mounted || syncSerial != _dockingOptionSyncSerial) return;
      nextEdge = _parseToolbarEdge(edgeStr);
    } else {
      // The setting changed from top-only to multi-edge while this toolbar is
      // already visible. Keep its current position instead of jumping to the
      // last saved multi-edge dock.
      nextEdge = cached.edge;
      savedFractionForNextEdge = cached.fraction.toString();
      keepCurrentPosition = true;
    }

    final rawFraction = _toolbarRawFraction(
      multiEdgeEnabled: multiEdgeEnabled,
      edge: nextEdge,
      savedFraction: savedFractionForNextEdge,
      legacyFraction: legacyFraction,
    );
    // Clamp to the saved drag-bound contract so a corrupted or out-of-range
    // saved value can't bypass it until the user drags again.
    final dragLeft = double.tryParse(
            bind.mainGetLocalOption(key: kOptionRemoteMenubarDragLeft)) ??
        0.0;
    final dragRight = double.tryParse(
            bind.mainGetLocalOption(key: kOptionRemoteMenubarDragRight)) ??
        1.0;
    final fractionBounds =
        _fractionBoundsForEdge(nextEdge, dragLeft, dragRight);
    final nextFraction = (double.tryParse(rawFraction) ?? 0.5)
        .clamp(fractionBounds.left, fractionBounds.right)
        .toDouble();
    if (!mounted || syncSerial != _dockingOptionSyncSerial) return;
    if (_dragging.isTrue || dragEpoch != _dragEpoch) {
      _deferDockingOptionsSync();
      return;
    }
    _edge.value = nextEdge;
    _fraction.value = nextFraction;
    _multiEdgeEnabled.value = multiEdgeEnabled;
    _dockingOptionsInitialized.value = true;
    _cacheToolbarDockingOptions(
      sessionId: widget.ffi.sessionId,
      edge: nextEdge,
      fraction: nextFraction,
      multiEdgeEnabled: multiEdgeEnabled,
    );
    _pendingDockingOptionSync = false;
    if (!multiEdgeEnabled || keepCurrentPosition) {
      bind.sessionPeerOption(
        sessionId: widget.ffi.sessionId,
        name: kOptionRemoteMenubarEdge,
        value: _toolbarEdgeToString(nextEdge),
      );
      bind.sessionPeerOption(
        sessionId: widget.ffi.sessionId,
        name: kOptionRemoteMenubarFraction,
        value: nextFraction.toString(),
      );
    }
  }

  void _deferDockingOptionsSync() {
    _pendingDockingOptionSync = true;
    if (_dragging.isFalse) {
      _syncDockingOptionsAfterDragIfNeeded();
    }
  }

  void _markToolbarDragEpoch() {
    ++_dragEpoch;
  }

  void _syncDockingOptionsAfterDragIfNeeded() {
    if (!_pendingDockingOptionSync) return;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _syncDockingOptions(force: false);
    });
  }

  @override
  initState() {
    super.initState();

    final cached = _cachedToolbarDockingOptions(widget.ffi.sessionId);
    final multiEdgeEnabled =
        mainGetLocalBoolOptionSync(kOptionAllowMultiEdgeToolbarDock);
    final shouldResetToTop =
        cached != null && cached.multiEdgeEnabled && !multiEdgeEnabled;
    if (cached != null && !shouldResetToTop) {
      _edge.value = cached.edge;
      _fraction.value = cached.fraction;
      _multiEdgeEnabled.value = multiEdgeEnabled;
      _dockingOptionsInitialized.value = true;
    }

    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _syncDockingOptions(force: cached == null || shouldResetToTop);
      // Initialize toolbar states (collapse, hide) from session options
      widget.state.init(widget.ffi.sessionId);
    });

    _debouncerHide = Debouncer<int>(
      Duration(milliseconds: 5000),
      onChanged: _debouncerHideProc,
      initialValue: 0,
    );

    widget.onEnterOrLeaveImageSetter(identityHashCode(this), (enter) {
      if (enter) {
        triggerAutoHide();
        _isCursorOverImage = true;
      } else {
        _isCursorOverImage = false;
      }
    });

    _fullscreenWorker = ever<bool>(stateGlobal.fullscreen, _onFullscreenChanged);
    if (stateGlobal.fullscreen.isTrue &&
        useDesktopTitlebarControls(widget.ffi) &&
        widget.state.hideInFullscreen.isTrue) {
      _triggerFullscreenEntryHint();
    }
  }

  void _onFullscreenChanged(bool isFullscreen) {
    _peekDelayTimer?.cancel();
    _peekHideTimer?.cancel();
    _peeking.value = false;
    _pointerOnPeekToolbar = false;
    _openPeekMenuCount = 0;
    if (isFullscreen &&
        useDesktopTitlebarControls(widget.ffi) &&
        widget.state.hideInFullscreen.isTrue) {
      _triggerFullscreenEntryHint();
    } else {
      _entryHintTimer?.cancel();
      _showEntryHint.value = false;
    }
  }

  void _triggerFullscreenEntryHint() {
    _entryHintTimer?.cancel();
    _showEntryHint.value = true;
    _entryHintTimer = Timer(const Duration(milliseconds: 2200), () {
      if (mounted) {
        _showEntryHint.value = false;
      }
    });
  }

  void _onTopEdgeEnter() {
    _peekHideTimer?.cancel();
    if (_peeking.isTrue) return;
    _peekDelayTimer?.cancel();
    _peekDelayTimer = Timer(const Duration(milliseconds: 500), () {
      if (mounted &&
          stateGlobal.fullscreen.isTrue &&
          widget.state.hideInFullscreen.isTrue) {
        _peeking.value = true;
        _showEntryHint.value = false;
      }
    });
  }

  void _onTopEdgeExit() {
    _peekDelayTimer?.cancel();
  }

  void _onPeekToolbarEnter() {
    _pointerOnPeekToolbar = true;
    _peekHideTimer?.cancel();
  }

  void _onPeekToolbarExit() {
    _pointerOnPeekToolbar = false;
    _schedulePeekHide();
  }

  void _onPeekMenuOpen() {
    _openPeekMenuCount++;
    _peekHideTimer?.cancel();
  }

  void _onPeekMenuClose() {
    if (_openPeekMenuCount > 0) {
      _openPeekMenuCount--;
    }
    if (_openPeekMenuCount == 0 && !_pointerOnPeekToolbar) {
      _schedulePeekHide();
    }
  }

  void _schedulePeekHide() {
    _peekHideTimer?.cancel();
    if (_openPeekMenuCount > 0 || _pointerOnPeekToolbar) return;
    _peekHideTimer = Timer(const Duration(milliseconds: 450), () {
      if (mounted && !_pointerOnPeekToolbar && _openPeekMenuCount == 0) {
        _peeking.value = false;
      }
    });
  }

  @override
  void didUpdateWidget(covariant RemoteToolbar oldWidget) {
    super.didUpdateWidget(oldWidget);
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await _syncDockingOptions(force: false);
    });
  }

  _debouncerHideProc(int v) {
    if (!pin && collapse.isFalse && _isCursorOverImage && _dragging.isFalse) {
      collapse.value = true;
    }
  }

  @override
  dispose() {
    ++_dockingOptionSyncSerial;
    _fullscreenWorker?.dispose();
    _peekDelayTimer?.cancel();
    _peekHideTimer?.cancel();
    _entryHintTimer?.cancel();
    widget.onEnterOrLeaveImageCleaner(identityHashCode(this));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      // Wait for initialization to complete to prevent flickering
      if (!widget.state.initialized.value ||
          !_dockingOptionsInitialized.value) {
        return const SizedBox.shrink();
      }
      final desktopTitlebar = useDesktopTitlebarControls(widget.ffi);
      if (desktopTitlebar) {
        // Windowed desktop mode: zero floating overlay — controls live in the
        // window titlebar (`RemoteTitlebarControls`).
        if (stateGlobal.fullscreen.isFalse) {
          return const SizedBox.shrink();
        }
        // Fullscreen zero-overlay mode (default on): completely clean screen
        // with a 500ms top-edge peek fallback and a brief 2.2s entry hint.
        if (widget.state.hideInFullscreen.isTrue) {
          return _buildFullscreenZeroOverlay(context);
        }
      }
      // If toolbar is hidden (non-titlebar modes), return empty widget
      if (hide.value) {
        return const SizedBox.shrink();
      }
      final edge = _edge.value;
      final isHorizontal = _isHorizontalEdge(edge);

      // Measure the live toolbar after every layout so the preview ghost can
      // match its actual footprint (collapsed handle vs expanded toolbar).
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_dragging.isTrue) return;
        final ro = _toolbarKey.currentContext?.findRenderObject();
        if (ro is RenderBox && ro.hasSize) {
          final s = ro.size;
          if (_toolbarSize.value != s) _toolbarSize.value = s;
        }
      });

      final toolbar = Align(
        alignment: _alignmentForEdge(edge, _fraction.value),
        child: KeyedSubtree(
          key: _toolbarKey,
          child: collapse.isFalse
              ? _buildToolbar(context, edge, isHorizontal)
              : _buildDraggableCollapse(context, edge, isHorizontal),
        ),
      );

      // Always return the Stack — even when not dragging — so the toolbar's
      // position in the Element tree stays stable. Wrapping/unwrapping it
      // mid-drag was killing the Draggable's gesture state.
      return Stack(
        fit: StackFit.expand,
        children: [
          IgnorePointer(
            child: Obx(() {
              final pe = _previewEdge.value;
              final pf = _previewFraction.value;
              if (!_dragging.isTrue || pe == null || pf == null) {
                return const SizedBox.shrink();
              }
              return _buildDragPreview(context, pe, pf, _toolbarSize.value);
            }),
          ),
          toolbar,
        ],
      );
    });
  }

  Widget _buildFullscreenZeroOverlay(BuildContext context) {
    final shortcut = _builtinShortcutHint(
      kShortcutActionToggleFullscreen,
      'Ctrl+Alt+F',
      'Cmd+Option+F',
    );
    final hintText = translate('fullscreen_zero_overlay_hint')
        .replaceFirst('{}', shortcut ?? (isMacOS ? 'Cmd+Option+F' : 'Ctrl+Alt+F'));

    return Stack(
      fit: StackFit.expand,
      children: [
        // Invisible 3px top-center peek hotspot (0 visible pixels).
        Align(
          alignment: Alignment.topCenter,
          child: MouseRegion(
            opaque: false,
            onEnter: (_) => _onTopEdgeEnter(),
            onExit: (_) => _onTopEdgeExit(),
            child: const SizedBox(width: 280, height: 3),
          ),
        ),
        // Auto-fading 2.2s entry hint on entering zero-overlay fullscreen.
        Align(
          alignment: Alignment.topCenter,
          child: IgnorePointer(
            child: Obx(() {
              final visible = _showEntryHint.isTrue && _peeking.isFalse;
              return AnimatedOpacity(
                opacity: visible ? 1.0 : 0.0,
                duration: const Duration(milliseconds: 280),
                curve: Curves.easeOut,
                child: visible
                    ? Padding(
                        padding: const EdgeInsets.only(top: 14),
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 14, vertical: 7),
                          decoration: BoxDecoration(
                            color: const Color(0xD9111827),
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(
                              color: Colors.white.withOpacity(0.14),
                              width: 1,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withOpacity(0.32),
                                blurRadius: 12,
                                offset: const Offset(0, 4),
                              ),
                            ],
                          ),
                          child: Text(
                            hintText,
                            style: const TextStyle(
                              color: Color(0xFFF1F5F9),
                              fontSize: 12,
                              fontWeight: FontWeight.w500,
                              height: 1.2,
                            ),
                          ),
                        ),
                      )
                    : const SizedBox.shrink(),
              );
            }),
          ),
        ),
        // Peeked single-row frosted capsule (mounted only while actively peeking).
        Obx(() {
          if (_peeking.isFalse) {
            return const SizedBox.shrink();
          }
          return Align(
            alignment: Alignment.topCenter,
            child: TweenAnimationBuilder<double>(
              tween: Tween<double>(begin: 0.0, end: 1.0),
              duration: const Duration(milliseconds: 160),
              curve: Curves.easeOutCubic,
              builder: (context, t, child) => Transform.translate(
                offset: Offset(0, (1 - t) * -14),
                child: Opacity(opacity: t, child: child),
              ),
              child: _ToolbarMenuTracker(
                onMenuOpen: _onPeekMenuOpen,
                onMenuClose: _onPeekMenuClose,
                child: MouseRegion(
                  onEnter: (_) => _onPeekToolbarEnter(),
                  onExit: (_) => _onPeekToolbarExit(),
                  child: _buildToolbar(context, _ToolbarEdge.top, true,
                      isFullscreenPeek: true),
                ),
              ),
            ),
          );
        }),
      ],
    );
  }

  Widget _buildDragPreview(BuildContext context, _ToolbarEdge edge,
      double fraction, Size? measured) {
    final color = _ToolbarTheme.accentColor(context);
    // Use the measured live toolbar size so collapsed vs expanded looks
    // right. The current orientation may differ from the preview orientation
    // (e.g. dragging a top-docked toolbar toward the left edge), so swap the
    // long/short axes when previewing a different orientation.
    final previewSize = _toolbarSizeForEdge(edge, measured);
    return Align(
      alignment: _alignmentForEdge(edge, fraction),
      child: Container(
        width: previewSize.width,
        height: previewSize.height,
        decoration: BoxDecoration(
          color: color.withOpacity(0.12),
          borderRadius: BorderRadius.circular(_ToolbarTheme.capsuleRadius),
          border: Border.all(color: color.withOpacity(0.60), width: 1.5),
        ),
      ),
    );
  }

  Widget _buildDragHandleWidget(bool isHorizontal, {bool compact = false}) {
    return _ToolbarDragHandle(
      sessionId: widget.ffi.sessionId,
      dragging: _dragging,
      fraction: _fraction,
      edge: _edge,
      previewEdge: _previewEdge,
      previewFraction: _previewFraction,
      toolbarSize: _toolbarSize,
      markDragEpoch: _markToolbarDragEpoch,
      syncDockingOptionsAfterDragIfNeeded: _syncDockingOptionsAfterDragIfNeeded,
      isHorizontal: isHorizontal,
      multiEdgeEnabled: _multiEdgeEnabled.value,
      compact: compact,
    );
  }

  Widget _buildDraggableCollapse(
      BuildContext context, _ToolbarEdge edge, bool isHorizontal) {
    return Obx(() {
      if (collapse.isFalse && _dragging.isFalse) {
        triggerAutoHide();
      }
      final borderRadius = _collapseHandleBorderRadius(edge);
      final isFullscreen = stateGlobal.fullscreen;
      final axis = isHorizontal ? Axis.horizontal : Axis.vertical;
      return AnimatedOpacity(
        duration: const Duration(milliseconds: 120),
        opacity: _dragging.isTrue ? 0.25 : 1.0,
        child: _ToolbarTheme.frostedCapsule(
          context: context,
          borderRadius: borderRadius,
          collapsed: true,
          child: Padding(
            padding: isHorizontal
                ? const EdgeInsets.symmetric(horizontal: 6, vertical: 2)
                : const EdgeInsets.symmetric(horizontal: 2, vertical: 6),
            child: Flex(
              direction: axis,
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                _buildDragHandleWidget(isHorizontal, compact: true),
                _LatencyPill(
                  ffi: widget.ffi,
                  isHorizontal: isHorizontal,
                  compactDotOnly: true,
                ),
                Obx(() => collapse.isTrue
                    ? _MinimizedMonitorSwitchButton(
                        id: widget.id, ffi: widget.ffi)
                    : const Offstage()),
                Obx(() => _ToolbarActionIconButton(
                      icon: isFullscreen.isTrue
                          ? Icons.fullscreen_exit_rounded
                          : Icons.fullscreen_rounded,
                      tooltip: isFullscreen.isTrue
                          ? 'Exit Fullscreen'
                          : 'Fullscreen',
                      compact: true,
                      onPressed: () => _setFullscreen(!isFullscreen.value),
                    )),
                if (!isMacOS && !isWebDesktop)
                  Obx(() => Offstage(
                        offstage: isFullscreen.isFalse,
                        child: _ToolbarActionIconButton(
                          icon: Icons.remove_rounded,
                          tooltip: 'Minimize',
                          compact: true,
                          onPressed: _minimize,
                        ),
                      )),
                _ToolbarActionIconButton(
                  icon: _toolbarCollapseIcon(edge, true),
                  tooltip: 'Show Toolbar',
                  compact: true,
                  onPressed: () =>
                      widget.state.switchCollapse(widget.ffi.sessionId),
                ),
                if (isWebDesktop)
                  _ToolbarActionIconButton(
                    icon: Icons.close_rounded,
                    tooltip: 'Close',
                    compact: true,
                    tone: _ToolbarButtonTone.danger,
                    onPressed: () => closeConnection(id: widget.id),
                  ),
              ],
            ),
          ),
        ),
      );
    });
  }

  Widget _buildToolbar(
    BuildContext context,
    _ToolbarEdge edge,
    bool isHorizontal, {
    bool isFullscreenPeek = false,
  }) {
    final innerAxis = isHorizontal ? Axis.horizontal : Axis.vertical;
    final isFullscreen = stateGlobal.fullscreen;
    final desktopTitlebar = useDesktopTitlebarControls(widget.ffi);
    final capsuleRadius = BorderRadius.circular(_ToolbarTheme.capsuleRadius);

    final List<Widget> toolbarItems = [
      // Group 1: Drag anchor, pin toggle & live network latency pill
      if (!isFullscreenPeek) _buildDragHandleWidget(isHorizontal),
      if (!isFullscreenPeek) _PinMenu(state: widget.state),
      _LatencyPill(ffi: widget.ffi, isHorizontal: isHorizontal),
      _ToolbarDivider(isHorizontal: isHorizontal),

      // Group 2: Remote display, control actions, view & input settings
      Obx(() {
        final privacyModeState = PrivacyModeState.find(widget.id);
        if ((privacyModeState.isEmpty ||
                allowDisplaySwitchInPrivacyMode(pi, privacyModeState.value)) &&
            pi.displaysCount.value > 1 &&
            mainGetLocalBoolOptionSync(kOptionAllowMonitorSwitchMainToolbar)) {
          return _MainMonitorSwitchButton(id: widget.id, ffi: widget.ffi);
        } else {
          return const Offstage();
        }
      }),
      if (!isWebDesktop) _MobileActionMenu(ffi: widget.ffi),
      Obx(() {
        final privacyModeState = PrivacyModeState.find(widget.id);
        if ((privacyModeState.isEmpty ||
                allowDisplaySwitchInPrivacyMode(pi, privacyModeState.value)) &&
            pi.displaysCount.value > 1) {
          return _MonitorMenu(
              id: widget.id,
              ffi: widget.ffi,
              edge: edge,
              setRemoteState: widget.setRemoteState);
        } else {
          return const Offstage();
        }
      }),
      _ControlMenu(id: widget.id, ffi: widget.ffi, state: widget.state),
      if (bind.mainGetBuildinOption(key: kOptionHideToolbarDisplaySettings) !=
          'Y')
        _DisplayMenu(
          id: widget.id,
          ffi: widget.ffi,
          state: widget.state,
          setFullscreen: _setFullscreen,
        ),
      // Do not show keyboard for camera connection type.
      if (widget.ffi.connType == ConnType.defaultConn &&
          bind.mainGetBuildinOption(key: kOptionHideToolbarKeyboardSettings) !=
              'Y')
        _KeyboardMenu(id: widget.id, ffi: widget.ffi),
      _ToolbarDivider(isHorizontal: isHorizontal),

      // Group 3: Chat, active voice call & screen recording
      _ChatMenu(id: widget.id, ffi: widget.ffi),
      if (!isWeb) _VoiceCallMenu(id: widget.id, ffi: widget.ffi),
      if (!isWeb) const _RecordMenu(),
      _ToolbarDivider(isHorizontal: isHorizontal),

      // Group 4: Window actions (fullscreen, minimize, collapse) & disconnect
      Obx(() => _ToolbarActionIconButton(
            icon: isFullscreen.isTrue
                ? Icons.fullscreen_exit_rounded
                : Icons.fullscreen_rounded,
            tooltip: isFullscreen.isTrue ? 'Exit Fullscreen' : 'Fullscreen',
            tone: isFullscreen.isTrue
                ? _ToolbarButtonTone.active
                : _ToolbarButtonTone.normal,
            onPressed: () => _setFullscreen(!isFullscreen.value),
          )),
      if (!isMacOS && !isWebDesktop)
        Obx(() => Offstage(
              offstage: isFullscreen.isFalse,
              child: _ToolbarActionIconButton(
                icon: Icons.remove_rounded,
                tooltip: 'Minimize',
                onPressed: _minimize,
              ),
            )),
      if (desktopTitlebar && isFullscreen.isTrue)
        Obx(() => _ToolbarActionIconButton(
              icon: widget.state.hideInFullscreen.isTrue
                  ? Icons.push_pin_outlined
                  : Icons.visibility_off_outlined,
              tooltip: widget.state.hideInFullscreen.isTrue
                  ? 'Pin Toolbar'
                  : 'Hide toolbar in fullscreen',
              tone: widget.state.hideInFullscreen.isFalse
                  ? _ToolbarButtonTone.normal
                  : _ToolbarButtonTone.normal,
              onPressed: () {
                widget.state.switchHideInFullscreen();
                if (widget.state.hideInFullscreen.isTrue) {
                  _peeking.value = false;
                }
              },
            ))
      else
        _ToolbarActionIconButton(
          icon: _toolbarCollapseIcon(edge, false),
          tooltip: 'Hide Toolbar',
          onPressed: () => widget.state.switchCollapse(widget.ffi.sessionId),
        ),
      _CloseMenu(id: widget.id, ffi: widget.ffi),
    ];

    return Obx(() {
      if (collapse.isFalse && _dragging.isFalse) {
        triggerAutoHide();
      }
      return Padding(
        padding: const EdgeInsets.all(_ToolbarTheme.edgeMargin),
        child: AnimatedOpacity(
          duration: const Duration(milliseconds: 120),
          opacity: _dragging.isTrue ? 0.25 : 1.0,
          child: _ToolbarTheme.frostedCapsule(
            context: context,
            borderRadius: capsuleRadius,
            child: SingleChildScrollView(
              scrollDirection: innerAxis,
              child: Theme(
                data: themeData(),
                child: Padding(
                  padding: isHorizontal
                      ? const EdgeInsets.symmetric(
                          horizontal: _ToolbarTheme.capsulePaddingH,
                          vertical: _ToolbarTheme.capsulePaddingV,
                        )
                      : const EdgeInsets.symmetric(
                          horizontal: _ToolbarTheme.capsulePaddingV,
                          vertical: _ToolbarTheme.capsulePaddingH,
                        ),
                  child: Flex(
                    direction: innerAxis,
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: toolbarItems,
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    });
  }

  ThemeData themeData() {
    return Theme.of(context).copyWith(
      menuButtonTheme: MenuButtonThemeData(
        style: ButtonStyle(
          minimumSize: const WidgetStatePropertyAll(Size(64, 32)),
          textStyle: const WidgetStatePropertyAll(
            TextStyle(fontWeight: FontWeight.normal),
          ),
          shape: WidgetStatePropertyAll(RoundedRectangleBorder(
              borderRadius:
                  BorderRadius.circular(_ToolbarTheme.menuButtonBorderRadius))),
        ),
      ),
      dividerTheme: DividerThemeData(
        space: _ToolbarTheme.dividerSpaceToAction,
        color: _ToolbarTheme.dividerColor(context),
      ),
      menuBarTheme: const MenuBarThemeData(
        style: MenuStyle(
          backgroundColor: WidgetStatePropertyAll(Colors.transparent),
          shadowColor: WidgetStatePropertyAll(Colors.transparent),
          surfaceTintColor: WidgetStatePropertyAll(Colors.transparent),
          padding: WidgetStatePropertyAll(EdgeInsets.zero),
          elevation: WidgetStatePropertyAll(0),
          shape: WidgetStatePropertyAll(RoundedRectangleBorder()),
        ),
      ),
    );
  }
}

class _ToolbarDivider extends StatelessWidget {
  final bool isHorizontal;
  const _ToolbarDivider({Key? key, required this.isHorizontal})
      : super(key: key);

  @override
  Widget build(BuildContext context) {
    return Container(
      width: isHorizontal ? 1 : 16,
      height: isHorizontal ? 16 : 1,
      margin: isHorizontal
          ? const EdgeInsets.symmetric(horizontal: 4)
          : const EdgeInsets.symmetric(vertical: 4),
      color: _ToolbarTheme.hairlineColor(context),
    );
  }
}

class _LatencyPill extends StatefulWidget {
  final FFI ffi;
  final bool isHorizontal;
  final bool compactDotOnly;

  const _LatencyPill({
    Key? key,
    required this.ffi,
    required this.isHorizontal,
    this.compactDotOnly = false,
  }) : super(key: key);

  @override
  State<_LatencyPill> createState() => _LatencyPillState();
}

class _LatencyPillState extends State<_LatencyPill> {
  bool _hovered = false;

  Color _dotColor(int delayMs) {
    if (delayMs <= 50) return const Color(0xFF10B981);
    if (delayMs <= 150) return const Color(0xFFF59E0B);
    return const Color(0xFFEF4444);
  }

  Future<void> _toggleQualityMonitor() async {
    const option = 'show-quality-monitor';
    await bind.sessionToggleOption(
      sessionId: widget.ffi.sessionId,
      value: option,
    );
    widget.ffi.qualityMonitorModel.checkShowQualityMonitor(widget.ffi.sessionId);
  }

  String _buildTooltip(QualityMonitorData data, int delayMs) {
    final parts = <String>['${delayMs}ms'];
    final fps = data.fps?.trim();
    if (fps != null && fps.isNotEmpty) {
      parts.add('$fps FPS');
    }
    final speed = data.speed?.trim();
    if (speed != null && speed.isNotEmpty) {
      parts.add(speed);
    }
    final codec = data.codecFormat?.trim();
    if (codec != null && codec.isNotEmpty) {
      parts.add(codec);
    }
    return '${parts.join(' · ')}\n${translate('Show quality monitor')}';
  }

  @override
  Widget build(BuildContext context) {
    final model = widget.ffi.qualityMonitorModel;
    return AnimatedBuilder(
      animation: model,
      builder: (context, _) {
        final rawDelay = model.data.delay?.trim();
        final delayMs = rawDelay != null ? int.tryParse(rawDelay) : null;
        if (delayMs == null) {
          return const SizedBox.shrink();
        }
        final dotColor = _dotColor(delayMs);
        final dark = _ToolbarTheme.isDark(context);
        final active = model.show;
        final bg = active
            ? (_hovered
                ? _ToolbarTheme.activeHoverFillColor(context)
                : _ToolbarTheme.activeFillColor(context))
            : (_hovered
                ? _ToolbarTheme.hoverFillColor(context)
                : (widget.compactDotOnly
                    ? Colors.transparent
                    : (dark
                        ? Colors.white.withOpacity(0.06)
                        : const Color(0x0B0F172A))));
        final showLabel = !widget.compactDotOnly && widget.isHorizontal;
        final dotSize = widget.compactDotOnly ? 6.0 : 6.5;

        return Padding(
          padding: EdgeInsets.symmetric(
            horizontal: widget.compactDotOnly ? 2 : _ToolbarTheme.buttonHMargin,
            vertical: widget.compactDotOnly ? 0 : _ToolbarTheme.buttonVMargin,
          ),
          child: Tooltip(
            message: _buildTooltip(model.data, delayMs),
            waitDuration: const Duration(milliseconds: 300),
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              onEnter: (_) => setState(() => _hovered = true),
              onExit: (_) => setState(() => _hovered = false),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _toggleQualityMonitor,
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 120),
                  curve: Curves.easeOut,
                  height: widget.compactDotOnly ? 20 : 24,
                  width: showLabel
                      ? null
                      : (widget.compactDotOnly ? 18 : _ToolbarTheme.buttonSize),
                  padding: showLabel
                      ? const EdgeInsets.symmetric(horizontal: 6)
                      : EdgeInsets.zero,
                  decoration: BoxDecoration(
                    color: bg,
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Container(
                        width: dotSize,
                        height: dotSize,
                        decoration: BoxDecoration(
                          color: dotColor,
                          shape: BoxShape.circle,
                          boxShadow: [
                            BoxShadow(
                              color: dotColor.withOpacity(0.45),
                              blurRadius: 4,
                            ),
                          ],
                        ),
                      ),
                      if (showLabel) ...[
                        const SizedBox(width: 4),
                        SizedBox(
                          width: 38,
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            alignment: Alignment.centerRight,
                            child: Text(
                              '${delayMs}ms',
                              maxLines: 1,
                              softWrap: false,
                              style: TextStyle(
                                fontSize: 11,
                                height: 1.1,
                                fontWeight: FontWeight.w600,
                                color: active
                                    ? _ToolbarTheme.accentColor(context)
                                    : _ToolbarTheme.iconColor(context),
                                fontFeatures: const [
                                  ui.FontFeature.tabularFigures(),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _ToolbarActionIconButton extends StatefulWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final _ToolbarButtonTone tone;
  final bool compact;

  const _ToolbarActionIconButton({
    Key? key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.tone = _ToolbarButtonTone.normal,
    this.compact = false,
  }) : super(key: key);

  @override
  State<_ToolbarActionIconButton> createState() =>
      _ToolbarActionIconButtonState();
}

class _ToolbarActionIconButtonState extends State<_ToolbarActionIconButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final colors = _ToolbarTheme.buttonColors(context, widget.tone, _hovered);
    final double boxSize = widget.compact ? 22 : _ToolbarTheme.buttonSize;
    final double iconSz = widget.compact
        ? _ToolbarTheme.collapsedIconSize
        : _ToolbarTheme.materialIconSize;
    final double radius = widget.compact ? 5 : _ToolbarTheme.iconRadius;

    final inner = MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onPressed,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          curve: Curves.easeOut,
          width: boxSize,
          height: boxSize,
          decoration: BoxDecoration(
            color: colors.bg,
            borderRadius: BorderRadius.circular(radius),
          ),
          alignment: Alignment.center,
          child: Icon(
            widget.icon,
            size: iconSz,
            color: colors.fg,
          ),
        ),
      ),
    );

    final wrapped = widget.tooltip.isEmpty
        ? inner
        : Tooltip(
            message: translate(widget.tooltip),
            waitDuration: const Duration(milliseconds: 350),
            child: inner,
          );

    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: widget.compact ? 1 : _ToolbarTheme.buttonHMargin,
        vertical: widget.compact ? 0 : _ToolbarTheme.buttonVMargin,
      ),
      child: wrapped,
    );
  }
}

class _PinMenu extends StatelessWidget {
  final ToolbarState state;
  const _PinMenu({Key? key, required this.state}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return Obx(
      () => _IconMenuButton(
        assetName: state.pin ? "assets/pinned.svg" : "assets/unpinned.svg",
        tooltip: state.pin ? 'Unpin Toolbar' : 'Pin Toolbar',
        onPressed: state.switchPin,
        tone: state.pin ? _ToolbarButtonTone.active : _ToolbarButtonTone.normal,
      ),
    );
  }
}

class _MobileActionMenu extends StatelessWidget {
  final FFI ffi;
  const _MobileActionMenu({Key? key, required this.ffi}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    if (!ffi.ffiModel.isPeerAndroid) return const Offstage();
    return Obx(() => _IconMenuButton(
          assetName: 'assets/actions_mobile.svg',
          tooltip: 'Mobile Actions',
          onPressed: () => ffi.dialogManager.setMobileActionsOverlayVisible(
              !ffi.dialogManager.mobileActionsOverlayVisible.value),
          tone: ffi.dialogManager.mobileActionsOverlayVisible.isTrue
              ? _ToolbarButtonTone.active
              : _ToolbarButtonTone.normal,
        ));
  }
}

class _MonitorCycle {
  final String id;
  final FFI ffi;
  const _MonitorCycle(this.id, this.ffi);

  PeerInfo get _pi => ffi.ffiModel.pi;
  int get total => _pi.displays.length;
  int get _current => CurrentDisplayState.find(id).value;
  bool get _inRange => _current >= 0 && _current < total;

  String get label => _inRange ? '${_current + 1}' : '*';
  String get tooltip => '${translate('Switch display')} ($label/$total)';

  void next() {
    final t = total;
    if (t < 2) return;
    final from = _inRange ? _current : -1;
    final target = (from + 1) % t;
    final isChooseDisplayToOpenInNewWindow = _pi.isSupportMultiDisplay &&
        bind.sessionGetDisplaysAsIndividualWindows(sessionId: ffi.sessionId) ==
            'Y';
    if (isChooseDisplayToOpenInNewWindow) {
      openMonitorInNewTabOrWindow(target, ffi.id, _pi);
    } else {
      openMonitorInTheSameTab(target, ffi, _pi, updateCursorPos: false);
    }
  }
}

class _MainMonitorSwitchButton extends StatelessWidget {
  final String id;
  final FFI ffi;

  const _MainMonitorSwitchButton({
    Key? key,
    required this.id,
    required this.ffi,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    final cycle = _MonitorCycle(id, ffi);
    return Obx(() {
      if (cycle.total < 2) return const Offstage();
      final label = cycle.label;
      final fgColor = _ToolbarTheme.iconColor(context);
      final labelColor = _ToolbarTheme.inverseIconColor(context);

      return _IconMenuButton(
        tooltip: cycle.tooltip,
        onPressed: cycle.next,
        icon: SizedBox(
          width: _ToolbarTheme.iconSize,
          height: _ToolbarTheme.iconSize,
          child: Stack(
            alignment: const Alignment(0, -0.14),
            children: [
              SvgPicture.asset(
                'assets/display_switcher.svg',
                colorFilter: ColorFilter.mode(fgColor, BlendMode.srcIn),
                width: _ToolbarTheme.iconSize,
                height: _ToolbarTheme.iconSize,
              ),
              Text(
                label,
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: labelColor,
                  fontSize: 9.5,
                  height: 1,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ],
          ),
        ),
      );
    });
  }
}

class _MonitorMenu extends StatelessWidget {
  final String id;
  final FFI ffi;
  final _ToolbarEdge edge;
  final Function(VoidCallback) setRemoteState;
  const _MonitorMenu({
    Key? key,
    required this.id,
    required this.ffi,
    required this.edge,
    required this.setRemoteState,
  }) : super(key: key);

  bool get showMonitorsToolbar =>
      bind.mainGetUserDefaultOption(key: kKeyShowMonitorsToolbar) == 'Y';

  bool get supportIndividualWindows =>
      !isWeb && ffi.ffiModel.pi.isSupportMultiDisplay;

  @override
  Widget build(BuildContext context) {
    final child = showMonitorsToolbar
        ? buildMultiMonitorMenu(context)
        : Obx(() => buildMonitorMenu(context));
    final quarterTurns = _monitorMenuQuarterTurns(edge);
    if (quarterTurns == 0) return child;
    return RotatedBox(
      quarterTurns: quarterTurns,
      child: child,
    );
  }

  Widget buildMonitorMenu(BuildContext context) {
    final width = SimpleWrapper<double>(0);
    final monitorsIcon = globalMonitorsWidget(
      context,
      width,
      Colors.white,
      _ToolbarTheme.blueColor,
    );
    return _IconSubmenuButton(
        tooltip: 'Select Monitor',
        icon: monitorsIcon,
        ffi: ffi,
        width: width.value,
        menuStyle: _ToolbarTheme.defaultMenuStyle(context).copyWith(
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(horizontal: 6, vertical: 6),
          ),
        ),
        menuChildrenGetter: (_) => [buildMonitorSubmenuWidget(context)]);
  }

  Widget buildMultiMonitorMenu(BuildContext context) {
    return Row(children: buildMonitorList(context, true));
  }

  Widget buildMonitorSubmenuWidget(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(children: buildMonitorList(context, false)),
        supportIndividualWindows ? Divider() : Offstage(),
        supportIndividualWindows ? chooseDisplayBehavior() : Offstage(),
      ],
    );
  }

  Widget chooseDisplayBehavior() {
    final value =
        bind.sessionGetDisplaysAsIndividualWindows(sessionId: ffi.sessionId) ==
            'Y';
    return CkbMenuButton(
        value: value,
        onChanged: (value) async {
          if (value == null) return;
          await bind.sessionSetDisplaysAsIndividualWindows(
              sessionId: ffi.sessionId, value: value ? 'Y' : 'N');
        },
        ffi: ffi,
        child: Text(translate('Show displays as individual windows')));
  }

  buildOneMonitorButton(BuildContext context, int i, int curDisplay) => Text(
        '${i + 1}',
        style: TextStyle(
          color: i == curDisplay
              ? Colors.white
              : _ToolbarTheme.inverseIconColor(context),
          fontSize: 10.5,
          height: 1,
          fontWeight: FontWeight.bold,
        ),
      );

  List<Widget> buildMonitorList(BuildContext context, bool isMulti) {
    final List<Widget> monitorList = [];
    final pi = ffi.ffiModel.pi;

    buildMonitorButton(int i) => Obx(() {
          RxInt display = CurrentDisplayState.find(id);

          final isAllMonitors = i == kAllDisplayValue;
          final isActive = i == display.value;
          final width = SimpleWrapper<double>(0);
          Widget? monitorsIcon;
          if (isAllMonitors) {
            monitorsIcon = globalMonitorsWidget(
              context,
              width,
              Colors.white,
              _ToolbarTheme.blueColor,
            );
          }
          final screenColor = isActive
              ? _ToolbarTheme.blueColor
              : _ToolbarTheme.iconColor(context);
          return _IconMenuButton(
            tooltip: isMulti
                ? ''
                : isAllMonitors
                    ? 'All monitors'
                    : '#{${i + 1}} monitor',
            hMargin: isMulti ? null : 4,
            vMargin: isMulti ? null : 6,
            topLevel: false,
            tone: isActive
                ? _ToolbarButtonTone.active
                : _ToolbarButtonTone.normal,
            width: isAllMonitors ? width.value : null,
            icon: isAllMonitors
                ? monitorsIcon
                : Container(
                    alignment: AlignmentDirectional.center,
                    constraints:
                        const BoxConstraints(minHeight: _ToolbarTheme.height),
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        SvgPicture.asset(
                          "assets/screen.svg",
                          width: _ToolbarTheme.iconSize,
                          height: _ToolbarTheme.iconSize,
                          colorFilter:
                              ColorFilter.mode(screenColor, BlendMode.srcIn),
                        ),
                        Obx(() =>
                            buildOneMonitorButton(context, i, display.value)),
                      ],
                    ),
                  ),
            onPressed: () => onPressed(i, pi, isMulti),
          );
        });

    for (int i = 0; i < pi.displays.length; i++) {
      monitorList.add(buildMonitorButton(i));
    }
    if (supportIndividualWindows && pi.displays.length > 1) {
      monitorList.add(buildMonitorButton(kAllDisplayValue));
    }
    return monitorList;
  }

  globalMonitorsWidget(
    BuildContext context,
    SimpleWrapper<double> width,
    Color activeTextColor,
    Color activeBgColor,
  ) {
    getMonitors() {
      final pi = ffi.ffiModel.pi;
      RxInt display = CurrentDisplayState.find(id);
      final rect = ffi.ffiModel.globalDisplaysRect();
      if (rect == null) {
        return const Offstage();
      }

      final dark = _ToolbarTheme.isDark(context);
      final scale = _ToolbarTheme.buttonSize / rect.height * 0.72;
      final height = rect.height * scale;
      final startY = (_ToolbarTheme.buttonSize - height) * 0.5;
      final startX = startY;

      final children = <Widget>[];
      for (var i = 0; i < pi.displays.length; i++) {
        final d = pi.displays[i];
        double s = d.scale;
        int dWidth = d.width.toDouble() ~/ s;
        int dHeight = d.height.toDouble() ~/ s;
        final fontSize = (dWidth * scale < dHeight * scale
                ? dWidth * scale
                : dHeight * scale) *
            0.62;
        final isSelected = display.value == i;
        children.add(Positioned(
          left: (d.x - rect.left) * scale + startX,
          top: (d.y - rect.top) * scale + startY,
          width: dWidth * scale,
          height: dHeight * scale,
          child: Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(2),
              border: Border.all(
                color: isSelected
                    ? activeBgColor
                    : _ToolbarTheme.mutedIconColor(context).withOpacity(0.6),
                width: 1.0,
              ),
              color: isSelected
                  ? activeBgColor
                  : (dark
                      ? Colors.white.withOpacity(0.14)
                      : const Color(0xFFE2E8F0)),
            ),
            child: Center(
                child: Text(
              '${i + 1}',
              style: TextStyle(
                color: isSelected
                    ? activeTextColor
                    : _ToolbarTheme.iconColor(context),
                fontSize: fontSize,
                fontWeight: FontWeight.bold,
              ),
            )),
          ),
        ));
      }
      width.value = rect.width * scale + startX * 2;
      return SizedBox(
        width: width.value,
        height: height + startY * 2,
        child: Stack(
          children: children,
        ),
      );
    }

    return Stack(
      alignment: Alignment.center,
      children: [
        const SizedBox(height: _ToolbarTheme.buttonSize),
        getMonitors(),
      ],
    );
  }

  onPressed(int i, PeerInfo pi, bool isMulti) {
    if (!isMulti) {
      // If show monitors in toolbar(`buildMultiMonitorMenu()`), then the menu will dismiss automatically.
      _menuDismissCallback(ffi);
    }
    RxInt display = CurrentDisplayState.find(id);
    if (display.value != i) {
      final isChooseDisplayToOpenInNewWindow = pi.isSupportMultiDisplay &&
          bind.sessionGetDisplaysAsIndividualWindows(
                  sessionId: ffi.sessionId) ==
              'Y';
      if (isChooseDisplayToOpenInNewWindow) {
        openMonitorInNewTabOrWindow(i, ffi.id, pi);
      } else {
        openMonitorInTheSameTab(i, ffi, pi, updateCursorPos: !isMulti);
      }
    }
  }
}

class _ControlMenu extends StatelessWidget {
  final String id;
  final FFI ffi;
  final ToolbarState state;
  _ControlMenu(
      {Key? key, required this.id, required this.ffi, required this.state})
      : super(key: key);

  static List<Widget> buildMenuChildren(
      BuildContext context, String id, FFI ffi) {
    return toolbarControls(context, id, ffi).map((e) {
      if (e.divider) {
        return Divider();
      } else {
        final hint = e.actionId == null
            ? null
            : ShortcutDisplay.formatFor(e.actionId!);
        final child = hint == null
            ? e.child
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(child: e.child),
                  Flexible(
                    child: Padding(
                      padding: const EdgeInsets.only(left: 16),
                      child: Text(
                        hint,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: Theme.of(context).hintColor,
                            ),
                      ),
                    ),
                  ),
                ],
              );
        return MenuButton(
            child: child,
            onPressed: e.onPressed,
            ffi: ffi,
            trailingIcon: e.trailingIcon);
      }
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    return _IconSubmenuButton(
        tooltip: 'Control Actions',
        svg: "assets/actions.svg",
        ffi: ffi,
        menuChildrenGetter: (_) => buildMenuChildren(context, id, ffi));
  }
}

class ScreenAdjustor {
  final String id;
  final FFI ffi;
  final VoidCallback cbExitFullscreen;
  window_size.Screen? _screen;
  Size? _waylandMaximizedWorkAreaSize;
  Rect? _waylandWorkAreaScreenFrame;
  double? _waylandWorkAreaScaleFactor;
  Rect? _x11WorkArea;
  Rect? _x11WorkAreaScreenFrame;
  double? _x11WorkAreaScaleFactor;

  ScreenAdjustor({
    required this.id,
    required this.ffi,
    required this.cbExitFullscreen,
  });

  bool get isFullscreen => stateGlobal.fullscreen.isTrue;
  int get windowId => stateGlobal.windowId;

  Future<bool?> isWindowMaximized() async {
    try {
      return await WindowController.fromWindowId(windowId).isMaximized();
    } catch (_) {
      // The delayed resolution callback may run after the window is disposed.
      return null;
    }
  }

  adjustWindow(BuildContext context) {
    return futureBuilder(
        future: isWindowCanBeAdjusted(context),
        hasData: (data) {
          final visible = data as bool;
          if (!visible) return Offstage();
          return Column(
            children: [
              MenuButton(
                  child: Text(translate('Adjust Window')),
                  onPressed: () => doAdjustWindow(context),
                  ffi: ffi),
              Divider(),
            ],
          );
        });
  }

  // Linux screen and work-area coordinates can use different units or become
  // unreliable across Wayland/X11 state changes, so normalize reported frames
  // and cache usable work-area measurements before sizing the window.

  Future<void> _updateLinuxWorkAreaCache({
    required window_size.Screen screen,
    required Rect wndRect,
    required bool isWayland,
    required bool isX11,
    required bool forMenu,
  }) async {
    if (isWayland &&
        (_waylandWorkAreaScreenFrame != screen.frame ||
            _waylandWorkAreaScaleFactor != screen.scaleFactor)) {
      _waylandMaximizedWorkAreaSize = null;
      _waylandWorkAreaScreenFrame = screen.frame;
      _waylandWorkAreaScaleFactor = screen.scaleFactor;
    }
    if (isWayland &&
        forMenu &&
        !isFullscreen &&
        await isWindowMaximized() == true) {
      _waylandMaximizedWorkAreaSize = wndRect.size;
    }
    if (isX11 &&
        (_x11WorkAreaScreenFrame != screen.frame ||
            _x11WorkAreaScaleFactor != screen.scaleFactor)) {
      _x11WorkArea = null;
      _x11WorkAreaScreenFrame = screen.frame;
      _x11WorkAreaScaleFactor = screen.scaleFactor;
    }
    if (isX11 && forMenu && !isFullscreen) {
      _x11WorkArea = screen.visibleFrame;
    }
  }

  Future<Rect?> _getEffectiveScreenFrame({
    required window_size.Screen screen,
    required bool isWayland,
    required bool isX11,
    required bool forMenu,
  }) async {
    Rect frameRect = screen.visibleFrame;
    if (isMacOS && forMenu && isFullscreen) {
      List<double>? workArea;
      try {
        workArea = await kMacOSPermChannel
            .invokeListMethod<double>('getMacOSWorkAreaSize');
      } catch (_) {
        return null;
      }
      if (workArea == null || workArea.length != 2) {
        return null;
      }
      frameRect = Rect.fromLTWH(
        frameRect.left,
        frameRect.top,
        workArea[0] < frameRect.width ? workArea[0] : frameRect.width,
        workArea[1] < frameRect.height ? workArea[1] : frameRect.height,
      );
    }
    final x11WorkArea = _x11WorkArea;
    if (isX11 &&
        forMenu &&
        isFullscreen &&
        x11WorkArea != null &&
        (x11WorkArea.width < frameRect.width ||
            x11WorkArea.height < frameRect.height)) {
      frameRect = x11WorkArea;
    }
    final screenScale = screen.scaleFactor;
    if (isWayland && screenScale > 1.01) {
      String monitorLayoutMode;
      try {
        monitorLayoutMode =
            await bind.mainGetCommon(key: 'gnome-monitor-layout-mode');
      } catch (_) {
        monitorLayoutMode = '';
      }
      if (monitorLayoutMode == 'physical') {
        frameRect = Rect.fromLTRB(
          frameRect.left / screenScale,
          frameRect.top / screenScale,
          frameRect.right / screenScale,
          frameRect.bottom / screenScale,
        );
      }
    }
    return frameRect;
  }

  Future<Rect?> _getAdjustedWindowFrame(Size mediaSize,
      {bool forMenu = false}) async {
    final screen = _screen;
    if (screen != null) {
      // Windows window frames use physical pixels while Flutter view sizes are
      // logical. macOS and Linux window frames use the same units as Flutter.
      double scale = isWindows ? screen.scaleFactor : 1.0;
      final Rect wndRect;
      try {
        wndRect = await WindowController.fromWindowId(windowId).getFrame();
      } catch (e) {
        debugPrint("Failed to get frame of window $windowId, it may be hidden");
        return null;
      }
      // On Windows, wndRect is GetWindowRect while mediaSize is GetClientRect.
      // https://stackoverflow.com/a/7561083
      double magicWidth =
          wndRect.right - wndRect.left - mediaSize.width * scale;
      double magicHeight =
          wndRect.bottom - wndRect.top - mediaSize.height * scale;
      final canvasModel = ffi.canvasModel;
      // canvasModel.scale is the rendered scale and already applies kIgnoreDpi.
      // Use it instead of the remote source resolution.
      final isWayland = isLinux && bind.mainCurrentIsWayland();
      final isX11 = isLinux && !isWayland;
      await _updateLinuxWorkAreaCache(
        screen: screen,
        wndRect: wndRect,
        isWayland: isWayland,
        isX11: isX11,
        forMenu: forMenu,
      );
      if (isWindows && forMenu && isFullscreen) {
        // desktop_multi_window's hidden title bar keeps 8 physical pixels on
        // each horizontal edge and at the bottom, plus up to 1px at the top.
        // Fullscreen removes these in WM_NCCALCSIZE, so predict the restored
        // frame's worst-case padding when deciding whether to show the menu.
        magicWidth = 16.0;
        magicHeight = 9.0;
      }
      double horizontalEdges;
      double verticalEdges;
      if (forMenu && (isLinux || ((isMacOS || isWindows) && isFullscreen))) {
        // Linux Adjust Window unmaximizes; macOS and Windows exit fullscreen
        // before resizing. Predict the restored normal-window edges when
        // deciding whether to show the menu item.
        final resizePadding = isLinux && !kUseCompatibleUiMode
            ? kDragToResizeAreaPaddingSize
            : 0.0;
        final windowEdge = kWindowBorderWidth + resizePadding;
        horizontalEdges = windowEdge * 2;
        verticalEdges = kDesktopRemoteTabBarHeight + windowEdge * 2;
      } else {
        horizontalEdges = CanvasModel.leftToEdge + CanvasModel.rightToEdge;
        verticalEdges = CanvasModel.topToEdge + CanvasModel.bottomToEdge;
      }
      final width = (canvasModel.getDisplayWidth() * canvasModel.scale +
                  horizontalEdges) *
              scale +
          magicWidth;
      final height =
          (canvasModel.getDisplayHeight() * canvasModel.scale + verticalEdges) *
                  scale +
              magicHeight;
      double left = wndRect.left + (wndRect.width - width) / 2;
      double top = wndRect.top + (wndRect.height - height) / 2;

      final frameRect = await _getEffectiveScreenFrame(
        screen: screen,
        isWayland: isWayland,
        isX11: isX11,
        forMenu: forMenu,
      );
      if (frameRect == null) {
        return null;
      }
      var availableSize = frameRect.size;
      if (isWayland && forMenu && _waylandMaximizedWorkAreaSize != null) {
        final cachedSize = _waylandMaximizedWorkAreaSize!;
        availableSize = Size(
          cachedSize.width < availableSize.width
              ? cachedSize.width
              : availableSize.width,
          cachedSize.height < availableSize.height
              ? cachedSize.height
              : availableSize.height,
        );
      }
      // A window frame cannot be smaller than its client area. Tolerate small
      // floating-point differences; larger negative values mean the native
      // frame and Flutter view metrics are not synchronized.
      if (magicWidth < -0.1 || magicHeight < -0.1) {
        return null;
      }
      // Reject implausibly small targets to avoid hiding the window.
      if (width < 300 || height < 300) {
        return null;
      }
      // The remote size may change after the menu is built. Reject targets
      // that exceed the available area.
      final exceedsScreen =
          width > availableSize.width || height > availableSize.height;
      if (exceedsScreen) {
        return null;
      }
      if (left < frameRect.left) {
        left = frameRect.left;
      }
      if (top < frameRect.top) {
        top = frameRect.top;
      }
      if ((left + width) > frameRect.right) {
        left = frameRect.right - width;
      }
      if ((top + height) > frameRect.bottom) {
        top = frameRect.bottom - height;
      }
      return Rect.fromLTWH(left, top, width, height);
    }
    return null;
  }

  doAdjustWindow([BuildContext? context]) async {
    // A resolution change is adjusted after a delay, when the menu context may
    // already be disposed. Each desktop_multi_window window has its own engine,
    // so that engine's first view is the current window.
    final views = WidgetsBinding.instance.platformDispatcher.views;
    if (context == null && views.isEmpty) {
      return;
    }
    final view = context != null ? View.of(context) : views.first;
    await updateScreen();
    if (_screen != null) {
      final wc = WindowController.fromWindowId(windowId);
      final wasFullscreen = isFullscreen;
      cbExitFullscreen();
      if (wasFullscreen) {
        // Wait for the native fullscreen exit to update the window frame.
        await Future.delayed(Duration(milliseconds: 700));
        await updateScreen();
      }
      if (isLinux) {
        final isMaximized = await isWindowMaximized();
        if (isMaximized == null) {
          return;
        }
        if (isMaximized == true) {
          // setFrame may be ignored while the native window is maximized.
          try {
            await wc.unmaximize();
          } catch (_) {
            return;
          }
          stateGlobal.setMaximized(false);
          // Wait for the window manager and Flutter view metrics to reflect
          // the restored window before calculating and setting its frame.
          await Future.delayed(Duration(milliseconds: 300));
          await updateScreen();
        }
      }
      final mediaSize = MediaQueryData.fromView(view).size;
      final frame = await _getAdjustedWindowFrame(mediaSize);
      if (frame == null) {
        return;
      }
      try {
        await wc.setFrame(frame);
      } catch (_) {
        return;
      }
      stateGlobal.setMaximized(false);
    }
  }

  updateScreen() async {
    _screen = await _getCurrentScreen();
  }

  Future<window_size.Screen?> _getCurrentScreen() async {
    try {
      return (await window_size.getWindowInfo()).screen;
    } catch (e) {
      debugPrint('Failed to get current window screen: $e');
      return null;
    }
  }

  Future<bool> isWindowCanBeAdjusted([BuildContext? context]) async {
    if (isWeb) {
      return false;
    }
    // Capture the view before awaiting because the menu context may be disposed.
    final views = WidgetsBinding.instance.platformDispatcher.views;
    if (context == null && views.isEmpty) {
      return false;
    }
    final view = context != null ? View.of(context) : views.first;
    final mediaSize = MediaQueryData.fromView(view).size;
    final viewStyle =
        await bind.sessionGetViewStyle(sessionId: ffi.sessionId) ?? '';
    if (viewStyle != kRemoteViewStyleOriginal) {
      return false;
    }
    final remoteCount = RemoteCountState.find().value;
    if (remoteCount != 1) {
      return false;
    }
    await updateScreen();
    if (_screen == null) {
      return false;
    }
    return await _getAdjustedWindowFrame(mediaSize, forMenu: true) != null;
  }
}

class _DisplayMenu extends StatefulWidget {
  final String id;
  final FFI ffi;
  final ToolbarState state;
  final Function(bool) setFullscreen;
  final bool asSubmenuItem;
  final Widget? leadingIcon;
  const _DisplayMenu({
    required this.id,
    required this.ffi,
    required this.state,
    required this.setFullscreen,
    this.asSubmenuItem = false,
    this.leadingIcon,
  });

  @override
  State<_DisplayMenu> createState() => _DisplayMenuState();
}

class _DisplayMenuState extends State<_DisplayMenu> {
  final RxInt _customPercent = 100.obs;
  late final ScreenAdjustor _screenAdjustor = ScreenAdjustor(
    id: widget.id,
    ffi: widget.ffi,
    cbExitFullscreen: () => widget.setFullscreen(false),
  );

  int get windowId => stateGlobal.windowId;
  Map<String, bool> get perms => widget.ffi.ffiModel.permissions;
  PeerInfo get pi => widget.ffi.ffiModel.pi;
  FfiModel get ffiModel => widget.ffi.ffiModel;
  FFI get ffi => widget.ffi;
  String get id => widget.id;

  @override
  void initState() {
    super.initState();
    // Initialize custom percent from stored option once
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        final v = await getSessionCustomScalePercent(widget.ffi.sessionId);
        if (_customPercent.value != v) {
          _customPercent.value = v;
        }
      } catch (_) {}
    });
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    List<Widget> buildChildren(VoidCallback rebuild) {
      final menuChildren = <Widget>[
        _screenAdjustor.adjustWindow(context),
        viewStyle(customPercent: _customPercent),
        scrollStyle(rebuild, colorScheme),
        imageQuality(),
        codec(),
        if (ffi.connType == ConnType.defaultConn)
          _ResolutionsMenu(
            id: widget.id,
            ffi: widget.ffi,
            screenAdjustor: _screenAdjustor,
          ),
        if (showVirtualDisplayMenu(ffi) && ffi.connType == ConnType.defaultConn)
          _SubmenuButton(
            ffi: widget.ffi,
            menuChildren: getVirtualDisplayMenuChildren(ffi, id, null),
            child: Text(translate("Virtual display")),
          ),
        if (ffi.connType == ConnType.defaultConn) cursorToggles(),
        Divider(),
        toggles(),
      ];
      // privacy mode
      final privacyModeState = PrivacyModeState.find(id);
      if (ffi.connType == ConnType.defaultConn &&
          (pi.features.privacyMode || privacyModeState.isNotEmpty) &&
          (ffiModel.keyboard || privacyModeState.isNotEmpty)) {
        final privacyModeList =
            toolbarPrivacyMode(privacyModeState, context, id, ffi);
        if (privacyModeList.length == 1) {
          menuChildren.add(CkbMenuButton(
              value: privacyModeList[0].value,
              onChanged: privacyModeList[0].onChanged,
              child: privacyModeList[0].child,
              ffi: ffi));
        } else if (privacyModeList.length > 1) {
          menuChildren.addAll([
            Divider(),
            _SubmenuButton(
                ffi: widget.ffi,
                child: Text(translate('Privacy mode')),
                menuChildren: privacyModeList
                    .map((e) => CkbMenuButton(
                        value: e.value,
                        onChanged: e.onChanged,
                        child: e.child,
                        ffi: ffi))
                    .toList()),
          ]);
        }
      }
      return menuChildren;
    }

    if (widget.asSubmenuItem) {
      return _SubmenuButton(
        ffi: widget.ffi,
        leadingIcon: widget.leadingIcon,
        child: Text(translate('Display Settings')),
        menuChildren: buildChildren(() {
          if (mounted) setState(() {});
        }),
      );
    }

    return _IconSubmenuButton(
      tooltip: 'Display Settings',
      svg: "assets/display.svg",
      ffi: widget.ffi,
      menuChildrenGetter: (state) => buildChildren(() => state.setState(() {})),
    );
  }

  viewStyle({required RxInt customPercent}) {
    return futureBuilder(
        future: toolbarViewStyle(context, widget.id, widget.ffi),
        hasData: (data) {
          final v = data as List<TRadioMenu<String>>;
          final bool isCustomSelected = v.isNotEmpty
              ? v.first.groupValue == kRemoteViewStyleCustom
              : false;
          return Column(children: [
            ...v.map((e) {
              final isCustom = e.value == kRemoteViewStyleCustom;
              final child =
                  isCustom ? Text(translate('Scale custom')) : e.child;
              // Whether the current selection is already custom
              final bool isGroupCustomSelected =
                  e.groupValue == kRemoteViewStyleCustom;
              // Keep menu open when switching INTO custom so the slider is visible immediately
              final bool keepOpenForThisItem =
                  isCustom && !isGroupCustomSelected;
              return RdoMenuButton<String>(
                  value: e.value,
                  groupValue: e.groupValue,
                  onChanged: (value) {
                    // Perform the original change
                    e.onChanged?.call(value);
                    // Only force a rebuild when we keep the menu open to reveal the slider
                    if (keepOpenForThisItem) {
                      setState(() {});
                    }
                  },
                  child: child,
                  ffi: ffi,
                  // When entering custom, keep submenu open to show the slider controls
                  closeOnActivate: !keepOpenForThisItem);
            }).toList(),
            // Only show a divider when custom is NOT selected
            if (!isCustomSelected) Divider(),
            _customControlsIfCustomSelected(
                onChanged: (v) => customPercent.value = v),
          ]);
        });
  }

  Widget _customControlsIfCustomSelected({ValueChanged<int>? onChanged}) {
    return futureBuilder(future: () async {
      final current = await bind.sessionGetViewStyle(sessionId: ffi.sessionId);
      return current == kRemoteViewStyleCustom;
    }(), hasData: (data) {
      final isCustom = data as bool;
      return AnimatedSwitcher(
        duration: Duration(milliseconds: 220),
        switchInCurve: Curves.easeOut,
        switchOutCurve: Curves.easeIn,
        child: isCustom
            ? _CustomScaleMenuControls(ffi: ffi, onChanged: onChanged)
            : SizedBox.shrink(),
      );
    });
  }

  scrollStyle(VoidCallback rebuild, ColorScheme colorScheme) {
    return futureBuilder(future: () async {
      final viewStyle =
          await bind.sessionGetViewStyle(sessionId: ffi.sessionId) ?? '';
      final visible = viewStyle == kRemoteViewStyleOriginal ||
          viewStyle == kRemoteViewStyleCustom;
      final scrollStyle =
          await bind.sessionGetScrollStyle(sessionId: ffi.sessionId) ?? '';
      final edgeScrollEdgeThickness = await bind
          .sessionGetEdgeScrollEdgeThickness(sessionId: ffi.sessionId);
      return {
        'visible': visible,
        'scrollStyle': scrollStyle,
        'edgeScrollEdgeThickness': edgeScrollEdgeThickness,
      };
    }(), hasData: (data) {
      final visible = data['visible'] as bool;
      if (!visible) return Offstage();
      final groupValue = data['scrollStyle'] as String;
      final edgeScrollEdgeThickness = data['edgeScrollEdgeThickness'] as int;

      onChangeScrollStyle(String? value) async {
        if (value == null) return;
        await bind.sessionSetScrollStyle(
            sessionId: ffi.sessionId, value: value);
        widget.ffi.canvasModel.updateScrollStyle();
        rebuild();
      }

      onChangeEdgeScrollEdgeThickness(double? value) async {
        if (value == null) return;
        final newThickness = value.round();
        await bind.sessionSetEdgeScrollEdgeThickness(
            sessionId: ffi.sessionId, value: newThickness);
        widget.ffi.canvasModel.updateEdgeScrollEdgeThickness(newThickness);
        rebuild();
      }

      return Obx(() => Column(children: [
            RdoMenuButton<String>(
              child: Text(translate('ScrollAuto')),
              value: kRemoteScrollStyleAuto,
              groupValue: groupValue,
              onChanged: widget.ffi.canvasModel.imageOverflow.value
                  ? (value) => onChangeScrollStyle(value)
                  : null,
              closeOnActivate: groupValue != kRemoteScrollStyleEdge,
              ffi: widget.ffi,
            ),
            RdoMenuButton<String>(
              child: Text(translate('Scrollbar')),
              value: kRemoteScrollStyleBar,
              groupValue: groupValue,
              onChanged: widget.ffi.canvasModel.imageOverflow.value
                  ? (value) => onChangeScrollStyle(value)
                  : null,
              closeOnActivate: groupValue != kRemoteScrollStyleEdge,
              ffi: widget.ffi,
            ),
            if (!isWeb) ...[
              RdoMenuButton<String>(
                child: Text(translate('ScrollEdge')),
                value: kRemoteScrollStyleEdge,
                groupValue: groupValue,
                closeOnActivate: false,
                onChanged: widget.ffi.canvasModel.imageOverflow.value
                    ? (value) => onChangeScrollStyle(value)
                    : null,
                ffi: widget.ffi,
              ),
              Offstage(
                  offstage: groupValue != kRemoteScrollStyleEdge,
                  child: EdgeThicknessControl(
                    value: edgeScrollEdgeThickness.toDouble(),
                    onChanged: onChangeEdgeScrollEdgeThickness,
                    colorScheme: colorScheme,
                  )),
            ],
            Divider(),
          ]));
    });
  }

  imageQuality() {
    return futureBuilder(
        future: toolbarImageQuality(context, widget.id, widget.ffi),
        hasData: (data) {
          final v = data as List<TRadioMenu<String>>;
          return _SubmenuButton(
            ffi: widget.ffi,
            child: Text(translate('Image Quality')),
            menuChildren: v
                .map((e) => RdoMenuButton<String>(
                    value: e.value,
                    groupValue: e.groupValue,
                    onChanged: e.onChanged,
                    child: e.child,
                    ffi: ffi))
                .toList(),
          );
        });
  }

  codec() {
    return futureBuilder(
        future: toolbarCodec(context, id, ffi),
        hasData: (data) {
          final v = data as List<TRadioMenu<String>>;
          if (v.isEmpty) return Offstage();

          return _SubmenuButton(
              ffi: widget.ffi,
              child: Text(translate('Codec')),
              menuChildren: v
                  .map((e) => RdoMenuButton(
                      value: e.value,
                      groupValue: e.groupValue,
                      onChanged: e.onChanged,
                      child: e.child,
                      ffi: ffi))
                  .toList());
        });
  }

  cursorToggles() {
    return futureBuilder(
        future: toolbarCursor(context, id, ffi),
        hasData: (data) {
          final v = data as List<TToggleMenu>;
          if (v.isEmpty) return Offstage();
          return Column(children: [
            Divider(),
            ...v
                .map((e) => CkbMenuButton(
                    value: e.value,
                    onChanged: e.onChanged,
                    child: e.child,
                    ffi: ffi))
                .toList(),
          ]);
        });
  }

  toggles() {
    return futureBuilder(
        future: toolbarDisplayToggle(context, id, ffi),
        hasData: (data) {
          final v = data as List<TToggleMenu>;
          if (v.isEmpty) return Offstage();
          return Column(
              children: v
                  .map((e) => CkbMenuButton(
                      value: e.value,
                      onChanged: e.onChanged,
                      child: e.child,
                      ffi: ffi))
                  .toList());
        });
  }
}

class _CustomScaleMenuControls extends StatefulWidget {
  final FFI ffi;
  final ValueChanged<int>? onChanged;
  const _CustomScaleMenuControls({Key? key, required this.ffi, this.onChanged})
      : super(key: key);

  @override
  State<_CustomScaleMenuControls> createState() =>
      _CustomScaleMenuControlsState();
}

class _CustomScaleMenuControlsState
    extends CustomScaleControls<_CustomScaleMenuControls> {
  @override
  FFI get ffi => widget.ffi;

  @override
  ValueChanged<int>? get onScaleChanged => widget.onChanged;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    const smallBtnConstraints = BoxConstraints(minWidth: 28, minHeight: 28);

    final sliderControl = Semantics(
      label: translate('Custom scale slider'),
      value: '$scaleValue%',
      child: SliderTheme(
        data: SliderTheme.of(context).copyWith(
          activeTrackColor: colorScheme.primary,
          thumbColor: colorScheme.primary,
          overlayColor: colorScheme.primary.withOpacity(0.1),
          showValueIndicator: ShowValueIndicator.never,
          thumbShape: _RectValueThumbShape(
            min: CustomScaleControls.minPercent.toDouble(),
            max: CustomScaleControls.maxPercent.toDouble(),
            width: 52,
            height: 24,
            radius: 4,
            displayValueForNormalized: (t) => mapPosToPercent(t),
          ),
        ),
        child: Slider(
          value: scalePos,
          min: 0.0,
          max: 1.0,
          // Use a wide range of divisions (calculated as (CustomScaleControls.maxPercent - CustomScaleControls.minPercent)) to provide ~1% precision increments.
          // This allows users to set precise scale values. Lower values would require more fine-tuning via the +/- buttons, which is undesirable for big ranges.
          divisions:
              (CustomScaleControls.maxPercent - CustomScaleControls.minPercent)
                  .round(),
          onChanged: onSliderChanged,
        ),
      ),
    );

    return Column(children: [
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12.0),
        child: Row(children: [
          Tooltip(
            message: translate('Decrease'),
            child: IconButton(
              iconSize: 16,
              padding: EdgeInsets.all(1),
              constraints: smallBtnConstraints,
              icon: const Icon(Icons.remove),
              onPressed: () => nudgeScale(-1),
            ),
          ),
          Expanded(child: sliderControl),
          Tooltip(
            message: translate('Increase'),
            child: IconButton(
              iconSize: 16,
              padding: EdgeInsets.all(1),
              constraints: smallBtnConstraints,
              icon: const Icon(Icons.add),
              onPressed: () => nudgeScale(1),
            ),
          ),
        ]),
      ),
      Divider(),
    ]);
  }
}

// Lightweight rectangular thumb that paints the current percentage.
// Stateless and uses only SliderTheme colors; avoids allocations beyond a TextPainter per frame.
class _RectValueThumbShape extends SliderComponentShape {
  final double min;
  final double max;
  final double width;
  final double height;
  final double radius;
  final String unit;
  // Optional mapper to compute display value from normalized position [0,1]
  // If null, falls back to linear interpolation between min and max.
  final int Function(double normalized)? displayValueForNormalized;

  const _RectValueThumbShape({
    required this.min,
    required this.max,
    required this.width,
    required this.height,
    required this.radius,
    this.displayValueForNormalized,
    this.unit = '%',
  });

  @override
  Size getPreferredSize(bool isEnabled, bool isDiscrete) {
    return Size(width, height);
  }

  @override
  void paint(
    PaintingContext context,
    Offset center, {
    required Animation<double> activationAnimation,
    required Animation<double> enableAnimation,
    required bool isDiscrete,
    required TextPainter labelPainter,
    required RenderBox parentBox,
    required SliderThemeData sliderTheme,
    required TextDirection textDirection,
    required double value,
    required double textScaleFactor,
    required Size sizeWithOverflow,
  }) {
    final Canvas canvas = context.canvas;

    // Resolve color based on enabled/disabled animation, with safe fallbacks.
    final ColorTween colorTween = ColorTween(
      begin: sliderTheme.disabledThumbColor,
      end: sliderTheme.thumbColor,
    );
    final Color? evaluatedColor = colorTween.evaluate(enableAnimation);
    final Color? thumbColor = sliderTheme.thumbColor;
    final Color fillColor = evaluatedColor ?? thumbColor ?? Colors.blueAccent;

    final RRect rrect = RRect.fromRectAndRadius(
      Rect.fromCenter(center: center, width: width, height: height),
      Radius.circular(radius),
    );
    final Paint paint = Paint()..color = fillColor;
    canvas.drawRRect(rrect, paint);

    // Compute displayed value from normalized slider value.
    final int displayValue = displayValueForNormalized != null
        ? displayValueForNormalized!(value)
        : (min + value * (max - min)).round();
    final TextSpan span = TextSpan(
      text: '$displayValue$unit',
      style: const TextStyle(
        color: Colors.white,
        fontSize: 12,
        fontWeight: FontWeight.w600,
      ),
    );
    final TextPainter tp = TextPainter(
      text: span,
      textAlign: TextAlign.center,
      textDirection: textDirection,
    );
    tp.layout(maxWidth: width - 4);
    tp.paint(
        canvas, Offset(center.dx - tp.width / 2, center.dy - tp.height / 2));
  }
}

class _ResolutionsMenu extends StatefulWidget {
  final String id;
  final FFI ffi;
  final ScreenAdjustor screenAdjustor;

  _ResolutionsMenu({
    Key? key,
    required this.id,
    required this.ffi,
    required this.screenAdjustor,
  }) : super(key: key);

  @override
  State<_ResolutionsMenu> createState() => _ResolutionsMenuState();
}

const double _kCustomResolutionEditingWidth = 42;
const _kCustomResolutionValue = 'custom';

class _ResolutionsMenuState extends State<_ResolutionsMenu> {
  String _groupValue = '';
  Resolution? _localResolution;

  late final TextEditingController _customWidth =
      TextEditingController(text: rect?.width.toInt().toString() ?? '');
  late final TextEditingController _customHeight =
      TextEditingController(text: rect?.height.toInt().toString() ?? '');

  FFI get ffi => widget.ffi;
  PeerInfo get pi => widget.ffi.ffiModel.pi;
  FfiModel get ffiModel => widget.ffi.ffiModel;
  Rect? get rect => scaledRect();
  List<Resolution> get resolutions => pi.resolutions;
  bool get isWayland => bind.mainCurrentIsWayland();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _getLocalResolutionWayland();
    });
  }

  Rect? scaledRect() {
    final scale = pi.scaleOfDisplay(pi.currentDisplay);
    final rect = ffiModel.rect;
    if (rect == null) {
      return null;
    }
    return Rect.fromLTWH(
      rect.left,
      rect.top,
      rect.width / scale,
      rect.height / scale,
    );
  }

  @override
  Widget build(BuildContext context) {
    final isVirtualDisplay = ffiModel.isVirtualDisplayResolution;
    final visible = ffiModel.keyboard &&
        (isVirtualDisplay || resolutions.length > 1) &&
        pi.currentDisplay != kAllDisplayValue;
    if (!visible) return Offstage();
    final showOriginalBtn =
        ffiModel.isOriginalResolutionSet && !ffiModel.isOriginalResolution;
    final showFitLocalBtn = !_isRemoteResolutionFitLocal();
    _setGroupValue();
    return _SubmenuButton(
      ffi: widget.ffi,
      menuChildren: <Widget>[
            _OriginalResolutionMenuButton(context, showOriginalBtn),
            _FitLocalResolutionMenuButton(context, showFitLocalBtn),
            _customResolutionMenuButton(context, isVirtualDisplay),
            _menuDivider(showOriginalBtn, showFitLocalBtn, isVirtualDisplay),
          ] +
          _supportedResolutionMenuButtons(),
      child: Text(translate("Resolution")),
    );
  }

  _setGroupValue() {
    if (pi.currentDisplay == kAllDisplayValue) {
      return;
    }
    final lastGroupValue =
        stateGlobal.getLastResolutionGroupValue(widget.id, pi.currentDisplay);
    if (lastGroupValue == _kCustomResolutionValue) {
      _groupValue = _kCustomResolutionValue;
    } else {
      _groupValue =
          '${(rect?.width ?? 0).toInt()}x${(rect?.height ?? 0).toInt()}';
    }
  }

  _menuDivider(
      bool showOriginalBtn, bool showFitLocalBtn, bool isVirtualDisplay) {
    return Offstage(
      offstage: !(showOriginalBtn || showFitLocalBtn || isVirtualDisplay),
      child: Divider(),
    );
  }

  Future<void> _getLocalResolutionWayland() async {
    if (!isWayland) return _getLocalResolution();
    try {
      final window = await window_size.getWindowInfo();
      final screen = window.screen;
      if (screen != null) {
        setState(() {
          _localResolution = Resolution(
            screen.frame.width.toInt(),
            screen.frame.height.toInt(),
          );
        });
      }
    } catch (e) {
      debugPrint('Failed to get local resolution on Wayland: $e');
    }
  }

  _getLocalResolution() {
    _localResolution = null;
    final String mainDisplay = bind.mainGetMainDisplay();
    if (mainDisplay.isNotEmpty) {
      try {
        final display = json.decode(mainDisplay);
        if (display['w'] != null && display['h'] != null) {
          _localResolution = Resolution(display['w'], display['h']);
          if (isWeb) {
            if (display['scaleFactor'] != null) {
              _localResolution = Resolution(
                (display['w'] / display['scaleFactor']).toInt(),
                (display['h'] / display['scaleFactor']).toInt(),
              );
            }
          }
        }
      } catch (e) {
        debugPrint('Failed to decode $mainDisplay, $e');
      }
    }
  }

  // This widget has been unmounted, so the State no longer has a context
  _onChanged(String? value) async {
    if (pi.currentDisplay == kAllDisplayValue) {
      return;
    }
    stateGlobal.setLastResolutionGroupValue(
        widget.id, pi.currentDisplay, value);
    if (value == null) return;

    int? w;
    int? h;
    if (value == _kCustomResolutionValue) {
      w = int.tryParse(_customWidth.text);
      h = int.tryParse(_customHeight.text);
    } else {
      final list = value.split('x');
      if (list.length == 2) {
        w = int.tryParse(list[0]);
        h = int.tryParse(list[1]);
      }
    }

    if (w != null && h != null) {
      if (w != rect?.width.toInt() || h != rect?.height.toInt()) {
        await _changeResolution(w, h);
      }
    }
  }

  _changeResolution(int w, int h) async {
    if (pi.currentDisplay == kAllDisplayValue) {
      return;
    }
    await bind.sessionChangeResolution(
      sessionId: ffi.sessionId,
      display: pi.currentDisplay,
      width: w,
      height: h,
    );
    Future.delayed(Duration(seconds: 3), () async {
      final rect = ffiModel.rect;
      if (rect == null) {
        return;
      }
      if (w == rect.width.toInt() && h == rect.height.toInt()) {
        if (!await widget.screenAdjustor.isWindowCanBeAdjusted()) {
          return;
        }
        if (widget.screenAdjustor.isFullscreen) {
          return;
        }
        if ((await widget.screenAdjustor.isWindowMaximized()) == false) {
          // This delayed callback can outlive the menu State, so its context
          // is unsafe.
          widget.screenAdjustor.doAdjustWindow();
        }
      }
    });
  }

  Widget _OriginalResolutionMenuButton(
      BuildContext context, bool showOriginalBtn) {
    final display = pi.tryGetDisplayIfNotAllDisplay();
    if (display == null) {
      return Offstage();
    }
    if (!resolutions.any((e) =>
        e.width == display.originalWidth &&
        e.height == display.originalHeight)) {
      return Offstage();
    }
    return Offstage(
      offstage: !showOriginalBtn,
      child: MenuButton(
        onPressed: () =>
            _changeResolution(display.originalWidth, display.originalHeight),
        ffi: widget.ffi,
        child: Text(
            '${translate('resolution_original_tip')} ${display.originalWidth}x${display.originalHeight}'),
      ),
    );
  }

  Widget _FitLocalResolutionMenuButton(
      BuildContext context, bool showFitLocalBtn) {
    return Offstage(
      offstage: !showFitLocalBtn,
      child: MenuButton(
        onPressed: () {
          final resolution = _getBestFitResolution();
          if (resolution != null) {
            _changeResolution(resolution.width, resolution.height);
          }
        },
        ffi: widget.ffi,
        child: Text(
            '${translate('resolution_fit_local_tip')} ${_localResolution?.width ?? 0}x${_localResolution?.height ?? 0}'),
      ),
    );
  }

  Widget _customResolutionMenuButton(BuildContext context, isVirtualDisplay) {
    return Offstage(
      offstage: !isVirtualDisplay,
      child: RdoMenuButton(
        value: _kCustomResolutionValue,
        groupValue: _groupValue,
        onChanged: (String? value) => _onChanged(value),
        ffi: widget.ffi,
        child: Row(
          children: [
            Text('${translate('resolution_custom_tip')} '),
            SizedBox(
              width: _kCustomResolutionEditingWidth,
              child: _resolutionInput(_customWidth),
            ),
            Text(' x '),
            SizedBox(
              width: _kCustomResolutionEditingWidth,
              child: _resolutionInput(_customHeight),
            ),
          ],
        ),
      ),
    );
  }

  Widget _resolutionInput(TextEditingController controller) {
    return TextField(
      decoration: InputDecoration(
        border: InputBorder.none,
        isDense: true,
        contentPadding: EdgeInsets.fromLTRB(3, 3, 3, 3),
      ),
      keyboardType: TextInputType.number,
      inputFormatters: <TextInputFormatter>[
        FilteringTextInputFormatter.digitsOnly,
        LengthLimitingTextInputFormatter(4),
        FilteringTextInputFormatter.allow(RegExp(r'[0-9]')),
      ],
      controller: controller,
    ).workaroundFreezeLinuxMint();
  }

  List<Widget> _supportedResolutionMenuButtons() => resolutions
      .map((e) => RdoMenuButton(
          value: '${e.width}x${e.height}',
          groupValue: _groupValue,
          onChanged: (String? value) => _onChanged(value),
          ffi: widget.ffi,
          child: Text('${e.width}x${e.height}')))
      .toList();

  Resolution? _getBestFitResolution() {
    if (_localResolution == null) {
      return null;
    }

    if (ffiModel.isVirtualDisplayResolution) {
      return _localResolution!;
    }

    for (final r in resolutions) {
      if (r.width == _localResolution!.width &&
          r.height == _localResolution!.height) {
        return r;
      }
    }

    return null;
  }

  bool _isRemoteResolutionFitLocal() {
    if (_localResolution == null) {
      return true;
    }
    final bestFitResolution = _getBestFitResolution();
    if (bestFitResolution == null) {
      return true;
    }
    return bestFitResolution.width == rect?.width.toInt() &&
        bestFitResolution.height == rect?.height.toInt();
  }
}

class _KeyboardMenu extends StatelessWidget {
  final String id;
  final FFI ffi;
  final bool asSubmenuItem;
  final Widget? leadingIcon;
  _KeyboardMenu({
    Key? key,
    required this.id,
    required this.ffi,
    this.asSubmenuItem = false,
    this.leadingIcon,
  }) : super(key: key);

  PeerInfo get pi => ffi.ffiModel.pi;

  List<Widget> buildMenuChildren() {
    List<Widget> toolbarToggles() {
      final toggles = toolbarKeyboardToggles(ffi)
          .map((e) => CkbMenuButton(
              value: e.value,
              onChanged: e.onChanged,
              child: e.child,
              ffi: ffi) as Widget)
          .toList();
      if (toggles.isNotEmpty) {
        toggles.add(Divider());
      }
      return toggles;
    }

    return [
      keyboardMode(),
      localKeyboardType(),
      inputSource(),
      Divider(),
      viewMode(),
      if ([kPeerPlatformWindows, kPeerPlatformMacOS, kPeerPlatformLinux]
          .contains(pi.platform))
        showMyCursor(),
      Divider(),
      ...toolbarToggles(),
      ...mouseSpeed(),
      ...mobileActions(),
    ];
  }

  @override
  Widget build(BuildContext context) {
    var ffiModel = Provider.of<FfiModel>(context);
    if (!ffiModel.keyboard) return Offstage();
    if (asSubmenuItem) {
      return _SubmenuButton(
        ffi: ffi,
        leadingIcon: leadingIcon,
        child: Text(translate('Keyboard Settings')),
        menuChildren: buildMenuChildren(),
      );
    }

    return _IconSubmenuButton(
        tooltip: 'Keyboard Settings',
        svg: "assets/keyboard_mouse.svg",
        ffi: ffi,
        menuChildrenGetter: (_) => buildMenuChildren());
  }

  mouseSpeed() {
    final speedWidgets = [];
    final sessionId = ffi.sessionId;
    if (isDesktop) {
      if (ffi.ffiModel.keyboard) {
        final enabled = !ffi.ffiModel.viewOnly;
        final trackpad = MenuButton(
          child: Text(translate('Trackpad speed')).paddingOnly(left: 26.0),
          onPressed: enabled ? () => trackpadSpeedDialog(sessionId, ffi) : null,
          ffi: ffi,
        );
        speedWidgets.add(trackpad);
      }
    }
    return speedWidgets;
  }

  keyboardMode() {
    return futureBuilder(future: () async {
      return await bind.sessionGetKeyboardMode(sessionId: ffi.sessionId) ??
          kKeyLegacyMode;
    }(), hasData: (data) {
      final groupValue = data as String;
      List<InputModeMenu> modes = [
        InputModeMenu(key: kKeyLegacyMode, menu: 'Legacy mode'),
        InputModeMenu(key: kKeyMapMode, menu: 'Map mode'),
        InputModeMenu(key: kKeyTranslateMode, menu: 'Translate mode'),
      ];
      List<RdoMenuButton> list = [];
      final enabled = !ffi.ffiModel.viewOnly;
      onChanged(String? value) async {
        if (value == null) return;
        await bind.sessionSetKeyboardMode(
            sessionId: ffi.sessionId, value: value);
        await ffi.inputModel.updateKeyboardMode();
      }

      // If use flutter to grab keys, we can only use one mode.
      // Map mode and Legacy mode, at least one of them is supported.
      String? modeOnly;
      // Keep both map and legacy mode on web at the moment.
      // TODO: Remove legacy mode after web supports translate mode on web.
      if (isInputSourceFlutter && isDesktop) {
        if (bind.sessionIsKeyboardModeSupported(
            sessionId: ffi.sessionId, mode: kKeyMapMode)) {
          modeOnly = kKeyMapMode;
        } else if (bind.sessionIsKeyboardModeSupported(
            sessionId: ffi.sessionId, mode: kKeyLegacyMode)) {
          modeOnly = kKeyLegacyMode;
        }
      }

      for (InputModeMenu mode in modes) {
        if (modeOnly != null && mode.key != modeOnly) {
          continue;
        } else if (!bind.sessionIsKeyboardModeSupported(
            sessionId: ffi.sessionId, mode: mode.key)) {
          continue;
        }

        if (pi.isWayland && mode.key != kKeyMapMode) {
          continue;
        }

        var text = translate(mode.menu);
        if (mode.key == kKeyTranslateMode) {
          text = '$text beta';
        }
        list.add(RdoMenuButton<String>(
          child: Text(text),
          value: mode.key,
          groupValue: groupValue,
          onChanged: enabled ? onChanged : null,
          ffi: ffi,
        ));
      }
      return Column(children: list);
    });
  }

  localKeyboardType() {
    final localPlatform = getLocalPlatformForKBLayoutType(pi.platform);
    final visible = localPlatform != '';
    if (!visible) return Offstage();
    final enabled = !ffi.ffiModel.viewOnly;
    return Column(
      children: [
        Divider(),
        MenuButton(
          child: Text(
              '${translate('Local keyboard type')}: ${KBLayoutType.value}'),
          trailingIcon: const Icon(Icons.settings),
          ffi: ffi,
          onPressed: enabled
              ? () => showKBLayoutTypeChooser(localPlatform, ffi.dialogManager)
              : null,
        )
      ],
    );
  }

  inputSource() {
    final supportedInputSource = bind.mainSupportedInputSource();
    if (supportedInputSource.isEmpty) return Offstage();
    late final List<dynamic> supportedInputSourceList;
    try {
      supportedInputSourceList = jsonDecode(supportedInputSource);
    } catch (e) {
      debugPrint('Failed to decode $supportedInputSource, $e');
      return;
    }
    if (supportedInputSourceList.length < 2) return Offstage();
    final inputSource = stateGlobal.getInputSource();
    final enabled = !ffi.ffiModel.viewOnly;
    final children = <Widget>[Divider()];
    children.addAll(supportedInputSourceList.map((e) {
      final d = e as List<dynamic>;
      return RdoMenuButton<String>(
        child: Text(translate(d[1] as String)),
        value: d[0] as String,
        groupValue: inputSource,
        onChanged: enabled
            ? (v) async {
                if (v != null) {
                  await stateGlobal.setInputSource(ffi.sessionId, v);
                  // Release native input; see the macOS trade-offs in RemotePage.
                  if (isMacOS) ffi.inputModel.enterOrLeave(false);
                  await ffi.ffiModel.checkDesktopKeyboardMode();
                  await ffi.inputModel.updateKeyboardMode();
                }
              }
            : null,
        ffi: ffi,
      );
    }));
    return Column(children: children);
  }

  viewMode() {
    final ffiModel = ffi.ffiModel;
    final enabled = versionCmp(pi.version, '1.2.0') >= 0 && ffiModel.keyboard;
    return CkbMenuButton(
        value: ffiModel.viewOnly,
        onChanged: enabled
            ? (value) async {
                if (value == null) return;
                await bind.sessionToggleOption(
                    sessionId: ffi.sessionId, value: kOptionToggleViewOnly);
                final viewOnly = await bind.sessionGetToggleOption(
                    sessionId: ffi.sessionId, arg: kOptionToggleViewOnly);
                ffiModel.setViewOnly(id, viewOnly ?? value);
                final showMyCursor = await bind.sessionGetToggleOption(
                    sessionId: ffi.sessionId, arg: kOptionToggleShowMyCursor);
                ffiModel.setShowMyCursor(showMyCursor ?? value);
              }
            : null,
        ffi: ffi,
        child: Text(translate('View Mode')));
  }

  showMyCursor() {
    final ffiModel = ffi.ffiModel;
    return CkbMenuButton(
            value: ffiModel.showMyCursor,
            onChanged: (value) async {
              if (value == null) return;
              await bind.sessionToggleOption(
                  sessionId: ffi.sessionId, value: kOptionToggleShowMyCursor);
              final showMyCursor = await bind.sessionGetToggleOption(
                      sessionId: ffi.sessionId,
                      arg: kOptionToggleShowMyCursor) ??
                  value;
              ffiModel.setShowMyCursor(showMyCursor);

              // Also set view only if showMyCursor is enabled and viewOnly is not enabled.
              if (showMyCursor && !ffiModel.viewOnly) {
                await bind.sessionToggleOption(
                    sessionId: ffi.sessionId, value: kOptionToggleViewOnly);
                final viewOnly = await bind.sessionGetToggleOption(
                    sessionId: ffi.sessionId, arg: kOptionToggleViewOnly);
                ffiModel.setViewOnly(id, viewOnly ?? value);
              }
            },
            ffi: ffi,
            child: Text(translate('Show my cursor')))
        .paddingOnly(left: 26.0);
  }

  mobileActions() {
    if (pi.platform != kPeerPlatformAndroid) return [];
    final enabled = versionCmp(pi.version, '1.2.7') >= 0;
    if (!enabled) return [];
    return [
      Divider(),
      MenuButton(
          child: Text(translate('Back')),
          onPressed: () => ffi.inputModel.onMobileBack(),
          ffi: ffi),
      MenuButton(
          child: Text(translate('Home')),
          onPressed: () => ffi.inputModel.onMobileHome(),
          ffi: ffi),
      MenuButton(
          child: Text(translate('Apps')),
          onPressed: () => ffi.inputModel.onMobileApps(),
          ffi: ffi),
      MenuButton(
          child: Text(translate('Volume up')),
          onPressed: () => ffi.inputModel.onMobileVolumeUp(),
          ffi: ffi),
      MenuButton(
          child: Text(translate('Volume down')),
          onPressed: () => ffi.inputModel.onMobileVolumeDown(),
          ffi: ffi),
      MenuButton(
          child: Text(translate('Power')),
          onPressed: () => ffi.inputModel.onMobilePower(),
          ffi: ffi),
    ];
  }
}

class _ChatMenu extends StatefulWidget {
  final String id;
  final FFI ffi;
  _ChatMenu({
    Key? key,
    required this.id,
    required this.ffi,
  }) : super(key: key);

  @override
  State<_ChatMenu> createState() => _ChatMenuState();
}

class _ChatMenuState extends State<_ChatMenu> {
  // Using in StatelessWidget got `Looking up a deactivated widget's ancestor is unsafe`.
  final chatButtonKey = GlobalKey();

  @override
  Widget build(BuildContext context) {
    if (isWeb ||
        bind.mainGetBuildinOption(key: kOptionHideToolbarVoiceCall) == 'Y') {
      return buildTextChatButton();
    } else {
      return _IconSubmenuButton(
          tooltip: 'Chat',
          key: chatButtonKey,
          svg: 'assets/chat.svg',
          ffi: widget.ffi,
          menuChildrenGetter: (_) => [textChat(), voiceCall()]);
    }
  }

  buildTextChatButton() {
    return _IconMenuButton(
      assetName: 'assets/message_24dp_5F6368.svg',
      tooltip: 'Text chat',
      key: chatButtonKey,
      onPressed: _textChatOnPressed,
    );
  }

  textChat() {
    return MenuButton(
        child: Text(translate('Text chat')),
        ffi: widget.ffi,
        onPressed: _textChatOnPressed);
  }

  _textChatOnPressed() {
    RenderBox? renderBox =
        chatButtonKey.currentContext?.findRenderObject() as RenderBox?;
    Offset? initPos;
    if (renderBox != null) {
      final pos = renderBox.localToGlobal(Offset.zero);
      initPos = Offset(pos.dx, pos.dy + _ToolbarTheme.dividerHeight);
    }
    widget.ffi.chatModel
        .changeCurrentKey(MessageKey(widget.ffi.id, ChatModel.clientModeID));
    widget.ffi.chatModel.toggleChatOverlay(chatInitPos: initPos);
  }

  voiceCall() {
    return MenuButton(
      child: Text(translate('Voice call')),
      ffi: widget.ffi,
      onPressed: () =>
          bind.sessionRequestVoiceCall(sessionId: widget.ffi.sessionId),
    );
  }
}

class _VoiceCallMenu extends StatelessWidget {
  final String id;
  final FFI ffi;
  _VoiceCallMenu({
    Key? key,
    required this.id,
    required this.ffi,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    menuChildrenGetter(_IconSubmenuButtonState state) {
      final audioInput = AudioInput(
        builder: (devices, currentDevice, setDevice) {
          return Column(
            children: devices
                .map((d) => RdoMenuButton<String>(
                      child: Container(
                        child: Text(
                          d,
                          overflow: TextOverflow.ellipsis,
                        ),
                        constraints: BoxConstraints(maxWidth: 250),
                      ),
                      value: d,
                      groupValue: currentDevice,
                      onChanged: (v) {
                        if (v != null) setDevice(v);
                      },
                      ffi: ffi,
                    ))
                .toList(),
          );
        },
        isCm: false,
        isVoiceCall: true,
      );
      return [
        audioInput,
        Divider(),
        MenuButton(
          child: Text(translate('Stop voice call')),
          onPressed: () => bind.sessionCloseVoiceCall(sessionId: ffi.sessionId),
          ffi: ffi,
        ),
      ];
    }

    return Obx(
      () {
        switch (ffi.chatModel.voiceCallStatus.value) {
          case VoiceCallStatus.waitingForResponse:
            return buildCallWaiting(context);
          case VoiceCallStatus.connected:
            return _IconSubmenuButton(
              tooltip: 'Voice call',
              svg: 'assets/voice_call.svg',
              tone: _ToolbarButtonTone.active,
              menuChildrenGetter: menuChildrenGetter,
              ffi: ffi,
            );
          default:
            return const Offstage();
        }
      },
    );
  }

  Widget buildCallWaiting(BuildContext context) {
    return _IconMenuButton(
      assetName: "assets/call_wait.svg",
      tooltip: "Waiting",
      onPressed: () => bind.sessionCloseVoiceCall(sessionId: ffi.sessionId),
      tone: _ToolbarButtonTone.recording,
    );
  }
}

class _RecordMenu extends StatelessWidget {
  const _RecordMenu({Key? key}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    var ffi = Provider.of<FfiModel>(context);
    var recordingModel = Provider.of<RecordingModel>(context);
    final hideRecordingButton =
        bind.mainGetLocalOption(key: kOptionHideRecordingButton) == 'Y';
    final visible = !hideRecordingButton &&
        (recordingModel.start || ffi.permissions['recording'] != false);
    if (!visible) return const Offstage();
    return _IconMenuButton(
      assetName: 'assets/rec.svg',
      tooltip: recordingModel.start
          ? 'Stop session recording'
          : 'Start session recording',
      onPressed: () => recordingModel.toggle(),
      tone: recordingModel.start
          ? _ToolbarButtonTone.recording
          : _ToolbarButtonTone.normal,
    );
  }
}

class _CloseMenu extends StatelessWidget {
  final String id;
  final FFI ffi;
  const _CloseMenu({Key? key, required this.id, required this.ffi})
      : super(key: key);

  @override
  Widget build(BuildContext context) {
    return _IconMenuButton(
      assetName: 'assets/close.svg',
      tooltip: 'Close',
      onPressed: () async {
        if (await showConnEndAuditDialogCloseCanceled(ffi: ffi)) {
          return;
        }
        closeConnection(id: id);
      },
      tone: _ToolbarButtonTone.danger,
    );
  }
}

class _IconMenuButton extends StatefulWidget {
  final String? assetName;
  final Widget? icon;
  final String tooltip;
  final _ToolbarButtonTone tone;
  final VoidCallback? onPressed;
  final double? hMargin;
  final double? vMargin;
  final bool topLevel;
  final double? width;
  const _IconMenuButton({
    Key? key,
    this.assetName,
    this.icon,
    required this.tooltip,
    this.tone = _ToolbarButtonTone.normal,
    required this.onPressed,
    this.hMargin,
    this.vMargin,
    this.topLevel = true,
    this.width,
  }) : super(key: key);

  @override
  State<_IconMenuButton> createState() => _IconMenuButtonState();
}

class _IconMenuButtonState extends State<_IconMenuButton> {
  bool hover = false;

  @override
  Widget build(BuildContext context) {
    assert(widget.assetName != null || widget.icon != null);
    final colors = _ToolbarTheme.buttonColors(context, widget.tone, hover);
    final icon = widget.icon ??
        SvgPicture.asset(
          widget.assetName!,
          colorFilter: ColorFilter.mode(colors.fg, BlendMode.srcIn),
          width: _ToolbarTheme.iconSize,
          height: _ToolbarTheme.iconSize,
        );
    final content = AnimatedContainer(
      duration: const Duration(milliseconds: 120),
      curve: Curves.easeOut,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(_ToolbarTheme.iconRadius),
        color: colors.bg,
      ),
      child: icon,
    );
    final wrappedChild = widget.tooltip.isEmpty
        ? content
        : Tooltip(
            message: translate(widget.tooltip),
            waitDuration: const Duration(milliseconds: 350),
            child: content,
          );
    final button = SizedBox(
      width: widget.width ?? _ToolbarTheme.buttonSize,
      height: _ToolbarTheme.buttonSize,
      child: MenuItemButton(
          style: _ToolbarTheme.defaultMenuButtonStyle,
          onHover: (value) => setState(() {
                hover = value;
              }),
          onPressed: widget.onPressed,
          child: wrappedChild),
    ).marginSymmetric(
        horizontal: widget.hMargin ?? _ToolbarTheme.buttonHMargin,
        vertical: widget.vMargin ?? _ToolbarTheme.buttonVMargin);
    if (widget.topLevel) {
      return MenuBar(children: [button]);
    } else {
      return button;
    }
  }
}

class _IconSubmenuButton extends StatefulWidget {
  final String tooltip;
  final String? svg;
  final Widget? icon;
  final _ToolbarButtonTone tone;
  final List<Widget> Function(_IconSubmenuButtonState state) menuChildrenGetter;
  final MenuStyle? menuStyle;
  final FFI? ffi;
  final double? width;

  _IconSubmenuButton({
    Key? key,
    this.svg,
    this.icon,
    required this.tooltip,
    this.tone = _ToolbarButtonTone.normal,
    required this.menuChildrenGetter,
    this.ffi,
    this.menuStyle,
    this.width,
  }) : super(key: key);

  @override
  State<_IconSubmenuButton> createState() => _IconSubmenuButtonState();
}

class _IconSubmenuButtonState extends State<_IconSubmenuButton> {
  bool hover = false;

  @override // discard @protected
  void setState(VoidCallback fn) {
    super.setState(fn);
  }

  @override
  Widget build(BuildContext context) {
    assert(widget.svg != null || widget.icon != null);
    final colors = _ToolbarTheme.buttonColors(context, widget.tone, hover);
    final icon = widget.icon ??
        SvgPicture.asset(
          widget.svg!,
          colorFilter: ColorFilter.mode(colors.fg, BlendMode.srcIn),
          width: _ToolbarTheme.iconSize,
          height: _ToolbarTheme.iconSize,
        );
    final content = AnimatedContainer(
      duration: const Duration(milliseconds: 120),
      curve: Curves.easeOut,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(_ToolbarTheme.iconRadius),
        color: colors.bg,
      ),
      child: icon,
    );
    final wrappedChild = widget.tooltip.isEmpty
        ? content
        : Tooltip(
            message: translate(widget.tooltip),
            waitDuration: const Duration(milliseconds: 350),
            child: content,
          );
    final tracker = _ToolbarMenuTracker.maybeOf(context);
    final button = SizedBox(
        width: widget.width ?? _ToolbarTheme.buttonSize,
        height: _ToolbarTheme.buttonSize,
        child: SubmenuButton(
            onOpen: tracker?.onMenuOpen,
            onClose: tracker?.onMenuClose,
            menuStyle:
                widget.menuStyle ?? _ToolbarTheme.defaultMenuStyle(context),
            style: _ToolbarTheme.defaultMenuButtonStyle,
            onHover: (value) => setState(() {
                  hover = value;
                }),
            child: wrappedChild,
            menuChildren: widget
                .menuChildrenGetter(this)
                .map((e) => _buildPointerTrackWidget(e, widget.ffi))
                .toList()));
    return MenuBar(children: [
      button.marginSymmetric(
          horizontal: _ToolbarTheme.buttonHMargin,
          vertical: _ToolbarTheme.buttonVMargin)
    ]);
  }
}

class _SubmenuButton extends StatelessWidget {
  final List<Widget> menuChildren;
  final Widget? child;
  final Widget? leadingIcon;
  final FFI ffi;
  const _SubmenuButton({
    Key? key,
    required this.menuChildren,
    required this.child,
    this.leadingIcon,
    required this.ffi,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return SubmenuButton(
      key: key,
      leadingIcon: leadingIcon,
      child: child,
      menuChildren:
          menuChildren.map((e) => _buildPointerTrackWidget(e, ffi)).toList(),
      menuStyle: _ToolbarTheme.defaultMenuStyle(context),
    );
  }
}

class MenuButton extends StatelessWidget {
  final VoidCallback? onPressed;
  final Widget? leadingIcon;
  final Widget? trailingIcon;
  final Widget? child;
  final FFI? ffi;
  MenuButton(
      {Key? key,
      this.onPressed,
      this.leadingIcon,
      this.trailingIcon,
      required this.child,
      this.ffi})
      : super(key: key);

  @override
  Widget build(BuildContext context) {
    return MenuItemButton(
        key: key,
        onPressed: onPressed != null
            ? () {
                if (ffi != null) {
                  _menuDismissCallback(ffi!);
                }
                onPressed?.call();
              }
            : null,
        leadingIcon: leadingIcon,
        trailingIcon: trailingIcon,
        child: child);
  }
}

class CkbMenuButton extends StatelessWidget {
  final bool? value;
  final ValueChanged<bool?>? onChanged;
  final Widget? child;
  final Widget? trailingIcon;
  final FFI? ffi;
  const CkbMenuButton(
      {Key? key,
      required this.value,
      required this.onChanged,
      required this.child,
      this.trailingIcon,
      this.ffi})
      : super(key: key);

  @override
  Widget build(BuildContext context) {
    return CheckboxMenuButton(
      key: key,
      value: value,
      child: child,
      trailingIcon: trailingIcon,
      onChanged: onChanged != null
          ? (bool? value) {
              if (ffi != null) {
                _menuDismissCallback(ffi!);
              }
              onChanged?.call(value);
            }
          : null,
    );
  }
}

class RdoMenuButton<T> extends StatelessWidget {
  final T value;
  final T? groupValue;
  final ValueChanged<T?>? onChanged;
  final Widget? child;
  final FFI? ffi;
  // When true, submenu will be dismissed on activate; when false, it stays open.
  final bool closeOnActivate;
  const RdoMenuButton({
    Key? key,
    required this.value,
    required this.groupValue,
    required this.child,
    this.ffi,
    this.onChanged,
    this.closeOnActivate = true,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return RadioMenuButton(
      value: value,
      groupValue: groupValue,
      child: child,
      closeOnActivate: closeOnActivate,
      onChanged: onChanged != null
          ? (T? value) {
              if (ffi != null && closeOnActivate) {
                _menuDismissCallback(ffi!);
              }
              onChanged?.call(value);
            }
          : null,
    );
  }
}

class _ToolbarDragHandle extends StatefulWidget {
  final SessionID sessionId;
  final RxDouble fraction;
  final Rx<_ToolbarEdge> edge;
  final Rxn<_ToolbarEdge> previewEdge;
  final Rxn<double> previewFraction;
  final Rxn<Size> toolbarSize;
  final VoidCallback markDragEpoch;
  final VoidCallback syncDockingOptionsAfterDragIfNeeded;
  final bool isHorizontal;
  // Whether multi-edge docking is enabled for this session (toggled in
  // Settings -> Other). When false, the drag handle slides the toolbar
  // horizontally on the top edge and never switches edges.
  final bool multiEdgeEnabled;
  final RxBool dragging;
  final bool compact;

  const _ToolbarDragHandle({
    Key? key,
    required this.sessionId,
    required this.fraction,
    required this.edge,
    required this.previewEdge,
    required this.previewFraction,
    required this.toolbarSize,
    required this.markDragEpoch,
    required this.syncDockingOptionsAfterDragIfNeeded,
    required this.isHorizontal,
    required this.multiEdgeEnabled,
    required this.dragging,
    this.compact = false,
  }) : super(key: key);

  @override
  State<_ToolbarDragHandle> createState() => _ToolbarDragHandleState();
}

class _ToolbarDragHandleState extends State<_ToolbarDragHandle> {
  double left = 0.0;
  double right = 1.0;
  Offset? _lastPointerDown;
  Offset? _dragGrabOffset;
  double? _dragLongAxisGrabOffset;
  Size? _dragToolbarSize;

  @override
  initState() {
    super.initState();

    final confLeft = double.tryParse(
        bind.mainGetLocalOption(key: kOptionRemoteMenubarDragLeft));
    if (confLeft == null) {
      bind.mainSetLocalOption(
          key: kOptionRemoteMenubarDragLeft, value: left.toString());
    } else {
      left = confLeft;
    }
    final confRight = double.tryParse(
        bind.mainGetLocalOption(key: kOptionRemoteMenubarDragRight));
    if (confRight == null) {
      bind.mainSetLocalOption(
          key: kOptionRemoteMenubarDragRight, value: right.toString());
    } else {
      right = confRight;
    }
  }

  // Bias applied to the currently-previewed edge so a drag hovering between
  // two edges doesn't flicker. Only relevant when multi-edge is enabled.
  static const double _switchHysteresisPx = 50.0;

  _ToolbarEdge _nearestToolbarEdge(Offset cursor, Size mediaSize) {
    if (!widget.multiEdgeEnabled) return widget.edge.value;

    double rawDist(_ToolbarEdge e) {
      switch (e) {
        case _ToolbarEdge.top:
          return cursor.dy;
        case _ToolbarEdge.bottom:
          return mediaSize.height - cursor.dy;
        case _ToolbarEdge.left:
          return cursor.dx;
        case _ToolbarEdge.right:
          return mediaSize.width - cursor.dx;
      }
    }

    final previewed = widget.previewEdge.value;
    var winner = widget.edge.value;
    var best = double.infinity;
    for (final e in _ToolbarEdge.values) {
      final biased =
          e == previewed ? rawDist(e) - _switchHysteresisPx : rawDist(e);
      if (biased < best) {
        best = biased;
        winner = e;
      }
    }
    return winner;
  }

  void _ensureDragGrabOffset(Offset cursor) {
    if (_dragGrabOffset != null) return;
    final mediaSize = MediaQueryData.fromView(View.of(context)).size;
    final toolbarSize =
        _toolbarSizeForEdge(widget.edge.value, widget.toolbarSize.value);
    _dragToolbarSize = toolbarSize;
    final toolbarOffset = _toolbarOffsetForEdge(
      edge: widget.edge.value,
      fraction: widget.fraction.value,
      parentSize: mediaSize,
      toolbarSize: toolbarSize,
    );
    _dragGrabOffset = cursor - toolbarOffset;
    _dragLongAxisGrabOffset = _isHorizontalEdge(widget.edge.value)
        ? _dragGrabOffset?.dx
        : _dragGrabOffset?.dy;
  }

  double _dragGrabOffsetForEdge(_ToolbarEdge edge, Size toolbarSize) {
    final offset = _dragLongAxisGrabOffset ?? 0;
    final extent =
        _isHorizontalEdge(edge) ? toolbarSize.width : toolbarSize.height;
    return _clampToolbarFraction(offset, 0, extent);
  }

  void _updatePreview(Offset cursor) {
    _ensureDragGrabOffset(cursor);
    final mediaSize = MediaQueryData.fromView(View.of(context)).size;
    final winner = _nearestToolbarEdge(cursor, mediaSize);
    widget.previewEdge.value = winner;

    final toolbarSize = _toolbarSizeForEdge(winner, _dragToolbarSize);
    final grabOffset = _dragGrabOffsetForEdge(winner, toolbarSize);
    final double frac;
    if (winner == _ToolbarEdge.top || winner == _ToolbarEdge.bottom) {
      frac = _fractionForAlignedDrag(
        cursor: cursor.dx,
        grabOffset: grabOffset,
        parentExtent: mediaSize.width,
        toolbarExtent: toolbarSize.width,
        left: left,
        right: right,
      );
    } else {
      final fractionBounds = _fractionBoundsForEdge(winner, left, right);
      frac = _fractionForAlignedDrag(
        cursor: cursor.dy,
        grabOffset: grabOffset,
        parentExtent: mediaSize.height,
        toolbarExtent: toolbarSize.height,
        left: fractionBounds.left,
        right: fractionBounds.right,
      );
    }
    widget.previewFraction.value = frac;
  }

  void _resetDragTracking() {
    _lastPointerDown = null;
    _dragGrabOffset = null;
    _dragLongAxisGrabOffset = null;
    _dragToolbarSize = null;
  }

  void _commitPreview() {
    final newEdge = widget.previewEdge.value;
    final frac = widget.previewFraction.value;
    widget.previewEdge.value = null;
    widget.previewFraction.value = null;
    widget.dragging.value = false;
    widget.markDragEpoch();
    _resetDragTracking();
    widget.syncDockingOptionsAfterDragIfNeeded();
    if (newEdge == null || frac == null) return;
    widget.edge.value = newEdge;
    widget.fraction.value = frac;
    _cacheToolbarDockingOptions(
      sessionId: widget.sessionId,
      edge: newEdge,
      fraction: frac,
      multiEdgeEnabled: widget.multiEdgeEnabled,
    );
    bind.sessionPeerOption(
      sessionId: widget.sessionId,
      name: kOptionRemoteMenubarEdge,
      value: _toolbarEdgeToString(newEdge),
    );
    bind.sessionPeerOption(
      sessionId: widget.sessionId,
      name: kOptionRemoteMenubarFraction,
      value: frac.toString(),
    );
    if (widget.multiEdgeEnabled) {
      return;
    }
    bind.sessionPeerOption(
      sessionId: widget.sessionId,
      name: _legacyRemoteMenubarDragX,
      value: frac.toString(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final gripColor = _ToolbarTheme.mutedIconColor(context);
    final icon = Icon(
      widget.isHorizontal ? Icons.drag_indicator : Icons.drag_handle,
      size: widget.compact ? 15 : 16,
      color: gripColor,
    );
    final handleBox = MouseRegion(
      cursor: SystemMouseCursors.grab,
      child: SizedBox(
        width: widget.isHorizontal
            ? (widget.compact ? 18 : 20)
            : (widget.compact ? 20 : _ToolbarTheme.buttonSize),
        height: widget.isHorizontal
            ? (widget.compact ? 20 : _ToolbarTheme.buttonSize)
            : (widget.compact ? 18 : 20),
        child: Center(child: icon),
      ),
    );
    final feedbackChip = Material(
      color: Colors.transparent,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
        decoration: BoxDecoration(
          color: _ToolbarTheme.surfaceColor(context),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(
            color: _ToolbarTheme.accentColor(context).withOpacity(0.55),
            width: 1,
          ),
          boxShadow: [
            BoxShadow(
              color: _ToolbarTheme.shadowColor(context),
              blurRadius: 10,
              offset: const Offset(0, 3),
            ),
          ],
        ),
        child: icon,
      ),
    );

    return Listener(
      onPointerDown: (event) => _lastPointerDown = event.position,
      child: Draggable(
        // When multi-edge docking is off the toolbar stays on the top edge,
        // so lock the feedback to horizontal motion — otherwise the handle
        // floats away from the top while dragging and the toolbar looks
        // unmoored. When multi-edge is on we need 2D drag for snap-to-edge.
        axis: widget.multiEdgeEnabled ? null : Axis.horizontal,
        child: handleBox,
        feedback: feedbackChip,
        onDragStarted: () {
          widget.markDragEpoch();
          final pointerDown = _lastPointerDown;
          if (pointerDown != null) {
            _ensureDragGrabOffset(pointerDown);
          }
          widget.dragging.value = true;
          // Seed the preview at the current docked edge/fraction so something
          // shows the instant the drag begins, before the first onDragUpdate.
          widget.previewEdge.value = widget.edge.value;
          widget.previewFraction.value = widget.fraction.value;
        },
        onDragUpdate: (details) {
          _updatePreview(details.globalPosition);
        },
        onDragEnd: (_) => _commitPreview(),
      ),
    );
  }
}

class InputModeMenu {
  final String key;
  final String menu;

  InputModeMenu({required this.key, required this.menu});
}

_menuDismissCallback(FFI ffi) => ffi.inputModel.refreshMousePos();

Widget _buildPointerTrackWidget(Widget child, FFI? ffi) {
  return Listener(
    onPointerHover: (PointerHoverEvent e) => {
      if (ffi != null) {ffi.inputModel.lastMousePos = e.position}
    },
    child: MouseRegion(
      child: child,
    ),
  );
}

class EdgeThicknessControl extends StatelessWidget {
  final double value;
  final ValueChanged<double>? onChanged;
  final ColorScheme? colorScheme;

  const EdgeThicknessControl({
    Key? key,
    required this.value,
    this.onChanged,
    this.colorScheme,
  }) : super(key: key);

  static const double kMin = 20;
  static const double kMax = 150;

  @override
  Widget build(BuildContext context) {
    final colorScheme = this.colorScheme ?? Theme.of(context).colorScheme;

    final slider = SliderTheme(
      data: SliderTheme.of(context).copyWith(
        activeTrackColor: colorScheme.primary,
        thumbColor: colorScheme.primary,
        overlayColor: colorScheme.primary.withOpacity(0.1),
        showValueIndicator: ShowValueIndicator.never,
        thumbShape: _RectValueThumbShape(
          min: EdgeThicknessControl.kMin,
          max: EdgeThicknessControl.kMax,
          width: 52,
          height: 24,
          radius: 4,
          unit: 'px',
        ),
      ),
      child: Semantics(
        value: value.toInt().toString(),
        child: Slider(
          value: value,
          min: EdgeThicknessControl.kMin,
          max: EdgeThicknessControl.kMax,
          divisions:
              (EdgeThicknessControl.kMax - EdgeThicknessControl.kMin).round(),
          semanticFormatterCallback: (double newValue) =>
              "${newValue.round()}px",
          onChanged: onChanged,
        ),
      ),
    );

    return slider;
  }
}

class _MinimizedMonitorSwitchButton extends StatelessWidget {
  final String id;
  final FFI ffi;

  const _MinimizedMonitorSwitchButton({
    Key? key,
    required this.id,
    required this.ffi,
  }) : super(key: key);

  @override
  Widget build(BuildContext context) {
    const double iconSize = 18;
    final cycle = _MonitorCycle(id, ffi);

    return Obx(() {
      final label = cycle.label;
      if (!mainGetLocalBoolOptionSync(kOptionAllowMonitorSwitchMainToolbar) ||
          !mainGetLocalBoolOptionSync(kOptionAllowMonitorSwitchMinToolbar)) {
        return const Offstage();
      }
      if (cycle.total < 2) return const Offstage();
      final privacyModeState = PrivacyModeState.find(id);
      if (privacyModeState.isNotEmpty &&
          !allowDisplaySwitchInPrivacyMode(
              ffi.ffiModel.pi, privacyModeState.value)) {
        return const Offstage();
      }

      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 1),
        child: Tooltip(
          message: cycle.tooltip,
          waitDuration: const Duration(milliseconds: 350),
          child: SizedBox(
            width: 22,
            height: 22,
            child: TextButton(
              onPressed: cycle.next,
              style: ButtonStyle(
                minimumSize: const WidgetStatePropertyAll(Size.zero),
                padding: const WidgetStatePropertyAll(EdgeInsets.zero),
                shape: WidgetStatePropertyAll(RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(5),
                )),
                backgroundColor: WidgetStateProperty.resolveWith((states) {
                  if (states.contains(WidgetState.hovered)) {
                    return _ToolbarTheme.hoverFillColor(context);
                  }
                  return Colors.transparent;
                }),
              ),
              child: Stack(
                alignment: const Alignment(0, -0.14),
                children: [
                  SvgPicture.asset(
                    'assets/display_switcher.svg',
                    colorFilter: ColorFilter.mode(
                        _ToolbarTheme.blueColor, BlendMode.srcIn),
                    width: iconSize,
                    height: iconSize,
                  ),
                  Text(
                    label,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 8.5,
                      height: 1,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    });
  }
}

class _ToolbarMenuTracker extends InheritedWidget {
  final VoidCallback onMenuOpen;
  final VoidCallback onMenuClose;

  const _ToolbarMenuTracker({
    required this.onMenuOpen,
    required this.onMenuClose,
    required Widget child,
  }) : super(child: child);

  static _ToolbarMenuTracker? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_ToolbarMenuTracker>();

  @override
  bool updateShouldNotify(_ToolbarMenuTracker oldWidget) => false;
}

ThemeData _toolbarMenuThemeData(BuildContext context) {
  return Theme.of(context).copyWith(
    menuButtonTheme: MenuButtonThemeData(
      style: ButtonStyle(
        minimumSize: const WidgetStatePropertyAll(Size(64, 32)),
        textStyle: const WidgetStatePropertyAll(
          TextStyle(fontWeight: FontWeight.normal),
        ),
        shape: WidgetStatePropertyAll(RoundedRectangleBorder(
            borderRadius:
                BorderRadius.circular(_ToolbarTheme.menuButtonBorderRadius))),
      ),
    ),
    dividerTheme: DividerThemeData(
      space: _ToolbarTheme.dividerSpaceToAction,
      color: _ToolbarTheme.dividerColor(context),
    ),
    menuBarTheme: const MenuBarThemeData(
      style: MenuStyle(
        backgroundColor: WidgetStatePropertyAll(Colors.transparent),
        shadowColor: WidgetStatePropertyAll(Colors.transparent),
        surfaceTintColor: WidgetStatePropertyAll(Colors.transparent),
        padding: WidgetStatePropertyAll(EdgeInsets.zero),
        elevation: WidgetStatePropertyAll(0),
        shape: WidgetStatePropertyAll(RoundedRectangleBorder()),
      ),
    ),
  );
}

/// Embedded session controls rendered in the custom window titlebar
/// (`DesktopTab.tail`) for desktop remote sessions — zero floating overlay on
/// top of the remote canvas in windowed mode.
class RemoteTitlebarControls extends StatefulWidget {
  final DesktopTabController tabController;

  const RemoteTitlebarControls({
    Key? key,
    required this.tabController,
  }) : super(key: key);

  @override
  State<RemoteTitlebarControls> createState() => _RemoteTitlebarControlsState();
}

class _RemoteTitlebarControlsState extends State<RemoteTitlebarControls> {
  int _bindRetryCount = 0;

  void _scheduleBindRetry() {
    if (_bindRetryCount >= 20) return;
    _bindRetryCount++;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        setState(() {});
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    if (!isDesktop || isWeb || kUseCompatibleUiMode) {
      return const SizedBox.shrink();
    }
    return Obx(() {
      final tabState = widget.tabController.state.value;
      if (tabState.tabs.isEmpty ||
          tabState.selected < 0 ||
          tabState.selected >= tabState.tabs.length) {
        return const SizedBox.shrink();
      }
      final page = tabState.tabs[tabState.selected].page;
      if (page is! RemotePage) {
        return const SizedBox.shrink();
      }
      final ffi = page.ffiOrNull ??
          (Get.isRegistered<FFI>(tag: page.id)
              ? Get.find<FFI>(tag: page.id)
              : null);
      if (ffi == null) {
        _scheduleBindRetry();
        return const SizedBox.shrink();
      }
      _bindRetryCount = 0;
      if (!useDesktopTitlebarControls(ffi)) {
        return const SizedBox.shrink();
      }
      return Obx(() {
        if (ffi.ffiModel.pi.isSet.isFalse) {
          return const SizedBox.shrink();
        }
        return MultiProvider(
          key: ValueKey('titlebar_controls_${page.id}'),
          providers: [
            ChangeNotifierProvider.value(value: ffi.ffiModel),
            ChangeNotifierProvider.value(value: ffi.imageModel),
            ChangeNotifierProvider.value(value: ffi.cursorModel),
            ChangeNotifierProvider.value(value: ffi.canvasModel),
            ChangeNotifierProvider.value(value: ffi.recordingModel),
          ],
          child: Theme(
            data: _toolbarMenuThemeData(context),
            child: Padding(
              padding: const EdgeInsets.only(right: 4),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  _TitlebarStatusPill(
                    ffi: ffi,
                    startedAt: page.toolbarState.sessionStartedAt,
                  ),
                  _TitlebarMonitorChip(
                    id: page.id,
                    ffi: ffi,
                    setRemoteState: page.setRemoteState,
                  ),
                  _TitlebarRecordingPill(ffi: ffi),
                  _TitlebarVoiceCallButton(id: page.id, ffi: ffi),
                  _TitlebarChatButton(id: page.id, ffi: ffi),
                  _TitlebarControlCenterButton(
                    id: page.id,
                    ffi: ffi,
                    toolbarState: page.toolbarState,
                    setRemoteState: page.setRemoteState,
                  ),
                ],
              ),
            ),
          ),
        );
      });
    });
  }
}

class _TitlebarStatusPill extends StatefulWidget {
  final FFI ffi;
  final DateTime startedAt;

  const _TitlebarStatusPill({
    required this.ffi,
    required this.startedAt,
  });

  @override
  State<_TitlebarStatusPill> createState() => _TitlebarStatusPillState();
}

class _TitlebarStatusPillState extends State<_TitlebarStatusPill> {
  Timer? _timer;
  bool _hovered = false;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Color _dotColor(int? delayMs) {
    if (delayMs == null) return const Color(0xFF10B981);
    if (delayMs <= 50) return const Color(0xFF10B981);
    if (delayMs <= 150) return const Color(0xFFF59E0B);
    return const Color(0xFFEF4444);
  }

  Future<void> _toggleNetworkHud() async {
    const option = 'show-quality-monitor';
    await bind.sessionToggleOption(
      sessionId: widget.ffi.sessionId,
      value: option,
    );
    widget.ffi.qualityMonitorModel.checkShowQualityMonitor(widget.ffi.sessionId);
  }

  @override
  Widget build(BuildContext context) {
    final model = widget.ffi.qualityMonitorModel;
    final elapsed = _formatSessionDuration(
      DateTime.now().difference(widget.startedAt),
    );
    return AnimatedBuilder(
      animation: model,
      builder: (context, _) {
        final rawDelay = model.data.delay?.trim();
        final delayMs = rawDelay != null ? int.tryParse(rawDelay) : null;
        final dotColor = _dotColor(delayMs);
        final active = model.show;
        final bg = active
            ? (_hovered
                ? _ToolbarTheme.activeHoverFillColor(context)
                : _ToolbarTheme.activeFillColor(context))
            : (_hovered
                ? _ToolbarTheme.hoverFillColor(context)
                : Colors.transparent);

        final tooltipParts = <String>[
          if (delayMs != null) '${delayMs}ms',
          if (model.data.fps != null && model.data.fps!.trim().isNotEmpty)
            '${model.data.fps!.trim()} FPS',
          if (model.data.speed != null && model.data.speed!.trim().isNotEmpty)
            model.data.speed!.trim(),
        ];
        final tooltip = tooltipParts.isEmpty
            ? translate('Show network status')
            : '${tooltipParts.join(' · ')}\n${translate('Show network status')}';

        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2),
          child: Tooltip(
            message: tooltip,
            waitDuration: const Duration(milliseconds: 350),
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              onEnter: (_) => setState(() => _hovered = true),
              onExit: (_) => setState(() => _hovered = false),
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: _toggleNetworkHud,
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 120),
                  height: 22,
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  decoration: BoxDecoration(
                    color: bg,
                    borderRadius: BorderRadius.circular(5),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(
                          color: dotColor,
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 5),
                      SizedBox(
                        width: 38,
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerRight,
                          child: Text(
                            delayMs != null ? '${delayMs}ms' : '--ms',
                            maxLines: 1,
                            softWrap: false,
                            style: TextStyle(
                              fontSize: 11,
                              height: 1.1,
                              fontWeight: FontWeight.w500,
                              color: active
                                  ? _ToolbarTheme.accentColor(context)
                                  : _ToolbarTheme.mutedIconColor(context),
                              fontFeatures: const [
                                ui.FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ),
                      ),
                      SizedBox(
                        width: 10,
                        child: Center(
                          child: Text(
                            '·',
                            style: TextStyle(
                              fontSize: 11,
                              height: 1.1,
                              fontWeight: FontWeight.w500,
                              color: active
                                  ? _ToolbarTheme.accentColor(context)
                                  : _ToolbarTheme.mutedIconColor(context),
                            ),
                          ),
                        ),
                      ),
                      SizedBox(
                        width: 54,
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          alignment: Alignment.centerLeft,
                          child: Text(
                            elapsed,
                            maxLines: 1,
                            softWrap: false,
                            style: TextStyle(
                              fontSize: 11,
                              height: 1.1,
                              fontWeight: FontWeight.w500,
                              color: active
                                  ? _ToolbarTheme.accentColor(context)
                                  : _ToolbarTheme.mutedIconColor(context),
                              fontFeatures: const [
                                ui.FontFeature.tabularFigures(),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _TitlebarMonitorChip extends StatefulWidget {
  final String id;
  final FFI ffi;
  final Function(VoidCallback) setRemoteState;

  const _TitlebarMonitorChip({
    required this.id,
    required this.ffi,
    required this.setRemoteState,
  });

  @override
  State<_TitlebarMonitorChip> createState() => _TitlebarMonitorChipState();
}

class _TitlebarMonitorChipState extends State<_TitlebarMonitorChip> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      final pi = widget.ffi.ffiModel.pi;
      final privacyModeState = PrivacyModeState.find(widget.id);
      if (!((privacyModeState.isEmpty ||
              allowDisplaySwitchInPrivacyMode(pi, privacyModeState.value)) &&
          pi.displaysCount.value > 1)) {
        return const SizedBox.shrink();
      }
      final cur = CurrentDisplayState.find(widget.id).value;
      final label = cur == kAllDisplayValue
          ? translate('All monitors')
          : '${translate('Display')} ${cur >= 0 ? cur + 1 : 1}';
      final monitorHelper = _MonitorMenu(
        id: widget.id,
        ffi: widget.ffi,
        edge: _ToolbarEdge.top,
        setRemoteState: widget.setRemoteState,
      );
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: MenuBar(
          children: [
            SubmenuButton(
              menuStyle: _ToolbarTheme.defaultMenuStyle(context).copyWith(
                padding: const WidgetStatePropertyAll(
                  EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                ),
              ),
              style: _ToolbarTheme.defaultMenuButtonStyle,
              onHover: (v) => setState(() => _hovered = v),
              menuChildren: [
                _buildPointerTrackWidget(
                  monitorHelper.buildMonitorSubmenuWidget(context),
                  widget.ffi,
                ),
              ],
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 120),
                height: 22,
                padding: const EdgeInsets.symmetric(horizontal: 7),
                decoration: BoxDecoration(
                  color: _hovered
                      ? _ToolbarTheme.hoverFillColor(context)
                      : Colors.transparent,
                  borderRadius: BorderRadius.circular(5),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.desktop_windows_outlined,
                      size: 13.5,
                      color: _ToolbarTheme.iconColor(context),
                    ),
                    const SizedBox(width: 4),
                    Text(
                      label,
                      style: TextStyle(
                        fontSize: 11.5,
                        height: 1.1,
                        fontWeight: FontWeight.w500,
                        color: _ToolbarTheme.iconColor(context),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      );
    });
  }
}

class _TitlebarRecordingPill extends StatelessWidget {
  final FFI ffi;

  const _TitlebarRecordingPill({required this.ffi});

  @override
  Widget build(BuildContext context) {
    final recordingModel = Provider.of<RecordingModel>(context);
    if (!recordingModel.start) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: Tooltip(
        message: translate('Stop session recording'),
        waitDuration: const Duration(milliseconds: 300),
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            onTap: () => recordingModel.toggle(),
            child: Container(
              height: 22,
              padding: const EdgeInsets.symmetric(horizontal: 7),
              decoration: BoxDecoration(
                color: _ToolbarTheme.redColor,
                borderRadius: BorderRadius.circular(5),
              ),
              child: const Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.fiber_manual_record, size: 9, color: Colors.white),
                  SizedBox(width: 3),
                  Text(
                    'REC',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      height: 1.1,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _TitlebarVoiceCallButton extends StatefulWidget {
  final String id;
  final FFI ffi;

  const _TitlebarVoiceCallButton({
    required this.id,
    required this.ffi,
  });

  @override
  State<_TitlebarVoiceCallButton> createState() =>
      _TitlebarVoiceCallButtonState();
}

class _TitlebarVoiceCallButtonState extends State<_TitlebarVoiceCallButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return Obx(() {
      final status = widget.ffi.chatModel.voiceCallStatus.value;
      if (status == VoiceCallStatus.waitingForResponse) {
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2),
          child: Tooltip(
            message: translate('Stop voice call'),
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                onTap: () =>
                    bind.sessionCloseVoiceCall(sessionId: widget.ffi.sessionId),
                child: Container(
                  width: 24,
                  height: 22,
                  decoration: BoxDecoration(
                    color: _ToolbarTheme.redColor,
                    borderRadius: BorderRadius.circular(5),
                  ),
                  alignment: Alignment.center,
                  child: const Icon(Icons.call_end_rounded,
                      size: 14, color: Colors.white),
                ),
              ),
            ),
          ),
        );
      }
      if (status != VoiceCallStatus.connected) {
        return const SizedBox.shrink();
      }
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: MenuBar(
          children: [
            SubmenuButton(
              menuStyle: _ToolbarTheme.defaultMenuStyle(context),
              style: _ToolbarTheme.defaultMenuButtonStyle,
              onHover: (v) => setState(() => _hovered = v),
              menuChildren: [
                _buildPointerTrackWidget(
                  AudioInput(
                    builder: (devices, currentDevice, setDevice) {
                      return Column(
                        children: devices
                            .map((d) => RdoMenuButton<String>(
                                  child: Container(
                                    constraints:
                                        const BoxConstraints(maxWidth: 250),
                                    child: Text(d,
                                        overflow: TextOverflow.ellipsis),
                                  ),
                                  value: d,
                                  groupValue: currentDevice,
                                  onChanged: (v) {
                                    if (v != null) setDevice(v);
                                  },
                                  ffi: widget.ffi,
                                ))
                            .toList(),
                      );
                    },
                    isCm: false,
                    isVoiceCall: true,
                  ),
                  widget.ffi,
                ),
                const Divider(),
                _buildPointerTrackWidget(
                  MenuButton(
                    child: Text(translate('Stop voice call')),
                    onPressed: () => bind.sessionCloseVoiceCall(
                        sessionId: widget.ffi.sessionId),
                    ffi: widget.ffi,
                  ),
                  widget.ffi,
                ),
              ],
              child: Tooltip(
                message: translate('Voice call'),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 120),
                  width: 24,
                  height: 22,
                  decoration: BoxDecoration(
                    color: _hovered
                        ? _ToolbarTheme.activeHoverFillColor(context)
                        : _ToolbarTheme.activeFillColor(context),
                    borderRadius: BorderRadius.circular(5),
                  ),
                  alignment: Alignment.center,
                  child: Icon(
                    Icons.mic_rounded,
                    size: 14.5,
                    color: _ToolbarTheme.accentColor(context),
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    });
  }
}

class _TitlebarChatButton extends StatefulWidget {
  final String id;
  final FFI ffi;

  const _TitlebarChatButton({
    required this.id,
    required this.ffi,
  });

  @override
  State<_TitlebarChatButton> createState() => _TitlebarChatButtonState();
}

class _TitlebarChatButtonState extends State<_TitlebarChatButton> {
  final _key = GlobalKey();
  bool _hovered = false;

  void _openTextChat() {
    final renderBox = _key.currentContext?.findRenderObject() as RenderBox?;
    Offset? initPos;
    if (renderBox != null) {
      final pos = renderBox.localToGlobal(Offset.zero);
      initPos = Offset(pos.dx, pos.dy + _ToolbarTheme.dividerHeight);
    }
    widget.ffi.chatModel
        .changeCurrentKey(MessageKey(widget.ffi.id, ChatModel.clientModeID));
    widget.ffi.chatModel.toggleChatOverlay(chatInitPos: initPos);
  }

  @override
  Widget build(BuildContext context) {
    final hideVoice =
        bind.mainGetBuildinOption(key: kOptionHideToolbarVoiceCall) == 'Y';
    final iconBox = AnimatedContainer(
      key: _key,
      duration: const Duration(milliseconds: 120),
      width: 24,
      height: 22,
      decoration: BoxDecoration(
        color: _hovered
            ? _ToolbarTheme.hoverFillColor(context)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(5),
      ),
      alignment: Alignment.center,
      child: Icon(
        Icons.chat_bubble_outline_rounded,
        size: 14.5,
        color: _ToolbarTheme.iconColor(context),
      ),
    );

    if (hideVoice) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: Tooltip(
          message: translate('Text chat'),
          waitDuration: const Duration(milliseconds: 350),
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            onEnter: (_) => setState(() => _hovered = true),
            onExit: (_) => setState(() => _hovered = false),
            child: GestureDetector(
              onTap: _openTextChat,
              child: iconBox,
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: MenuBar(
        children: [
          SubmenuButton(
            menuStyle: _ToolbarTheme.defaultMenuStyle(context),
            style: _ToolbarTheme.defaultMenuButtonStyle,
            onHover: (v) => setState(() => _hovered = v),
            menuChildren: [
              _buildPointerTrackWidget(
                MenuButton(
                  leadingIcon: const Icon(Icons.chat_bubble_outline_rounded,
                      size: 16),
                  child: Text(translate('Text chat')),
                  ffi: widget.ffi,
                  onPressed: _openTextChat,
                ),
                widget.ffi,
              ),
              _buildPointerTrackWidget(
                MenuButton(
                  leadingIcon: const Icon(Icons.mic_none_rounded, size: 16),
                  child: Text(translate('Voice call')),
                  ffi: widget.ffi,
                  onPressed: () => bind.sessionRequestVoiceCall(
                      sessionId: widget.ffi.sessionId),
                ),
                widget.ffi,
              ),
            ],
            child: Tooltip(
              message: translate('Chat'),
              waitDuration: const Duration(milliseconds: 350),
              child: iconBox,
            ),
          ),
        ],
      ),
    );
  }
}

class _TitlebarControlCenterButton extends StatefulWidget {
  final String id;
  final FFI ffi;
  final ToolbarState toolbarState;
  final Function(VoidCallback) setRemoteState;

  const _TitlebarControlCenterButton({
    required this.id,
    required this.ffi,
    required this.toolbarState,
    required this.setRemoteState,
  });

  @override
  State<_TitlebarControlCenterButton> createState() =>
      _TitlebarControlCenterButtonState();
}

class _TitlebarControlCenterButtonState
    extends State<_TitlebarControlCenterButton> {
  bool _hovered = false;

  Widget? _shortcutHintWidget(BuildContext context, String? hint) {
    if (hint == null || hint.isEmpty) return null;
    return Padding(
      padding: const EdgeInsets.only(left: 16),
      child: Text(
        hint,
        style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: Theme.of(context).hintColor,
              fontSize: 11.5,
            ),
      ),
    );
  }

  Future<void> _toggleNetworkStatus() async {
    const option = 'show-quality-monitor';
    await bind.sessionToggleOption(
      sessionId: widget.ffi.sessionId,
      value: option,
    );
    widget.ffi.qualityMonitorModel.checkShowQualityMonitor(widget.ffi.sessionId);
  }

  List<Widget> _buildControlCenterItems(BuildContext context) {
    final ffi = widget.ffi;
    final id = widget.id;
    final pi = ffi.ffiModel.pi;
    final ffiModel = Provider.of<FfiModel>(context);
    final recordingModel = Provider.of<RecordingModel>(context);
    final privacyModeState = PrivacyModeState.find(id);
    final hasMultiDisplay = (privacyModeState.isEmpty ||
            allowDisplaySwitchInPrivacyMode(pi, privacyModeState.value)) &&
        pi.displaysCount.value > 1;
    final curDisplay = CurrentDisplayState.find(id).value;
    final curDisplayLabel = curDisplay == kAllDisplayValue
        ? translate('All monitors')
        : '${translate('Display')} ${curDisplay >= 0 ? curDisplay + 1 : 1}';

    final monitorHelper = _MonitorMenu(
      id: id,
      ffi: ffi,
      edge: _ToolbarEdge.top,
      setRemoteState: widget.setRemoteState,
    );

    final hideRecordingButton =
        bind.mainGetLocalOption(key: kOptionHideRecordingButton) == 'Y';
    final canRecord = !isWeb &&
        !hideRecordingButton &&
        (recordingModel.start || ffiModel.permissions['recording'] != false);

    final fullscreenShortcut = _builtinShortcutHint(
      kShortcutActionToggleFullscreen,
      'Ctrl+Alt+F',
      'Cmd+Option+F',
    );
    final hideFullscreenBarShortcut = _builtinShortcutHint(
      kShortcutActionToggleToolbar,
      'Ctrl+Alt+G',
      'Cmd+Option+G',
    );
    final nextDisplayShortcut =
        ShortcutDisplay.formatFor(kShortcutActionSwitchDisplayNext);

    final items = <Widget>[
      if (hasMultiDisplay) ...[
        _SubmenuButton(
          ffi: ffi,
          leadingIcon: const Icon(Icons.desktop_windows_outlined, size: 16),
          child: Text(curDisplayLabel),
          menuChildren: [monitorHelper.buildMonitorSubmenuWidget(context)],
        ),
        MenuButton(
          leadingIcon: const Icon(Icons.swap_horiz_rounded, size: 16),
          trailingIcon: _shortcutHintWidget(context, nextDisplayShortcut),
          child: Text(translate('Next display')),
          ffi: ffi,
          onPressed: () => _MonitorCycle(id, ffi).next(),
        ),
        const Divider(),
      ],
      _SubmenuButton(
        ffi: ffi,
        leadingIcon: const Icon(Icons.bolt_rounded, size: 16),
        child: Text(translate('Control Actions')),
        menuChildren: _ControlMenu.buildMenuChildren(context, id, ffi),
      ),
      if (bind.mainGetBuildinOption(key: kOptionHideToolbarDisplaySettings) !=
          'Y')
        _DisplayMenu(
          id: id,
          ffi: ffi,
          state: widget.toolbarState,
          setFullscreen: stateGlobal.setFullscreen,
          asSubmenuItem: true,
          leadingIcon: const Icon(Icons.monitor_rounded, size: 16),
        ),
      if (ffi.connType == ConnType.defaultConn &&
          bind.mainGetBuildinOption(key: kOptionHideToolbarKeyboardSettings) !=
              'Y' &&
          ffiModel.keyboard)
        _KeyboardMenu(
          id: id,
          ffi: ffi,
          asSubmenuItem: true,
          leadingIcon: const Icon(Icons.keyboard_outlined, size: 16),
        ),
      if (canRecord)
        MenuButton(
          leadingIcon: Icon(
            recordingModel.start
                ? Icons.stop_circle_outlined
                : Icons.fiber_manual_record_outlined,
            size: 16,
            color: recordingModel.start ? _ToolbarTheme.redColor : null,
          ),
          child: Text(translate(recordingModel.start
              ? 'Stop session recording'
              : 'Start session recording')),
          ffi: ffi,
          onPressed: () => recordingModel.toggle(),
        ),
      _SubmenuButton(
        ffi: ffi,
        leadingIcon: const Icon(Icons.grid_view_rounded, size: 16),
        child: Text(translate('More')),
        menuChildren: [
          AnimatedBuilder(
            animation: ffi.qualityMonitorModel,
            builder: (context, _) => CkbMenuButton(
              value: ffi.qualityMonitorModel.show,
              onChanged: (_) => _toggleNetworkStatus(),
              ffi: ffi,
              child: Text(translate('Show network status')),
            ),
          ),
          Obx(() => CkbMenuButton(
                value: widget.toolbarState.hideInFullscreen.value,
                onChanged: (_) => widget.toolbarState.switchHideInFullscreen(),
                trailingIcon:
                    _shortcutHintWidget(context, hideFullscreenBarShortcut),
                ffi: ffi,
                child: Text(translate('Hide toolbar in fullscreen')),
              )),
        ],
      ),
      const Divider(),
      Obx(() => MenuButton(
            leadingIcon: Icon(
              stateGlobal.fullscreen.isTrue
                  ? Icons.fullscreen_exit_rounded
                  : Icons.fullscreen_rounded,
              size: 16,
            ),
            trailingIcon: _shortcutHintWidget(context, fullscreenShortcut),
            child: Text(translate(stateGlobal.fullscreen.isTrue
                ? 'Exit Fullscreen'
                : 'Fullscreen')),
            ffi: ffi,
            onPressed: () =>
                stateGlobal.setFullscreen(!stateGlobal.fullscreen.value),
          )),
      MenuButton(
        leadingIcon: Icon(
          Icons.logout_rounded,
          size: 16,
          color: _ToolbarTheme.dangerIdleIconColor(context),
        ),
        child: Text(
          translate('Exit remote control'),
          style: TextStyle(
            color: _ToolbarTheme.dangerIdleIconColor(context),
          ),
        ),
        ffi: ffi,
        onPressed: () async {
          if (await showConnEndAuditDialogCloseCanceled(ffi: ffi)) {
            return;
          }
          closeConnection(id: id);
        },
      ),
    ];

    return items
        .map((e) => _buildPointerTrackWidget(e, ffi))
        .toList(growable: false);
  }

  @override
  Widget build(BuildContext context) {
    final dark = _ToolbarTheme.isDark(context);
    return Padding(
      padding: const EdgeInsets.only(left: 2, right: 2),
      child: MenuBar(
        children: [
          SubmenuButton(
            menuStyle: _ToolbarTheme.defaultMenuStyle(context),
            style: _ToolbarTheme.defaultMenuButtonStyle,
            onHover: (v) => setState(() => _hovered = v),
            menuChildren: _buildControlCenterItems(context),
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 120),
              height: 22,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              decoration: BoxDecoration(
                color: _hovered
                    ? _ToolbarTheme.hoverFillColor(context)
                    : (dark
                        ? Colors.white.withOpacity(0.06)
                        : const Color(0x0D0F172A)),
                borderRadius: BorderRadius.circular(5),
                border: Border.all(
                  color: _ToolbarTheme.hairlineColor(context),
                  width: 0.75,
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.tune_rounded,
                    size: 13.5,
                    color: _ToolbarTheme.iconColor(context),
                  ),
                  const SizedBox(width: 4),
                  Text(
                    translate('Control Center'),
                    style: TextStyle(
                      fontSize: 11.5,
                      height: 1.1,
                      fontWeight: FontWeight.w500,
                      color: _ToolbarTheme.iconColor(context),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
