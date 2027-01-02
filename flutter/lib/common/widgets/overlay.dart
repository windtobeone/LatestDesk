import 'dart:async';
import 'dart:ui' as ui;

import 'package:debounce_throttle/debounce_throttle.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:get/get.dart';

import '../../consts.dart';
import '../../desktop/widgets/tabbar_widget.dart';
import '../../models/chat_model.dart';
import '../../models/model.dart';
import 'chat_page.dart';

class DraggableChatWindow extends StatelessWidget {
  const DraggableChatWindow(
      {Key? key,
      this.position = Offset.zero,
      required this.width,
      required this.height,
      required this.chatModel})
      : super(key: key);

  final Offset position;
  final double width;
  final double height;
  final ChatModel chatModel;

  @override
  Widget build(BuildContext context) {
    if (draggablePositions.chatWindow.isInvalid()) {
      draggablePositions.chatWindow.update(position);
    }
    return isIOS
        ? IOSDraggable(
            position: draggablePositions.chatWindow,
            chatModel: chatModel,
            width: width,
            height: height,
            builder: (context) {
              return Column(
                children: [
                  _buildMobileAppBar(context),
                  Expanded(
                    child: ChatPage(chatModel: chatModel),
                  ),
                ],
              );
            },
          )
        : Draggable(
            checkKeyboard: true,
            checkScreenSize: true,
            position: draggablePositions.chatWindow,
            width: width,
            height: height,
            chatModel: chatModel,
            builder: (context, onPanUpdate) {
              final child = Scaffold(
                resizeToAvoidBottomInset: false,
                appBar: CustomAppBar(
                  onPanUpdate: onPanUpdate,
                  appBar: (isDesktop || isWebDesktop)
                      ? _buildDesktopAppBar(context)
                      : _buildMobileAppBar(context),
                ),
                body: ChatPage(chatModel: chatModel),
              );
              return Container(
                  decoration:
                      BoxDecoration(border: Border.all(color: MyTheme.border)),
                  child: child);
            });
  }

  Widget _buildMobileAppBar(BuildContext context) {
    return Container(
      color: Theme.of(context).colorScheme.primary,
      height: 50,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Padding(
              padding: const EdgeInsets.symmetric(horizontal: 15),
              child: Text(
                translate("Chat"),
                style: const TextStyle(
                    color: Colors.white,
                    fontFamily: 'WorkSans',
                    fontWeight: FontWeight.bold,
                    fontSize: 20),
              )),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              IconButton(
                  onPressed: () {
                    chatModel.hideChatWindowOverlay();
                  },
                  icon: const Icon(
                    Icons.keyboard_arrow_down,
                    color: Colors.white,
                  )),
              IconButton(
                  onPressed: () {
                    chatModel.hideChatWindowOverlay();
                    chatModel.hideChatIconOverlay();
                  },
                  icon: const Icon(
                    Icons.close,
                    color: Colors.white,
                  ))
            ],
          )
        ],
      ),
    );
  }

  Widget _buildDesktopAppBar(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
          border: Border(
              bottom: BorderSide(
                  color: Theme.of(context).hintColor.withOpacity(0.4)))),
      height: 38,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Padding(
              padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 8),
              child: Obx(() => Opacity(
                  opacity: chatModel.isWindowFocus.value ? 1.0 : 0.4,
                  child: Row(children: [
                    Icon(Icons.chat_bubble_outline,
                        size: 20, color: Theme.of(context).colorScheme.primary),
                    SizedBox(width: 6),
                    Text(translate("Chat"))
                  ])))),
          Padding(
              padding: EdgeInsets.all(2),
              child: ActionIcon(
                message: 'Close',
                icon: IconFont.close,
                onTap: chatModel.hideChatWindowOverlay,
                isClose: true,
                boxSize: 32,
              ))
        ],
      ),
    );
  }
}

class CustomAppBar extends StatelessWidget implements PreferredSizeWidget {
  final GestureDragUpdateCallback onPanUpdate;
  final Widget appBar;

  const CustomAppBar(
      {Key? key, required this.onPanUpdate, required this.appBar})
      : super(key: key);

  @override
  Widget build(BuildContext context) {
    return GestureDetector(onPanUpdate: onPanUpdate, child: appBar);
  }

  @override
  Size get preferredSize => const Size.fromHeight(kToolbarHeight);
}

