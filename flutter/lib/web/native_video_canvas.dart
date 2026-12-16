import 'dart:html' as html;
import 'dart:js' as js;
import 'dart:ui_web' as ui_web;

import 'package:flutter/widgets.dart';

const String _kNativeVideoViewType = 'rustdesk-native-video-host';
bool _registered = false;
html.DivElement? _sharedHostElement;
int _activeCanvasCount = 0;

void _ensureFactoryRegistered() {
  if (_registered) return;
  _registered = true;
  ui_web.platformViewRegistry.registerViewFactory(
    _kNativeVideoViewType,
    (int viewId) {
      final host = _sharedHostElement ??
          (html.DivElement()
            ..id = _kNativeVideoViewType
            ..style.position = 'relative'
            ..style.width = '100%'
            ..style.height = '100%'
            ..style.display = 'block'
            ..style.pointerEvents = 'none'
            ..style.overflow = 'hidden'
            ..style.background = 'transparent');
      _sharedHostElement = host;
      try {
        if (js.context.hasProperty('mountNativeVideoHost')) {
          js.context.callMethod('mountNativeVideoHost', [host]);
        }
      } catch (_) {}
      return host;
    },
  );
}

class WebNativeVideoCanvas extends StatefulWidget {
  const WebNativeVideoCanvas({Key? key}) : super(key: key);

  @override
  State<WebNativeVideoCanvas> createState() => _WebNativeVideoCanvasState();
}

class _WebNativeVideoCanvasState extends State<WebNativeVideoCanvas> {
  @override
  void initState() {
    super.initState();
    _activeCanvasCount += 1;
    _ensureFactoryRegistered();
    try {
      if (_sharedHostElement != null &&
          js.context.hasProperty('mountNativeVideoHost')) {
        js.context.callMethod('mountNativeVideoHost', [_sharedHostElement]);
      } else if (js.context.hasProperty('setNativeCanvasActive')) {
        js.context.callMethod('setNativeCanvasActive', [true]);
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _activeCanvasCount -= 1;
    if (_activeCanvasCount <= 0) {
      _activeCanvasCount = 0;
      try {
        if (js.context.hasProperty('setNativeCanvasActive')) {
          js.context.callMethod('setNativeCanvasActive', [false]);
        }
      } catch (_) {}
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return const IgnorePointer(
      child: HtmlElementView(viewType: _kNativeVideoViewType),
    );
  }
}
