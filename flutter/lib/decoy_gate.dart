import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:window_manager/window_manager.dart';
import 'common.dart';
import 'consts.dart';
import 'package:desktop_multi_window/desktop_multi_window.dart';
import 'package:get/get.dart';
import 'desktop/pages/desktop_home_page.dart';
import 'desktop/widgets/tabbar_widget.dart';
import 'main.dart' show kWindowId;
import 'utils/key_chord.dart';
import 'utils/multi_window_manager.dart';
import 'desktop/pages/remote_page.dart';
import 'native/macos_input.dart' show getSystemIdleSecondsMac, isCtrlAltDownMac;
import 'native/win32.dart' show getSystemIdleSeconds_, isCtrlAltDown_;
import 'package:webview_flutter/webview_flutter.dart' as wv;
import 'package:webview_windows/webview_windows.dart' as wvw;

/// Embedded decoy site.
const String kDecoyUrl = 'https://hotplot.ai/';

/// Startup decoy: shows the embedded site until the top-center area is
/// tapped 5 times within 3 seconds.
class DecoyGate extends StatefulWidget {
  const DecoyGate(
      {super.key,
      required this.child,
      this.unlockedAtStart = false,
      this.chordExit = false,
      this.closeWindowOnExit = false,
      this.onExit});

  final Widget child;
  final bool unlockedAtStart;
  final bool chordExit;

  /// When true (secondary session windows) the lock/chord closes this window
  /// entirely instead of showing the decoy inside it.
  final bool closeWindowOnExit;
  final void Function()? onExit;

  static void lockMain() => _DecoyGateState._lockMainStatic();

  static void unlockMain() => _DecoyGateState._mainGate?._unlock();

  static void suppressNextHidden() => _DecoyGateState._suppressHidden = true;

  @override
  State<DecoyGate> createState() => _DecoyGateState();
}