/// floating buttons of back/home/recent actions for android
class DraggableMobileActions extends StatelessWidget {
  DraggableMobileActions(
      {this.onBackPressed,
      this.onRecentPressed,
      this.onHomePressed,
      this.onHidePressed,
      required this.position,
      required this.width,
      required this.height,
      required this.scale});

  final double scale;
  final DraggableKeyPosition position;
  final double width;
  final double height;
  final VoidCallback? onBackPressed;
  final VoidCallback? onHomePressed;
  final VoidCallback? onRecentPressed;
  final VoidCallback? onHidePressed;

  @override
  Widget build(BuildContext context) {
    return Draggable(
        position: position,
        width: scale * width,
        height: scale * height,
        builder: (_, onPanUpdate) {
          return GestureDetector(
              onPanUpdate: onPanUpdate,
              child: Card(
                  color: Colors.transparent,
                  shadowColor: Colors.transparent,
                  child: Container(
                    decoration: BoxDecoration(
                        color: MyTheme.accent.withOpacity(0.4),
                        borderRadius:
                            BorderRadius.all(Radius.circular(15 * scale))),
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.spaceAround,
                      children: [
                        IconButton(
                            color: Colors.white,
                            onPressed: onBackPressed,
                            splashRadius: kDesktopIconButtonSplashRadius,
                            icon: const Icon(Icons.arrow_back),
                            iconSize: 24 * scale),
                        IconButton(
                            color: Colors.white,
                            onPressed: onHomePressed,
                            splashRadius: kDesktopIconButtonSplashRadius,
                            icon: const Icon(Icons.home),
                            iconSize: 24 * scale),
                        IconButton(
                            color: Colors.white,
                            onPressed: onRecentPressed,
                            splashRadius: kDesktopIconButtonSplashRadius,
                            icon: const Icon(Icons.more_horiz),
                            iconSize: 24 * scale),
                        const VerticalDivider(
                          width: 0,
                          thickness: 2,
                          indent: 10,
                          endIndent: 10,
                        ),
                        IconButton(
                            color: Colors.white,
                            onPressed: onHidePressed,
                            splashRadius: kDesktopIconButtonSplashRadius,
                            icon: const Icon(Icons.keyboard_arrow_down),
                            iconSize: 24 * scale),
                      ],
                    ),
                  )));
        });
  }
}

class DraggableKeyPosition {
  final String key;
  Offset _pos;
  late Debouncer<int> _debouncerStore;
  DraggableKeyPosition(this.key)
      : _pos = DraggablePositions.kInvalidDraggablePosition;

  get pos => _pos;

  _loadPosition(String k) {
    final value = bind.getLocalFlutterOption(k: k);
    if (value.isNotEmpty) {
      final parts = value.split(',');
      if (parts.length == 2) {
        return Offset(double.parse(parts[0]), double.parse(parts[1]));
      }
    }
    return DraggablePositions.kInvalidDraggablePosition;
  }

  load() {
    _pos = _loadPosition(key);
    _debouncerStore = Debouncer<int>(const Duration(milliseconds: 500),
        onChanged: (v) => _store(), initialValue: 0);
  }

  update(Offset pos) {
    _pos = pos;
    _triggerStore();
  }

  // Adjust position to keep it in the screen
  // Only used for desktop and web desktop
  tryAdjust(double w, double h, double scale) {
    final size = MediaQuery.of(Get.context!).size;
    w = w * scale;
    h = h * scale;
    double x = _pos.dx;
    double y = _pos.dy;
    if (x + w > size.width) {
      x = size.width - w;
    }
    final tabBarHeight = isDesktop ? kDesktopRemoteTabBarHeight : 0;
    if (y + h > (size.height - tabBarHeight)) {
      y = size.height - tabBarHeight - h;
    }
    if (x < 0) {
      x = 0;
    }
    if (y < 0) {
      y = 0;
    }
    if (x != _pos.dx || y != _pos.dy) {
      update(Offset(x, y));
    }
  }

  isInvalid() {
    return _pos == DraggablePositions.kInvalidDraggablePosition;
  }

  _triggerStore() => _debouncerStore.value = _debouncerStore.value + 1;
  _store() {
    bind.setLocalFlutterOption(k: key, v: '${_pos.dx},${_pos.dy}');
  }
}

