import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:screen_retriever/screen_retriever.dart'
    show DisplayManager, RectangleToRect;
import 'package:window_manager/window_manager.dart'
    show
        ListenerId,
        SizeToNative,
        TitleBarStyle,
        WindowEvent,
        WindowManager,
        WindowMaximizedEvent,
        WindowRestoredEvent;

import 'brand_mark.dart';
import 'theme.dart';

/// True for the desktop targets where the native caption is replaced by the
/// app's own chrome. Android/iOS keep their platform window.
bool get isDesktopWindow =>
    Platform.isWindows || Platform.isLinux || Platform.isMacOS;

/// Removes the native caption before the first frame. The shell below draws the
/// replacement; window_manager still owns move/resize/minimize/maximize/close.
Future<void> initWindowChrome() async {
  if (!isDesktopWindow) return;
  final window = WindowManager.instance.getCurrent();
  if (window == null) return;
  window.titleBarStyle = TitleBarStyle.hidden;
  window.isWindowControlButtonsVisible = false;
  final display = DisplayManager.instance.getPrimary();
  final available = display?.workArea.toRect().size ?? const Size(1280, 800);
  final width = math.min(1120.0, math.max(680.0, available.width * 0.86));
  final height = math.min(760.0, math.max(440.0, available.height * 0.86));
  window.setSize(Size(width, height).toNative(), false);
  window.center();
}

/// Desktop-only custom app bar. The 38px strip carries the brand tile and the
/// window buttons; the routed app sits underneath it unchanged.
class WindowChromeShell extends StatefulWidget {
  const WindowChromeShell({super.key, required this.child});

  final Widget child;

  @override
  State<WindowChromeShell> createState() => _WindowChromeShellState();
}

class _WindowChromeShellState extends State<WindowChromeShell> {
  bool _maximized = false;
  late final ListenerId _listenerId;

  @override
  void initState() {
    super.initState();
    if (!isDesktopWindow) return;
    _listenerId = WindowManager.instance.addListener(_onWindowEvent);
    unawaited(_readMaximized());
  }

  @override
  void dispose() {
    if (isDesktopWindow) WindowManager.instance.removeListener(_listenerId);
    super.dispose();
  }

  void _onWindowEvent(WindowEvent event) {
    if (event is WindowMaximizedEvent) {
      if (mounted) setState(() => _maximized = true);
    } else if (event is WindowRestoredEvent) {
      unawaited(_readMaximized());
    }
  }

  Future<void> _readMaximized() async {
    final maximized = WindowManager.instance.getCurrent()?.isMaximized ?? false;
    if (mounted) setState(() => _maximized = maximized);
  }

  @override
  Widget build(BuildContext context) {
    if (!isDesktopWindow) return widget.child;
    return Column(
      children: [
        _ChromeBar(maximized: _maximized),
        Expanded(child: ClipRect(child: widget.child)),
      ],
    );
  }
}

class _ChromeBar extends StatelessWidget {
  const _ChromeBar({required this.maximized});

  final bool maximized;

  Future<void> _toggleMaximize() async {
    final window = WindowManager.instance.getCurrent();
    if (window == null || window.isFullScreen) return;
    if (window.isMaximized) {
      window.unmaximize();
    } else {
      window.maximize();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      color: surface,
      child: Container(
        height: 38,
        decoration: const BoxDecoration(
          border: Border(bottom: BorderSide(color: line)),
        ),
        child: Row(
          children: [
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onPanStart: (_) =>
                    WindowManager.instance.getCurrent()?.startDragging(),
                onDoubleTap: () => unawaited(_toggleMaximize()),
                child: Padding(
                  padding: const EdgeInsets.only(left: 10),
                  child: Row(
                    children: [
                      const BrandMark(size: 26, padding: 3.5, radius: 7.5),
                      const SizedBox(width: 8),
                      const Text(
                        'qr_race',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: muted,
                          letterSpacing: 0.3,
                        ),
                      ),
                      const Spacer(),
                    ],
                  ),
                ),
              ),
            ),
            _ChromeButton(
              icon: Icons.remove,
              onTap: () => WindowManager.instance.getCurrent()?.minimize(),
            ),
            _ChromeButton(
              icon: maximized ? Icons.filter_none : Icons.crop_square,
              onTap: () => unawaited(_toggleMaximize()),
            ),
            _ChromeButton(
              icon: Icons.close,
              onTap: () => WindowManager.instance.getCurrent()?.close(),
              hoverBackground: const Color(0xD9FF0000),
            ),
          ],
        ),
      ),
    );
  }
}

class _ChromeButton extends StatefulWidget {
  const _ChromeButton({
    required this.icon,
    required this.onTap,
    this.hoverBackground,
  });

  final IconData icon;
  final VoidCallback onTap;
  final Color? hoverBackground;

  @override
  State<_ChromeButton> createState() => _ChromeButtonState();
}

class _ChromeButtonState extends State<_ChromeButton> {
  bool _hovered = false;
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final background = _pressed
        ? Colors.white.withValues(alpha: 0.15)
        : _hovered
        ? (widget.hoverBackground ?? Colors.white.withValues(alpha: 0.10))
        : Colors.transparent;

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        onTapDown: (_) => setState(() => _pressed = true),
        onTapUp: (_) => setState(() => _pressed = false),
        onTapCancel: () => setState(() => _pressed = false),
        onTap: widget.onTap,
        child: Container(
          width: 46,
          height: 38,
          color: background,
          alignment: Alignment.center,
          child: Icon(widget.icon, color: Colors.white70, size: 16),
        ),
      ),
    );
  }
}