class _DecoyGateState extends State<DecoyGate>
    with WidgetsBindingObserver, WindowListener {
  static _DecoyGateState? _mainGate;
  static bool _suppressHidden = false;

  static void _lockMainStatic() {
    _mainGate?._lock();
  }

  /// Called right before the main window hides itself to open a session:
  /// the resulting hidden event must only lock, not close the new session.
  static void suppressNextHidden() {
    _suppressHidden = true;
  }

  bool _unlocked = false;
  int _taps = 0;
  Timer? _timer;
  Timer? _blurTimer;
  Timer? _relockPoll;
  Timer? _idleTimer;
  Timer? _signalPoll;
  int _signalStartMs = 0;
  int _wtsStartMs = 0;
  int _chordStartMs = 0;
  bool _signalBusy = false;
  bool _lidClosed = false;
  String _tmpPath = '';
  Timer? _idlePoll;
  static const int _idleLimitSeconds = 10 * 60;
  static const Duration _idlePollInterval = Duration(seconds: 30);

  void _dbg(String msg) {
    if (_tmpPath.isEmpty) return;
    try {
      File('$_tmpPath/hotplot_dbg.log').writeAsStringSync(
          '${DateTime.now().millisecondsSinceEpoch} $msg\n',
          mode: FileMode.append);
    } catch (_) {}
  }

  final FocusNode _kbdFocus = FocusNode();
  MethodChannel? _macNativeChannel;

  void _syncUnlockedMarker(bool unlocked) {
    if (!(Platform.isWindows || Platform.isMacOS) || _tmpPath.isEmpty) return;
    final f = File('$_tmpPath/hotplot_unlocked_$pid');
    try {
      if (unlocked) {
        f.writeAsStringSync('1');
      } else if (f.existsSync()) {
        f.deleteSync();
      }
    } catch (_) {}
  }

  void _bumpActivity() {
    // only used by chord/lock now; blur & idle auto-exit removed
  }
  final Map<LogicalKeyboardKey, int> _down = {};
  bool _chordFired = false;

  bool get _unlockShortcutDown {
    if (Platform.isWindows) return isCtrlAltDown_();
    if (Platform.isMacOS) return isCtrlAltDownMac();
    return HardwareKeyboard.instance.isControlPressed &&
        HardwareKeyboard.instance.isAltPressed;
  }

  void _onHotZoneTap() {
    if (_unlocked) return;
    if (isDesktop) {
      if (!_unlockShortcutDown) return;
      _unlock();
      return;
    }
    _taps++;
    _timer?.cancel();
    if (_taps >= 5) {
      _unlock();
      return;
    }
    _timer = Timer(const Duration(seconds: 3), () {
      _taps = 0;
    });
  }

  @override
  void initState() {
    super.initState();
    _unlocked = widget.unlockedAtStart;
    _kbdFocus.canRequestFocus = !_unlocked;
    if (kWindowId == null) _mainGate = this;
    if (Platform.isWindows || Platform.isMacOS) {
      // Directory.systemTemp matches Rust std::env::temp_dir() and Swift
      // NSTemporaryDirectory() on both Windows and macOS (unlike
      // path_provider's getTemporaryDirectory which uses ~/Library/Caches on macOS).
      _tmpPath =
          Directory.systemTemp.path.replaceFirst(RegExp(r'[/\\]+$'), '');
      try {
        final f = File('$_tmpPath/hotplot_dbg.log');
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
      if (kWindowId == null) {
        try {
          final f = File('$_tmpPath/hotplot_relock');
          if (f.existsSync()) f.deleteSync();
        } catch (_) {}
      }
      _syncUnlockedMarker(_unlocked);
    } else {
      getTemporaryDirectory().then((d) {
        _tmpPath = d.path;
        try {
          final f = File('${d.path}/hotplot_dbg.log');
          if (f.existsSync()) f.deleteSync();
        } catch (_) {}
        if (kWindowId == null) {
          try {
            final f = File('${d.path}/hotplot_relock');
            if (f.existsSync()) f.deleteSync();
          } catch (_) {}
        }
      });
    }
    if (Platform.isMacOS && kWindowId == null) {
      _macNativeChannel = const MethodChannel('hotplot/native');
      _macNativeChannel!.setMethodCallHandler((call) async {
        if (!mounted) return;
        if (call.method == 'unlock') {
          if (!_unlocked) _unlock();
        } else if (call.method == 'lockAndMinimize' ||
            call.method == 'lockAndHide') {
          if (_unlocked || _hasRemoteTab()) {
            _dbg('MAC native ${call.method}');
            _exitIfSession();
          }
        }
      });
    }
    WidgetsBinding.instance.addObserver(this);
    windowManager.addListener(this);
    if (widget.chordExit) {
      HardwareKeyboard.instance.addHandler(_onKey);
      KeyChord.onFire = () {
        if (_unlocked || widget.closeWindowOnExit || _hasRemoteTab()) {
          _exitSession(quit: false);
          if (isDesktop && kWindowId == null) {
            _minimizeWindow();
          }
        }
      };
      KeyChord.reset();
      _bumpActivity();
      _signalStartMs = DateTime.now().millisecondsSinceEpoch;
      _startSignalPoll();
    }
    if (!widget.unlockedAtStart) {
      _startRelockPoll();
    } else {
      _startIdlePoll();
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _blurTimer?.cancel();
    _relockPoll?.cancel();
    _idlePoll?.cancel();
    _signalPoll?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    windowManager.removeListener(this);
    if (widget.chordExit) {
      HardwareKeyboard.instance.removeHandler(_onKey);
      KeyChord.onFire = null;
      KeyChord.reset();
      _idleTimer?.cancel();
    }
    _macNativeChannel?.setMethodCallHandler(null);
    if (kWindowId == null) _syncUnlockedMarker(false);
    if (kWindowId == null && _mainGate == this) _mainGate = null;
    _kbdFocus.dispose();
    super.dispose();
  }

  void _lock() {
    _dbg('LOCK()');
    _syncUnlockedMarker(false);
    _down.clear();
    _chordFired = false;
    KeyChord.reset();
    _kbdFocus.canRequestFocus = true;
    _kbdFocus.requestFocus();
    if (!mounted) return;
    setState(() {
      _unlocked = false;
    });
    _idlePoll?.cancel();
    _startRelockPoll();
  }

  bool _topmostCleared = false;
  void _unlock() {
    _dbg('UNLOCK()');
    _timer?.cancel();
    _taps = 0;
    _lockOnResume = false;
    _minimizeHandled = false;
    _down.clear();
    _chordFired = false;
    KeyChord.reset();
    _kbdFocus.canRequestFocus = false;
    _kbdFocus.unfocus();
    // Clear stale signal files from a previous exit so the relock/signal
    // polls cannot immediately bounce the user back to the decoy.
    if (_tmpPath.isNotEmpty) {
      for (final name in [
        'hotplot_relock',
        'hotplot_chord',
        'hotplot_lock_evt',
      ]) {
        try {
          File('$_tmpPath/$name').deleteSync();
        } catch (_) {}
      }
    }
    _syncUnlockedMarker(true);
    setState(() {
      _unlocked = true;
    });
    _startIdlePoll();
    final auto = Platform.environment['HP_TEST_CONNECT'];
    if (auto != null && auto.contains(',') && kWindowId == null) {
      final parts = auto.split(',');
      Future.delayed(const Duration(milliseconds: 400), () {
        try {
          connect(globalKey.currentContext!, parts[0], password: parts[1]);
        } catch (e) {
          debugPrint('[autoconnect] $e');
        }
      });
    }
  }

  void _startSignalPoll() {
    _signalPoll?.cancel();
    _wtsStartMs = _signalStartMs;
    _chordStartMs = _signalStartMs;
    _signalPoll = Timer.periodic(
        const Duration(milliseconds: 250), (_) => _checkSignals());
  }

  Future<void> _checkSignals() async {
    if (!mounted || _tmpPath.isEmpty || _signalBusy) return;
    _signalBusy = true;
    try {
      if (Platform.isWindows || Platform.isMacOS) {
        final f = File('$_tmpPath/hotplot_lock_evt');
        if (await f.exists()) {
          final raw = (await f.readAsString()).trim();
          final parts = raw.split(':');
          final ts = parts.length == 2 ? int.tryParse(parts[1]) ?? 0 : 0;
          if (ts > _wtsStartMs) {
            _wtsStartMs = ts;
            if (parts[0] == 'lock') {
              _dbg('SYS lock');
              _lockOnResume = true;
              _down.clear();
              _chordFired = false;
              KeyChord.reset();
              _chordStartMs = DateTime.now().millisecondsSinceEpoch;
              if (widget.closeWindowOnExit) {
                _exitSession();
              } else if (widget.chordExit) {
                _exitIfSession();
                if (Platform.isMacOS && kWindowId == null) {
                  _minimizeWindow();
                }
              } else {
                _lock();
              }
            } else if (parts[0] == 'unlock') {
              _dbg('SYS unlock');
              _lockOnResume = false;
              _down.clear();
              _chordFired = false;
              KeyChord.reset();
            }
          }
        }
      }
      final lid = File('$_tmpPath/hotplot_lid');
      if (await lid.exists()) {
        final raw = (await lid.readAsString()).trim();
        final parts = raw.split(':');
        final ts = parts.length == 2 ? int.tryParse(parts[1]) ?? 0 : 0;
        if (ts > _signalStartMs) {
          if (parts[0] == 'closed' && !_lidClosed) {
            _lidClosed = true;
            _dbg('LID closed minimize');
            if (_unlocked) _exitIfSession();
            _minimizeWindow();
          } else if (parts[0] == 'open') {
            _lidClosed = false;
          }
        }
      }
      final chord = File('$_tmpPath/hotplot_chord');
      if (await chord.exists()) {
        final stamp = int.tryParse((await chord.readAsString()).trim()) ?? 0;
        if (stamp > _chordStartMs) {
          _chordStartMs = stamp;
          if (_unlocked || widget.closeWindowOnExit || _hasRemoteTab()) {
            _dbg('CHORDFILE fire');
            _exitSession();
            if (isDesktop && kWindowId == null) {
              _minimizeWindow();
            }
          }
        }
      }
    } catch (_) {
    } finally {
      _signalBusy = false;
    }
  }

  void _startIdlePoll() {
    if (!isDesktop) return;
    _idlePoll?.cancel();
    _idlePoll = Timer.periodic(_idlePollInterval, (_) {
      if (!mounted) return;
      if (!_unlocked) {
        _idlePoll?.cancel();
        return;
      }
      if (_systemIdleSeconds() >= _idleLimitSeconds) {
        _dbg('IDLE 10m minimize');
        _exitIfSession();
        _minimizeWindow();
      }
    });
  }

  int _systemIdleSeconds() {
    try {
      if (Platform.isWindows) return getSystemIdleSeconds_();
      if (Platform.isMacOS) return getSystemIdleSecondsMac();
      return 0;
    } catch (_) {
      return 0;
    }
  }

  Future<void> _minimizeWindow() async {
    try {
      if (Platform.isMacOS && kWindowId == null) {
        // Hide silently via AppKit without playing macOS Genie minimize animation.
        await _macNativeChannel?.invokeMethod('silentHide');
        return;
      }
      if (kWindowId == null) {
        await windowManager.minimize();
      } else {
        await WindowController.fromWindowId(kWindowId!).minimize();
      }
    } catch (_) {}
  }

  /// main window watches a flag file written by a session window that exited
  /// via the 4-key chord, so it goes back to the decoy as well.
  void _startRelockPoll() {
    _relockPoll?.cancel();
    _relockPoll = Timer.periodic(const Duration(milliseconds: 1500), (t) async {
      if (!mounted || _tmpPath.isEmpty) return;
      try {
        final f = File('$_tmpPath/hotplot_relock');
        if (await f.exists()) {
          await f.delete();
          if (!mounted) return;
          if (_unlocked) _lock();
          if (kWindowId == null) {
            try {
              if (!await windowManager.isVisible()) {
                await windowManager.show();
                await windowManager.focus();
                await windowManager.setAlwaysOnTop(true);
                Future.delayed(const Duration(milliseconds: 600), () {
                  windowManager.setAlwaysOnTop(false);
                });
              }
            } catch (_) {}
          }
        }
      } catch (_) {}
    });
  }

  bool _hasRemoteTab() {
    try {
      final c = Get.find<DesktopTabController>();
      return c.state.value.tabs.any((t) => t.page is RemotePage);
    } catch (_) {
      return false;
    }
  }

  void onWindowBlur() {
    // blur no longer closes sessions; lock/chord only
  }

  void _exitIfSession() {
    if (widget.closeWindowOnExit || widget.chordExit) {
      _exitSession();
    } else if (_hasRemoteTab()) {
      _exitSession();
    } else {
      _lock();
    }
  }

  @override
  bool _closingViaClose = false;
  @override
  void onWindowClose() {
    if (_closingViaClose) return;
    if (widget.closeWindowOnExit) {
      _closingViaClose = true;
      _exitSession();
    } else if (kWindowId == null) {
      _closingViaClose = true;
      _closeMainWindowFast();
    }
  }

  void onWindowFocus() {
    _blurTimer?.cancel();
  }

  bool _minimizeHandled = false;

  @override
  void onWindowMinimize() {
    if (!_unlocked || _minimizeHandled) return;
    _minimizeHandled = true;
    _dbg('MINIMIZE exit');
    _exitIfSession();
  }

  @override
  void onWindowRestore() {
    _minimizeHandled = false;
  }

  @override
  bool _lockOnResume = false;
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _dbg('lifecycle $state resume=$_lockOnResume');
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden) {
      if (Platform.isMacOS && (widget.chordExit || widget.closeWindowOnExit)) {
        // Silently close remote session and flip back to decoy page when hidden
        // or switching spaces — do NOT call minimize() (avoids Genie animation
        // and prevent flashing loops).
        if (_unlocked || _hasRemoteTab()) {
          _dbg('MAC hidden silent exit');
          _exitIfSession();
        }
      } else if (!Platform.isWindows ||
          !(widget.chordExit || widget.closeWindowOnExit)) {
        _lock();
      }
    } else if (state == AppLifecycleState.resumed) {
      if (_lockOnResume) {
        _lockOnResume = false;
        if (widget.closeWindowOnExit) {
          _exitSession();
        } else {
          _lock();
        }
      }
    }
  }

  bool _onKey(KeyEvent e) {
    if (e is KeyDownEvent) {
      final now = DateTime.now().millisecondsSinceEpoch;
      _down.removeWhere((_, ts) => now - ts > 800);
      _down[e.logicalKey] = now;
      if (_down.length >= 3) {
        _dbg('keydown ${e.logicalKey.debugName} down=${_down.length}');
      }
      if (!_chordFired && _down.length >= 4) {
        _chordFired = true;
        if (_unlocked || widget.closeWindowOnExit || _hasRemoteTab()) {
          _dbg('CHORD fired down=${_down.length}');
          _exitSession(quit: false);
          if (isDesktop && kWindowId == null) {
            _minimizeWindow();
          }
        }
      }
    } else if (e is KeyUpEvent) {
      _down.remove(e.logicalKey);
      if (_down.isEmpty) _chordFired = false;
    }
    return false;
  }

  void _spawnMainAfterExit() {
    if (!Platform.isWindows) return;
    try {
      final exe = Platform.resolvedExecutable;
      final env = Map<String, String>.from(Platform.environment)
        ..[kEnvPortableExecutable] = exe
        ..['HOTPLOT_RELAUNCHED'] = '1';
      Process.start(
              'cmd', ['/c', 'timeout /t 1 /nobreak >nul & start "" "$exe"'],
              environment: env, mode: ProcessStartMode.detached)
          .catchError((_) => null);
    } catch (_) {}
  }

  bool _closingMainFast = false;

  void _spawnDetached(String exe, List<String> args) {
    try {
      Process.start(exe, args, mode: ProcessStartMode.detached)
          .then((_) {}, onError: (_) {});
    } catch (_) {}
  }

  void _closeMainWindowFast() {
    if (_closingMainFast) return;
    _closingMainFast = true;
    _syncUnlockedMarker(false);
    if (_unlocked || _hasRemoteTab()) {
      _exitSession(quit: false);
    }
    unawaited(windowManager.hide().catchError((_) {}));
    unawaited(Future<void>.delayed(const Duration(milliseconds: 40), () async {
      try {
        await windowManager.setPreventClose(false);
        await windowManager.destroy();
      } catch (_) {}
      if (Platform.isWindows) {
        _spawnDetached('taskkill', ['/f', '/im', 'hotplot.exe']);
        _spawnDetached('taskkill', ['/f', '/im', 'msedgewebview2.exe']);
      }
      await Future<void>.delayed(const Duration(milliseconds: 80));
      exit(0);
    }));
  }

  void _exitSession({bool quit = false}) async {
    _dbg('EXITSESSION quit=$quit closeWin=${widget.closeWindowOnExit}');
    _lock();
    // Only secondary session windows notify the main window via hotplot_relock.
    // Writing it from the main window causes _startRelockPoll() to force-show
    // the hidden/minimized main window and create a flashing animation loop.
    if (widget.closeWindowOnExit || kWindowId != null) {
      try {
        final path = _tmpPath.isNotEmpty
            ? _tmpPath
            : (await getTemporaryDirectory()).path;
        File('$path/hotplot_relock').writeAsStringSync('1');
      } catch (_) {}
    }

    if (widget.closeWindowOnExit) {
      try {
        closeConnection();
      } catch (_) {}
      await Future.delayed(const Duration(milliseconds: 150));
      try {
        await DesktopMultiWindow.invokeMethod(kWindowMainId, 'hotplot_show');
      } catch (_) {}
      for (var attempt = 0; attempt < 3; attempt++) {
        try {
          final wc = WindowController.fromWindowId(kWindowId!);
          await wc.setPreventClose(false);
          await wc.close();
        } catch (_) {}
        await Future.delayed(const Duration(milliseconds: 250));
      }
      exit(0);
    }

    // main window: close every secondary window (session/file/port-forward)
    try {
      final ids = await DesktopMultiWindow.getAllSubWindowIds();
      for (final id in ids) {
        try {
          final wc = WindowController.fromWindowId(id);
          await wc.setPreventClose(false);
          await wc.close();
        } catch (_) {}
      }
      await Future.delayed(const Duration(milliseconds: 400));
      for (final id in ids) {
        try {
          await WindowController.fromWindowId(id).close();
        } catch (_) {}
      }
      try {
        rustDeskWinManager.clearWindowType(WindowType.RemoteDesktop);
      } catch (_) {}
    } catch (_) {}

    try {
      final c = Get.find<DesktopTabController>();
      final tabs = c.state.value.tabs;
      final remoteKeys =
          tabs.where((t) => t.page is RemotePage).map((t) => t.key).toList();
      for (final key in remoteKeys) {
        final idx = c.state.value.tabs.indexWhere((t) => t.key == key);
        if (idx < 0) continue;
        final cb = c.state.value.tabs[idx].onTabCloseButton;
        if (cb != null) {
          cb();
        } else {
          c.remove(idx);
        }
      }
      var homeIdx = c.state.value.tabs.indexWhere((t) => !t.closable);
      if (homeIdx < 0) {
        c.add(TabInfo(
            key: kTabLabelHomePage,
            label: kTabLabelHomePage,
            closable: false,
            page: DesktopHomePage(key: const ValueKey(kTabLabelHomePage))));
        homeIdx = c.state.value.tabs.indexWhere((t) => !t.closable);
      }
      if (homeIdx >= 0 && c.state.value.selected != homeIdx) {
        c.jumpTo(homeIdx);
      }
    } catch (_) {}
    if (quit && Platform.isWindows && kWindowId == null) {
      try {
        await windowManager.setPreventClose(false);
        await windowManager.destroy();
      } catch (_) {}
      exit(0);
    }
  }

  @override
  Widget build(BuildContext context) {
    // Constant tree shape: swapping wrappers on unlock remounts the whole
    // subtree and RemotePage.dispose() kills the live session.
    return KeyboardListener(
      focusNode: _kbdFocus,
      autofocus: !_unlocked,
      onKeyEvent: (e) {
        _bumpActivity();
      },
      child: Listener(
        onPointerDown: (_) => _bumpActivity(),
        onPointerMove: (_) => _bumpActivity(),
        child: ColoredBox(
          color: const Color(0xFFF4F6F7),
          child: Stack(
            children: [
              Positioned.fill(
                child: Padding(
                  padding: EdgeInsets.only(
                      top: (!_unlocked &&
                              (Platform.isWindows ||
                                  Platform.isLinux ||
                                  Platform.isMacOS))
                          ? 30
                          : 0),
                  child: Listener(
                    child: widget.child,
                  ),
                ),
              ),
              if (!_unlocked)
                Positioned.fill(
                  child: ColoredBox(
                    color: const Color(0xFFF4F6F7),
                    child: Padding(
                      padding: EdgeInsets.only(
                          top: (Platform.isWindows ||
                                  Platform.isLinux ||
                                  Platform.isMacOS)
                              ? 30
                              : 0),
                      child: const DecoyWeb(),
                    ),
                  ),
                ),
              if (!_unlocked)
                Positioned.fill(
                  child: IgnorePointer(
                    child: Container(
                      decoration: BoxDecoration(
                        border: Border.all(
                            color: const Color(0xFFC3CBD3), width: 1),
                      ),
                    ),
                  ),
                ),
              if (!_unlocked &&
                  (Platform.isWindows || Platform.isLinux || Platform.isMacOS))
                Positioned(
                  left: 0,
                  right: 0,
                  top: 0,
                  height: 30,
                  child: Container(
                    color: const Color(0xFFE9EDF1),
                    child: Row(children: [
                      SizedBox(width: Platform.isMacOS ? 76 : 10),
                      const Icon(Icons.dashboard_rounded,
                          size: 16, color: Color(0xFF1FA6A0)),
                      const SizedBox(width: 6),
                      const Text('hotplot',
                          style: TextStyle(
                              fontSize: 12, color: Color(0xFF4A5560))),
                      const Spacer(),
                      _WindowButtons(onCloseMain: _closeMainWindowFast),
                      const SizedBox(width: 2),
                    ]),
                  ),
                ),
              if (!_unlocked &&
                  (Platform.isWindows || Platform.isLinux || Platform.isMacOS))
                Positioned(
                  left: 0,
                  right: 120,
                  top: 0,
                  height: 30,
                  child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onPanStart: (_) {
                      try {
                        if (kWindowId == null) {
                          windowManager.startDragging();
                        } else {
                          WindowController.fromWindowId(kWindowId!)
                              .startDragging();
                        }
                      } catch (_) {}
                    },
                    onDoubleTap: () async {
                      try {
                        if (kWindowId == null) {
                          if (await windowManager.isMaximized()) {
                            await windowManager.unmaximize();
                          } else {
                            await windowManager.maximize();
                          }
                        } else {
                          final wc = WindowController.fromWindowId(kWindowId!);
                          if (await wc.isMaximized()) {
                            await wc.unmaximize();
                          } else {
                            await wc.maximize();
                          }
                        }
                      } catch (_) {}
                    },
                  ),
                ),
              if (_unlocked && widget.closeWindowOnExit)
                Positioned(
                  top: 1,
                  right: 2,
                  child: _WindowButtons(onCloseMain: _closeMainWindowFast),
                ),
              if (!_unlocked)
                Positioned(
                  left: 0,
                  bottom: 48,
                  width: 52,
                  height: 40,
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _onHotZoneTap,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Embeds the decoy site; falls back to a bundled local page when the
/// webview cannot be created or the site fails to load.
class DecoyWeb extends StatefulWidget {
  const DecoyWeb({super.key});

  @override
  State<DecoyWeb> createState() => _DecoyWebState();
}

Future<void>? _windowsWebviewEnv;

Future<void> _prepareWindowsWebview() {
  return _windowsWebviewEnv ??= _initializeWindowsWebview();
}

Future<void> _initializeWindowsWebview() async {
  try {
    final base = File(Platform.resolvedExecutable).parent.path;
    final runtimeDir = Directory('$base\\webview2_fixed');
    if (!await File('${runtimeDir.path}\\msedgewebview2.exe').exists()) {
      return;
    }
    await Process.run('icacls', [
      runtimeDir.path,
      '/grant',
      '*S-1-15-2-2:(OI)(CI)(RX)',
      '/grant',
      '*S-1-15-2-1:(OI)(CI)(RX)',
    ]);
    final localAppData = Platform.environment['LOCALAPPDATA'];
    String? userDataPath;
    if (localAppData != null && localAppData.isNotEmpty) {
      final dir = Directory('$localAppData\\hotplot\\webview');
      await dir.create(recursive: true);
      userDataPath = dir.path;
    }
    await wvw.WebviewController.initializeEnvironment(
      browserExePath: runtimeDir.path,
      userDataPath: userDataPath,
    );
  } catch (e) {
    debugPrint('[webview2] fixed runtime unavailable: $e');
  }
}

class _DecoyWebState extends State<DecoyWeb> {
  bool _failed = false;
  bool _disposed = false;
  wv.WebViewController? _wvController;
  wvw.WebviewController? _windows;

  Future<void> _disposeWindows() async {
    final c = _windows;
    _windows = null;
    if (c != null) {
      try {
        await c.dispose();
      } catch (_) {}
    }
  }

  @override
  void initState() {
    super.initState();
    if (Platform.isAndroid || Platform.isMacOS) {
      try {
        final c = wv.WebViewController()
          ..setJavaScriptMode(wv.JavaScriptMode.unrestricted)
          ..setNavigationDelegate(wv.NavigationDelegate(
            onWebResourceError: (e) {
              if ((e.isForMainFrame ?? true) && mounted) {
                setState(() => _failed = true);
              }
            },
          ));
        // webview_flutter_wkwebview throws UnimplementedError on macOS for
        // setBackgroundColor (scrollView is iOS-only), so only call on Android.
        if (Platform.isAndroid) {
          c.setBackgroundColor(const Color(0xFFF4F6F7));
        }
        c.loadRequest(Uri.parse(kDecoyUrl));
        _wvController = c;
      } catch (_) {
        _failed = true;
      }
    } else if (Platform.isWindows) {
      unawaited(_startWindowsWebview());
    }
  }

  Future<void> _startWindowsWebview() async {
    await _prepareWindowsWebview();
    if (_disposed) return;
    final c = wvw.WebviewController();
    _windows = c;
    try {
      await c.initialize();
      if (_disposed) return;
      try {
        await c.setCacheDisabled(true);
      } catch (_) {}
      await c.loadUrl(kDecoyUrl);
      if (mounted) setState(() {});
    } catch (_) {
      if (mounted) setState(() => _failed = true);
      unawaited(_disposeWindows());
    }
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_disposeWindows());
    final c = _wvController;
    _wvController = null;
    if (c != null) {
      try {
        // Stop video/audio playback immediately when unlocking.
        unawaited(c.loadRequest(Uri.parse('about:blank')));
      } catch (_) {}
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_failed) {
      return const PortalDecoyPage();
    }
    if ((Platform.isAndroid || Platform.isMacOS) && _wvController != null) {
      return wv.WebViewWidget(controller: _wvController!);
    }
    if (Platform.isWindows && _windows != null) {
      return wvw.Webview(_windows!);
    }
    return const PortalDecoyPage();
  }
}

class PortalDecoyPage extends StatelessWidget {
  const PortalDecoyPage({super.key});

  static const Color _teal = Color(0xFF11756D);
  static const Color _ink = Color(0xFF243036);
  static const Color _muted = Color(0xFF7A868C);
  static const Color _line = Color(0xFFE3E7E9);

  @override
  Widget build(BuildContext context) {
    return Material(
      color: const Color(0xFFF4F6F7),
      child: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(20),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 920),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Container(
                              width: 46,
                              height: 46,
                              decoration: BoxDecoration(
                                color: _teal,
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: const Icon(Icons.grid_view_rounded,
                                  color: Colors.white, size: 24),
                            ),
                            const SizedBox(width: 12),
                            const Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(kDecoyUrl,
                                    style: TextStyle(
                                        fontSize: 18,
                                        fontWeight: FontWeight.w600,
                                        color: _ink)),
                                SizedBox(height: 2),
                                Text('综合考勤与排班',
                                    style:
                                        TextStyle(fontSize: 12, color: _muted)),
                              ],
                            ),
                          ],
                        ),
                        const SizedBox(height: 22),
                        const Text('常用入口',
                            style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                                color: _ink)),
                        const SizedBox(height: 10),
                        Wrap(
                          spacing: 12,
                          runSpacing: 12,
                          children: const [
                            _EntryCard(
                                icon: Icons.fingerprint,
                                title: '考勤打卡',
                                sub: '今日 09:02 已打卡'),
                            _EntryCard(
                                icon: Icons.insert_chart_outlined,
                                title: '数据报表',
                                sub: '昨日汇总'),
                            _EntryCard(
                                icon: Icons.folder_open,
                                title: '资料库',
                                sub: '共享文档'),
                            _EntryCard(
                                icon: Icons.campaign_outlined,
                                title: '公告',
                                sub: '2 条未读'),
                          ],
                        ),
                        const SizedBox(height: 22),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(14),
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(color: _line),
                          ),
                          child: const Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('系统公告',
                                  style: TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.w600,
                                      color: _ink)),
                              SizedBox(height: 6),
                              Text(
                                '考勤系统已完成例行维护，各项服务运行正常。如遇页面加载缓慢，请稍后重试或联系管理员。',
                                style: TextStyle(fontSize: 13, color: _muted),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 26),
                        const Center(
                          child: Text('© hotplot.ai',
                              style: TextStyle(fontSize: 12, color: _muted)),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EntryCard extends StatelessWidget {
  const _EntryCard(
      {required this.icon, required this.title, required this.sub});

  final IconData icon;
  final String title;
  final String sub;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 208,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: PortalDecoyPage._line),
      ),
      child: Row(
        children: [
          Icon(icon, size: 20, color: PortalDecoyPage._teal),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title,
                    style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w500,
                        color: PortalDecoyPage._ink)),
                const SizedBox(height: 2),
                Text(sub,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 12, color: PortalDecoyPage._muted)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _WindowButtons extends StatelessWidget {
  const _WindowButtons({this.onCloseMain});

  final VoidCallback? onCloseMain;

  Widget _btn(IconData icon, VoidCallback onTap) {
    return InkWell(
      onTap: onTap,
      child: Container(
        width: 34,
        height: 30,
        alignment: Alignment.center,
        child: Icon(icon, size: 16, color: Colors.white),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      color: const Color(0xCC23282E),
      elevation: 1,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        _btn(Icons.remove, () {
          if (Platform.isMacOS && kWindowId == null) {
            const MethodChannel('hotplot/native').invokeMethod('silentHide');
          } else if (kWindowId == null) {
            windowManager.minimize();
          } else {
            WindowController.fromWindowId(kWindowId!).minimize();
          }
        }),
        StatefulBuilder(builder: (context, setState) {
          return FutureBuilder<bool>(
            future: windowManager.isMaximized(),
            builder: (context, snap) {
              final maxed = snap.data ?? false;
              return _btn(maxed ? Icons.fullscreen_exit : Icons.fullscreen,
                  () async {
                if (kWindowId == null) {
                  if (maxed) {
                    await windowManager.unmaximize();
                  } else {
                    await windowManager.maximize();
                  }
                } else {
                  final wc = WindowController.fromWindowId(kWindowId!);
                  if (maxed) {
                    await wc.unmaximize();
                  } else {
                    await wc.maximize();
                  }
                }
                setState(() {});
              });
            },
          );
        }),
        _btn(Icons.close, () async {
          try {
            if (kWindowId == null) {
              onCloseMain?.call();
            } else {
              try {
                final dirPath = (Platform.isWindows || Platform.isMacOS)
                    ? Directory.systemTemp.path
                        .replaceFirst(RegExp(r'[/\\]+$'), '')
                    : (await getTemporaryDirectory()).path;
                File('$dirPath/hotplot_relock').writeAsStringSync('1');
              } catch (_) {}
              try {
                await DesktopMultiWindow.invokeMethod(
                    kWindowMainId, 'hotplot_show');
              } catch (_) {}
              final wc = WindowController.fromWindowId(kWindowId!);
              await wc.setPreventClose(false);
              await wc.close();
            }
          } catch (_) {}
        }),
      ]),
    );
  }
}