class DraggablePositions {
  static const kChatWindow = 'draggablePositionChat';
  static const kMobileActions = 'draggablePositionMobile';
  static const kIOSDraggable = 'draggablePositionIOS';

  static const kInvalidDraggablePosition = Offset(-999999, -999999);
  final chatWindow = DraggableKeyPosition(kChatWindow);
  final mobileActions = DraggableKeyPosition(kMobileActions);
  final iOSDraggable = DraggableKeyPosition(kIOSDraggable);

  load() {
    chatWindow.load();
    mobileActions.load();
    iOSDraggable.load();
  }
}

DraggablePositions draggablePositions = DraggablePositions();

class Draggable extends StatefulWidget {
  Draggable(
      {Key? key,
      this.checkKeyboard = false,
      this.checkScreenSize = false,
      required this.position,
      required this.width,
      required this.height,
      this.chatModel,
      required this.builder})
      : super(key: key);

  final bool checkKeyboard;
  final bool checkScreenSize;
  final DraggableKeyPosition position;
  final double width;
  final double height;
  final ChatModel? chatModel;
  final Widget Function(BuildContext, GestureDragUpdateCallback) builder;

  @override
  State<StatefulWidget> createState() => _DraggableState(chatModel);
}

class _DraggableState extends State<Draggable> {
  late ChatModel? _chatModel;
  bool _keyboardVisible = false;
  double _saveHeight = 0;
  double _lastBottomHeight = 0;

  _DraggableState(ChatModel? chatModel) {
    _chatModel = chatModel;
  }

  get position => widget.position.pos;

  void onPanUpdate(DragUpdateDetails d) {
    final offset = d.delta;
    final size = MediaQuery.of(context).size;
    double x = 0;
    double y = 0;

    if (position.dx + offset.dx + widget.width > size.width) {
      x = size.width - widget.width;
    } else if (position.dx + offset.dx < 0) {
      x = 0;
    } else {
      x = position.dx + offset.dx;
    }

    if (position.dy + offset.dy + widget.height > size.height) {
      y = size.height - widget.height;
    } else if (position.dy + offset.dy < 0) {
      y = 0;
    } else {
      y = position.dy + offset.dy;
    }
    setState(() {
      widget.position.update(Offset(x, y));
    });
    _chatModel?.setChatWindowPosition(position);
  }

  checkScreenSize() {
    // Ensure the draggable always stays within current screen bounds
    widget.position.tryAdjust(widget.width, widget.height, 1);
  }

  checkKeyboard() {
    final bottomHeight = MediaQuery.of(context).viewInsets.bottom;
    final currentVisible = bottomHeight != 0;

    // save
    if (!_keyboardVisible && currentVisible) {
      _saveHeight = position.dy;
    }

    // reset
    if (_lastBottomHeight > 0 && bottomHeight == 0) {
      setState(() {
        widget.position.update(Offset(position.dx, _saveHeight));
      });
    }

    // onKeyboardVisible
    if (_keyboardVisible && currentVisible) {
      final sumHeight = bottomHeight + widget.height;
      final contextHeight = MediaQuery.of(context).size.height;
      if (sumHeight + position.dy > contextHeight) {
        final y = contextHeight - sumHeight;
        setState(() {
          widget.position.update(Offset(position.dx, y));
        });
      }
    }

    _keyboardVisible = currentVisible;
    _lastBottomHeight = bottomHeight;
  }

  @override
  Widget build(BuildContext context) {
    if (widget.checkKeyboard) {
      checkKeyboard();
    }
    if (widget.checkScreenSize) {
      checkScreenSize();
    }
    return Stack(children: [
      Positioned(
          top: position.dy,
          left: position.dx,
          width: widget.width,
          height: widget.height,
          child: widget.builder(context, onPanUpdate))
    ]);
  }
}

class IOSDraggable extends StatefulWidget {
  const IOSDraggable(
      {Key? key,
      this.chatModel,
      required this.position,
      required this.width,
      required this.height,
      required this.builder})
      : super(key: key);

  final DraggableKeyPosition position;
  final ChatModel? chatModel;
  final double width;
  final double height;
  final Widget Function(BuildContext) builder;

  @override
  IOSDraggableState createState() =>
      IOSDraggableState(chatModel, width, height);
}

class IOSDraggableState extends State<IOSDraggable> {
  late ChatModel? _chatModel;
  late double _width;
  late double _height;
  bool _keyboardVisible = false;
  double _saveHeight = 0;
  double _lastBottomHeight = 0;

  IOSDraggableState(ChatModel? chatModel, double w, double h) {
    _chatModel = chatModel;
    _width = w;
    _height = h;
  }

  DraggableKeyPosition get position => widget.position;

  checkKeyboard() {
    final bottomHeight = MediaQuery.of(context).viewInsets.bottom;
    final currentVisible = bottomHeight != 0;

    // save
    if (!_keyboardVisible && currentVisible) {
      _saveHeight = position.pos.dy;
    }

    // reset
    if (_lastBottomHeight > 0 && bottomHeight == 0) {
      setState(() {
        position.update(Offset(position.pos.dx, _saveHeight));
      });
    }

    // onKeyboardVisible
    if (_keyboardVisible && currentVisible) {
      final sumHeight = bottomHeight + _height;
      final contextHeight = MediaQuery.of(context).size.height;
      if (sumHeight + position.pos.dy > contextHeight) {
        final y = contextHeight - sumHeight;
        setState(() {
          position.update(Offset(position.pos.dx, y));
        });
      }
    }

    _keyboardVisible = currentVisible;
    _lastBottomHeight = bottomHeight;
  }

  @override
  void initState() {
    super.initState();
    position.tryAdjust(_width, _height, 1);
  }

  @override
  Widget build(BuildContext context) {
    checkKeyboard();
    return Stack(
      children: [
        Positioned(
          left: position.pos.dx,
          top: position.pos.dy,
          child: GestureDetector(
            onPanUpdate: (details) {
              setState(() {
                position.update(position.pos + details.delta);
              });
              _chatModel?.setChatWindowPosition(position.pos);
            },
            child: Material(
              child: Container(
                width: _width,
                height: _height,
                decoration:
                    BoxDecoration(border: Border.all(color: MyTheme.border)),
                child: widget.builder(context),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class QualityMonitor extends StatefulWidget {
  final QualityMonitorModel qualityMonitorModel;
  final DateTime? startedAt;
  const QualityMonitor(
    this.qualityMonitorModel, {
    Key? key,
    this.startedAt,
  }) : super(key: key);

  @override
  State<QualityMonitor> createState() => _QualityMonitorState();
}

class _QualityMonitorState extends State<QualityMonitor> {
  late final DateTime _startedAt = widget.startedAt ?? DateTime.now();
  Timer? _elapsedTimer;

  @override
  void initState() {
    super.initState();
    widget.qualityMonitorModel.addListener(_onModelChanged);
    _syncTimer();
  }

  @override
  void didUpdateWidget(covariant QualityMonitor oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.qualityMonitorModel != widget.qualityMonitorModel) {
      oldWidget.qualityMonitorModel.removeListener(_onModelChanged);
      widget.qualityMonitorModel.addListener(_onModelChanged);
    }
    _syncTimer();
  }

  void _onModelChanged() {
    _syncTimer();
    if (mounted) setState(() {});
  }

  void _syncTimer() {
    if (widget.qualityMonitorModel.show) {
      _elapsedTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted) setState(() {});
      });
    } else {
      _elapsedTimer?.cancel();
      _elapsedTimer = null;
    }
  }

  @override
  void dispose() {
    _elapsedTimer?.cancel();
    widget.qualityMonitorModel.removeListener(_onModelChanged);
    super.dispose();
  }

  String _formatDuration(Duration d) {
    final totalSeconds = d.inSeconds < 0 ? 0 : d.inSeconds;
    final hours = (totalSeconds ~/ 3600).toString().padLeft(2, '0');
    final minutes = ((totalSeconds % 3600) ~/ 60).toString().padLeft(2, '0');
    final seconds = (totalSeconds % 60).toString().padLeft(2, '0');
    return '$hours:$minutes:$seconds';
  }

  String _formatBitrate(String? rawSpeed) {
    if (rawSpeed == null || rawSpeed.trim().isEmpty) return '0.0 Kbps';
    final s = rawSpeed.trim();
    final match =
        RegExp(r'^([0-9]+(?:\.[0-9]+)?)\s*([A-Za-z/]+)?$').firstMatch(s);
    if (match == null) return s;
    final val = double.tryParse(match.group(1) ?? '');
    if (val == null) return s;
    final unit = (match.group(2) ?? '').toLowerCase();
    double kbps;
    if (unit == 'kb/s') {
      kbps = val * 8.0;
    } else if (unit == 'mb/s') {
      kbps = val * 8000.0;
    } else if (unit == 'b/s') {
      kbps = val * 8.0 / 1000.0;
    } else if (unit == 'kbps') {
      kbps = val;
    } else if (unit == 'mbps') {
      kbps = val * 1000.0;
    } else {
      return s;
    }
    if (kbps >= 1000.0) {
      return '${(kbps / 1000.0).toStringAsFixed(1)} Mbps';
    }
    return '${kbps.toStringAsFixed(1)} Kbps';
  }

  String _formatTransport(FfiModel? ffiModel) {
    final streamType = (ffiModel?.cachedPeerData.streamType ?? '').trim();
    final isDirect = ffiModel?.direct;
    if (streamType.contains('(') && streamType.contains(')')) {
      return streamType
          .replaceAll('(', '')
          .replaceAll(')', '')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim();
    }
    if (isDirect != null) {
      final mode = isDirect ? 'Direct' : 'Relay';
      return streamType.isNotEmpty ? '$streamType $mode' : mode;
    }
    return streamType;
  }

  String _formatResolutionLabel(int w, int h) {
    if (w <= 0 || h <= 0) return '';
    if (h >= 4320) return '8K';
    if (h == 2160) return '4K';
    if (h == 1440) return '2K';
    if (h == 1080) return '1080P';
    if (h == 900) return '900P';
    if (h == 720) return '720P';
    return '${w}x$h';
  }

  String _resolveResolution(QualityMonitorData data, FfiModel? ffiModel) {
    final raw = data.resolution?.trim();
    if (raw != null && raw.contains('x')) {
      final parts = raw.split('x');
      if (parts.length == 2) {
        final w = int.tryParse(parts[0].trim()) ?? 0;
        final h = int.tryParse(parts[1].trim()) ?? 0;
        final label = _formatResolutionLabel(w, h);
        if (label.isNotEmpty) return label;
      }
    }
    final pi = ffiModel?.pi;
    if (pi != null && pi.displays.isNotEmpty) {
      final idx = pi.currentDisplay;
      if (idx >= 0 && idx < pi.displays.length) {
        final d = pi.displays[idx];
        return _formatResolutionLabel(d.width, d.height);
      }
      if (pi.displays.length == 1) {
        final d = pi.displays.first;
        return _formatResolutionLabel(d.width, d.height);
      }
    }
    return '';
  }

  String _shortCodec(String? rawCodec) {
    if (rawCodec == null || rawCodec.trim().isEmpty) return '';
    final c = rawCodec.trim();
    final upper = c.toUpperCase();
    if (upper.startsWith('H.264') || upper.startsWith('H264')) return 'H264';
    if (upper.startsWith('H.265') ||
        upper.startsWith('H265') ||
        upper.startsWith('HEVC')) {
      return 'H265';
    }
    if (upper.startsWith('AV1')) return 'AV1';
    if (upper.startsWith('VP9')) return 'VP9';
    if (upper.startsWith('VP8')) return 'VP8';
    return c.split(' ').first;
  }

  Color _delayColor(int? delayMs) {
    if (delayMs == null) return const Color(0xFFE2E8F0);
    if (delayMs <= 50) return const Color(0xFF34D399);
    if (delayMs <= 150) return const Color(0xFFFBBF24);
    return const Color(0xFFF87171);
  }

  Color _frameColor(double? ms) {
    if (ms == null) return const Color(0xFFE2E8F0);
    if (ms >= 66.0) return const Color(0xFFF87171);
    if (ms >= 33.0) return const Color(0xFFFBBF24);
    return const Color(0xFFE2E8F0);
  }

  Color _lossColor(double? pct) {
    if (pct == null) return const Color(0xFFE2E8F0);
    if (pct >= 5.0) return const Color(0xFFF87171);
    if (pct >= 1.0) return const Color(0xFFFBBF24);
    return const Color(0xFFE2E8F0);
  }

  Widget _line(String text, {Color? color}) {
    return Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        color: color ?? const Color(0xFFE2E8F0),
        fontSize: 11,
        height: 1.38,
        fontWeight: FontWeight.w500,
        fontFamily: 'Consolas',
        fontFamilyFallback: const [
          'SF Mono',
          'Menlo',
          'Monaco',
          'Ubuntu Mono',
          'monospace',
        ],
        fontFeatures: const [ui.FontFeature.tabularFigures()],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final model = widget.qualityMonitorModel;
    if (!model.show) {
      return const SizedBox.shrink();
    }
    final data = model.data;
    final ffiModel = model.parent.target?.ffiModel;
    final elapsed = _formatDuration(DateTime.now().difference(_startedAt));
    final transportLabel = _formatTransport(ffiModel);

    final rawFps = data.fps?.trim() ?? '';
    final fpsText = rawFps.isNotEmpty ? '$rawFps fps' : '- fps';
    final bitrateText = _formatBitrate(data.speed);
    final rawDelay = data.delay?.trim();
    final delayMs = rawDelay != null ? int.tryParse(rawDelay) : null;
    final delayText = delayMs != null ? '$delayMs ms' : '- ms';

    final frameMsVal =
        data.frameMs != null ? double.tryParse(data.frameMs!.trim()) : null;
    final String? frameText;
    if (frameMsVal != null && frameMsVal > 0) {
      frameText = frameMsVal < 1.0
          ? '<1 ms frm.'
          : '${frameMsVal.round()} ms frm.';
    } else {
      frameText = null;
    }

    final lossVal =
        data.lossRate != null ? double.tryParse(data.lossRate!.trim()) : null;
    final lossText =
        lossVal != null ? '${lossVal.toStringAsFixed(1)}% loss' : null;

    final resLabel = _resolveResolution(data, ffiModel);
    final codecLabel = _shortCodec(data.codecFormat);
    final specParts = <String>[
      if (resLabel.isNotEmpty) resLabel,
      if (codecLabel.isNotEmpty) codecLabel,
    ];

    return Container(
      constraints: const BoxConstraints(minWidth: 112, maxWidth: 172),
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0xC20D1117),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: Colors.white.withOpacity(0.10),
          width: 0.75,
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _line(elapsed, color: const Color(0xFFF8FAFC)),
          if (transportLabel.isNotEmpty)
            _line(transportLabel, color: const Color(0xFFCBD5E1)),
          _line(fpsText),
          _line(bitrateText),
          _line(delayText, color: _delayColor(delayMs)),
          if (frameText != null)
            _line(frameText, color: _frameColor(frameMsVal)),
          if (lossText != null) _line(lossText, color: _lossColor(lossVal)),
          if (specParts.isNotEmpty)
            _line(specParts.join(' · '), color: const Color(0xFFCBD5E1)),
        ],
      ),
    );
  }
}

class BlockableOverlayState extends OverlayKeyState {
  final _middleBlocked = false.obs;

  VoidCallback? onMiddleBlockedClick; // to-do use listener

  RxBool get middleBlocked => _middleBlocked;

  void addMiddleBlockedListener(void Function(bool) cb) {
    _middleBlocked.listen(cb);
  }

  void setMiddleBlocked(bool blocked) {
    if (blocked != _middleBlocked.value) {
      _middleBlocked.value = blocked;
    }
  }

  void applyFfi(FFI ffi) {
    ffi.dialogManager.setOverlayState(this);
    ffi.chatModel.setOverlayState(this);
    // make remote page penetrable automatically, effective for chat over remote
    onMiddleBlockedClick = () {
      setMiddleBlocked(false);
    };
  }
}

class BlockableOverlay extends StatelessWidget {
  final Widget underlying;
  final List<OverlayEntry>? upperLayer;

  final BlockableOverlayState state;

  BlockableOverlay(
      {required this.underlying, required this.state, this.upperLayer});

  @override
  Widget build(BuildContext context) {
    final initialEntries = [
      OverlayEntry(builder: (_) => underlying),

      /// middle layer
      OverlayEntry(
          builder: (context) => Obx(() => Listener(
              onPointerDown: (_) {
                state.onMiddleBlockedClick?.call();
              },
              child: Container(
                  color:
                      state.middleBlocked.value ? Colors.transparent : null)))),
    ];

    if (upperLayer != null) {
      initialEntries.addAll(upperLayer!);
    }

    /// set key
    return Overlay(key: state.key, initialEntries: initialEntries);
  }
}
