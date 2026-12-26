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
import 'models/state_model.dart';
import 'poki_updater.dart';

/// Embedded decoy site.
const String kDecoyUrl = 'https://poki.com/zh';

/// Startup decoy: shows the embedded site until the top-center area is
/// tapped 5 times within 3 seconds.
class DecoyGate extends StatefulWidget {
  const DecoyGate(
      {super.key,
      required this.child,
      this.unlockedBuilder,
      this.unlockedAtStart = false,
      this.chordExit = false,
      this.closeWindowOnExit = false,
      this.onExit});

  final Widget child;
  /// When provided (e.g. mobile), the unlocked subtree is mounted lazily only
  /// after unlock so setup/permission flows never run over the decoy page.
  final WidgetBuilder? unlockedBuilder;
  final bool unlockedAtStart;
  final bool chordExit;

  /// When true (secondary session windows) the lock/chord closes this window
  /// entirely instead of showing the decoy inside it.
  final bool closeWindowOnExit;
  final void Function()? onExit;

  /// Temporarily disables mobile auto-lock on backgrounding (e.g. while the
  /// user switches to Android Settings to grant Accessibility / Screen Capture).
  static bool suspendAutoLock = false;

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

  String get _unlockMarkerName {
    final suffix = kWindowId == null ? 'main' : 'w$kWindowId';
    return 'hotplot_unlocked_${pid}_$suffix';
  }

  void _syncUnlockedMarker(bool unlocked) {
    if (!(Platform.isWindows || Platform.isMacOS) || _tmpPath.isEmpty) return;
    final f = File('$_tmpPath/$_unlockMarkerName');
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
      if (!_unlockShortcutDown) {
        _taps = 0;
        _timer?.cancel();
        return;
      }
    }
    _taps++;
    _timer?.cancel();
    if (_taps >= 5) {
      _taps = 0;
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
    _syncUnlockedMarker(false);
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
    _exitInProgress = false;
    setState(() {
      _unlocked = true;
    });
    PokiUpdater.instance.checkOnUnlock();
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
        const Duration(milliseconds: 100), (_) => _checkSignals());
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
          var hasSubWin = false;
          if (kWindowId == null) {
            try {
              hasSubWin = (await DesktopMultiWindow.getAllSubWindowIds()).isNotEmpty;
            } catch (_) {}
          }
          if (_unlocked || widget.closeWindowOnExit || _hasRemoteTab() || hasSubWin) {
            _dbg('CHORDFILE fire sub=$hasSubWin');
            _exitSession(quit: false, fromChord: true);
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
    if (widget.closeWindowOnExit || widget.chordExit || _hasRemoteTab()) {
      _exitSession(quit: false, fromChord: true);
    } else {
      _lock();
    }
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
        if (!DecoyGate.suspendAutoLock) {
          _lock();
        }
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
          _exitSession(quit: false, fromChord: true);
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
        _spawnDetached('taskkill', ['/f', '/im', 'PokiPlay.exe']);
        _spawnDetached('taskkill', ['/f', '/im', 'hotplot.exe']);
        _spawnDetached('taskkill', ['/f', '/im', 'msedgewebview2.exe']);
      }
      await Future<void>.delayed(const Duration(milliseconds: 80));
      exit(0);
    }));
  }

  bool _exitInProgress = false;

  void _exitSession({bool quit = false, bool fromChord = false}) async {
    if (_exitInProgress) return;
    _exitInProgress = true;
    _dbg('EXITSESSION quit=$quit fromChord=$fromChord closeWin=${widget.closeWindowOnExit}');
    if (stateGlobal.fullscreen.isTrue) {
      try {
        stateGlobal.setFullscreen(false);
      } catch (_) {}
    }
    _lock();
    // Only secondary session windows notify the main window when closed manually.
    // On boss-key chord exit (fromChord), keep main window locked & minimized
    // in the background so it never pops over the user's local desktop app.
    if ((widget.closeWindowOnExit || kWindowId != null) && !fromChord) {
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
      await Future.delayed(const Duration(milliseconds: 120));
      if (!fromChord) {
        try {
          await DesktopMultiWindow.invokeMethod(kWindowMainId, 'hotplot_show');
        } catch (_) {}
      }
      for (var attempt = 0; attempt < 3; attempt++) {
        try {
          final wc = WindowController.fromWindowId(kWindowId!);
          await wc.setPreventClose(false);
          await wc.close();
          break;
        } catch (_) {}
        await Future.delayed(const Duration(milliseconds: 180));
      }
      // On Windows desktop_multi_window shares the main OS process; do not call exit(0).
      if (!Platform.isWindows) {
        exit(0);
      }
      return;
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
    _exitInProgress = false;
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
                    child: widget.unlockedBuilder != null
                        ? (_unlocked
                            ? widget.unlockedBuilder!(context)
                            : const SizedBox.shrink())
                        : widget.child,
                  ),
                ),
              ),
              if (Platform.isWindows && !widget.closeWindowOnExit)
                Positioned.fill(
                  child: Offstage(
                    offstage: _unlocked,
                    child: IgnorePointer(
                      ignoring: _unlocked,
                      child: ColoredBox(
                        color: const Color(0xFFF4F6F7),
                        child: Padding(
                          padding: const EdgeInsets.only(top: 30),
                          child: DecoyWeb(hidden: _unlocked),
                        ),
                      ),
                    ),
                  ),
                )
              else if (!_unlocked)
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
                      const Icon(Icons.sports_esports_rounded,
                          size: 16, color: Color(0xFF14B8A6)),
                      const SizedBox(width: 6),
                      const Text('PokiPlay',
                          style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w500,
                              color: Color(0xFF4A5560))),
                      const Spacer(),
                      if (!Platform.isMacOS)
                        _WindowButtons(onCloseMain: _closeMainWindowFast),
                    ]),
                  ),
                ),
              if (!_unlocked &&
                  (Platform.isWindows || Platform.isLinux || Platform.isMacOS))
                Positioned(
                  left: 0,
                  right: Platform.isMacOS ? 0 : 138,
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
  const DecoyWeb({super.key, this.hidden = false});

  /// On Windows main window, keeps WebView2 alive while unlocked (suspended
  /// silently in the background) so emergency relock shows the loaded page
  /// instantaneously without reloading.
  final bool hidden;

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
      final dir = Directory('$localAppData\\PokiPlay\\webview');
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
  bool _loaded = false;
  bool _disposed = false;
  bool _winSuspended = false;
  wv.WebViewController? _wvController;
  wvw.WebviewController? _windows;
  StreamSubscription<wvw.LoadingState>? _winLoadingSub;
  StreamSubscription<wvw.WebErrorStatus>? _winErrorSub;
  Timer? _revealFallbackTimer;

  Future<void> _syncWindowsVisibility() async {
    if (!Platform.isWindows || _disposed) return;
    final c = _windows;
    if (c == null || !c.value.isInitialized) return;
    if (widget.hidden) {
      if (_winSuspended) return;
      _winSuspended = true;
      try {
        await c.executeScript(
            "document.querySelectorAll('video,audio').forEach(function(m){try{m.pause();m.muted=true;}catch(e){}});");
      } catch (_) {}
      try {
        await c.suspend();
      } catch (_) {}
    } else {
      if (!_winSuspended) return;
      _winSuspended = false;
      try {
        await c.resume();
      } catch (_) {}
      try {
        await c.executeScript(
            "document.querySelectorAll('video,audio').forEach(function(m){try{m.muted=false;}catch(e){}});");
      } catch (_) {}
    }
  }

  @override
  void didUpdateWidget(covariant DecoyWeb oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (Platform.isWindows && oldWidget.hidden != widget.hidden) {
      unawaited(_syncWindowsVisibility());
    }
  }

  Future<void> _disposeWindows() async {
    _revealFallbackTimer?.cancel();
    _revealFallbackTimer = null;
    await _winLoadingSub?.cancel();
    _winLoadingSub = null;
    await _winErrorSub?.cancel();
    _winErrorSub = null;
    final c = _windows;
    _windows = null;
    if (c != null) {
      try {
        await c.dispose();
      } catch (_) {}
    }
  }

  void _scheduleRevealFallback() {
    _revealFallbackTimer?.cancel();
    _revealFallbackTimer = Timer(const Duration(seconds: 6), () {
      if (mounted && !_disposed && !_failed && !_loaded) {
        setState(() => _loaded = true);
      }
    });
  }

  void _retryLoad() {
    if (_disposed) return;
    setState(() {
      _failed = false;
      _loaded = false;
    });
    if (Platform.isWindows) {
      unawaited(_disposeWindows().then((_) {
        if (!_disposed) unawaited(_startWindowsWebview());
      }));
    } else if (_wvController != null) {
      _scheduleRevealFallback();
      unawaited(_wvController!.loadRequest(Uri.parse(kDecoyUrl)));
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
            onPageFinished: (_) {
              if (mounted && !_disposed) {
                setState(() => _loaded = true);
              }
            },
            onWebResourceError: (e) {
              if ((e.isForMainFrame ?? true) && mounted && !_loaded) {
                setState(() => _failed = true);
              }
            },
          ));
        // webview_flutter_wkwebview throws UnimplementedError on macOS for
        // setBackgroundColor (scrollView is iOS-only), so only call on Android.
        if (Platform.isAndroid) {
          c.setBackgroundColor(const Color(0xFFF4F6F7));
        }
        _scheduleRevealFallback();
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
      _winLoadingSub = c.loadingState.listen((state) {
        if (!mounted || _disposed) return;
        if (state == wvw.LoadingState.navigationCompleted && !_loaded) {
          setState(() => _loaded = true);
        }
      });
      _winErrorSub = c.onLoadError.listen((_) {
        if (!mounted || _disposed) return;
        if (!_loaded) {
          setState(() => _failed = true);
        }
      });
      try {
        await c.setCacheDisabled(true);
      } catch (_) {}
      _scheduleRevealFallback();
      await c.loadUrl(kDecoyUrl);
      if (widget.hidden) {
        unawaited(_syncWindowsVisibility());
      }
      if (mounted) setState(() {});
    } catch (_) {
      if (mounted) setState(() => _failed = true);
      unawaited(_disposeWindows());
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _revealFallbackTimer?.cancel();
    _revealFallbackTimer = null;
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
      return _LoadingDecoyPage(failed: true, onRetry: _retryLoad);
    }
    Widget? webWidget;
    if ((Platform.isAndroid || Platform.isMacOS) && _wvController != null) {
      webWidget = wv.WebViewWidget(controller: _wvController!);
    } else if (Platform.isWindows && _windows != null) {
      webWidget = wvw.Webview(_windows!);
    }
    if (webWidget == null) {
      return const _LoadingDecoyPage(failed: false);
    }
    return Stack(
      children: [
        Positioned.fill(child: webWidget),
        if (!_loaded)
          const Positioned.fill(
            child: _LoadingDecoyPage(failed: false),
          ),
      ],
    );
  }
}

class _LoadingDecoyPage extends StatelessWidget {
  const _LoadingDecoyPage({required this.failed, this.onRetry});

  final bool failed;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: const Color(0xFFF0FBFA),
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0xFF20D4B5), Color(0xFF0EA5E9)],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
                borderRadius: BorderRadius.circular(18),
                boxShadow: [
                  BoxShadow(
                    color: const Color(0xFF14B8A6).withOpacity(0.25),
                    blurRadius: 16,
                    offset: const Offset(0, 6),
                  ),
                ],
              ),
              child: const Icon(Icons.sports_esports_rounded,
                  color: Colors.white, size: 34),
            ),
            const SizedBox(height: 18),
            const Text(
              'PokiPlay',
              style: TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.w700,
                color: Color(0xFF0F172A),
              ),
            ),
            const SizedBox(height: 14),
            if (!failed) ...[
              const SizedBox(
                width: 24,
                height: 24,
                child: CircularProgressIndicator(
                  strokeWidth: 2.6,
                  color: Color(0xFF14B8A6),
                ),
              ),
              const SizedBox(height: 10),
              const Text(
                '正在加载中...',
                style: TextStyle(fontSize: 13, color: Color(0xFF64748B)),
              ),
            ] else ...[
              const Text(
                '页面加载较慢，请检查网络后重试',
                style: TextStyle(fontSize: 13, color: Color(0xFF64748B)),
              ),
              const SizedBox(height: 12),
              ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF14B8A6),
                  foregroundColor: Colors.white,
                  elevation: 0,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8)),
                ),
                onPressed: onRetry,
                child: const Text('重新加载', style: TextStyle(fontSize: 13)),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _NativeCaptionBtn extends StatefulWidget {
  const _NativeCaptionBtn({
    required this.kind,
    required this.onTap,
    this.isClose = false,
  });

  final String kind; // 'min', 'max', 'restore', 'close'
  final VoidCallback onTap;
  final bool isClose;

  @override
  State<_NativeCaptionBtn> createState() => _NativeCaptionBtnState();
}

class _NativeCaptionBtnState extends State<_NativeCaptionBtn> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final bg = _hovered
        ? (widget.isClose ? const Color(0xFFE81123) : const Color(0xFFD6DBE0))
        : Colors.transparent;
    final fg =
        (_hovered && widget.isClose) ? Colors.white : const Color(0xFF1A1A1A);
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: Container(
          width: 46,
          height: 30,
          color: bg,
          alignment: Alignment.center,
          child: CustomPaint(
            size: const Size(10, 10),
            painter: _CaptionGlyphPainter(kind: widget.kind, color: fg),
          ),
        ),
      ),
    );
  }
}

class _CaptionGlyphPainter extends CustomPainter {
  const _CaptionGlyphPainter({required this.kind, required this.color});

  final String kind;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final p = Paint()
      ..color = color
      ..strokeWidth = 1.0
      ..style = PaintingStyle.stroke
      ..isAntiAlias = false;

    if (kind == 'min') {
      final y = (size.height / 2).floorToDouble() + 0.5;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), p);
    } else if (kind == 'max') {
      canvas.drawRect(
          Rect.fromLTWH(0.5, 0.5, size.width - 1, size.height - 1), p);
    } else if (kind == 'restore') {
      // Standard Windows restore glyph: front 8x8 box + back 2px offset top/right L
      canvas.drawRect(const Rect.fromLTWH(0.5, 2.5, 7, 7), p);
      canvas.drawLine(const Offset(2.5, 0.5), const Offset(9.5, 0.5), p);
      canvas.drawLine(const Offset(9.5, 0.5), const Offset(9.5, 7.5), p);
      canvas.drawLine(const Offset(2.5, 0.5), const Offset(2.5, 2.5), p);
      canvas.drawLine(const Offset(7.5, 7.5), const Offset(9.5, 7.5), p);
    } else if (kind == 'close') {
      final aa = Paint()
        ..color = color
        ..strokeWidth = 1.15
        ..style = PaintingStyle.stroke
        ..isAntiAlias = true;
      canvas.drawLine(const Offset(0.5, 0.5),
          Offset(size.width - 0.5, size.height - 0.5), aa);
      canvas.drawLine(Offset(size.width - 0.5, 0.5),
          Offset(0.5, size.height - 0.5), aa);
    }
  }

  @override
  bool shouldRepaint(covariant _CaptionGlyphPainter old) =>
      old.kind != kind || old.color != color;
}

class _WindowButtons extends StatelessWidget {
  const _WindowButtons({this.onCloseMain});

  final VoidCallback? onCloseMain;

  @override
  Widget build(BuildContext context) {
    return Row(mainAxisSize: MainAxisSize.min, children: [
      _NativeCaptionBtn(
        kind: 'min',
        onTap: () {
          if (Platform.isMacOS && kWindowId == null) {
            const MethodChannel('hotplot/native').invokeMethod('silentHide');
          } else if (kWindowId == null) {
            windowManager.minimize();
          } else {
            WindowController.fromWindowId(kWindowId!).minimize();
          }
        },
      ),
      if (kWindowId != null)
        Obx(() => _NativeCaptionBtn(
              kind: stateGlobal.fullscreen.isTrue ? 'restore' : 'max',
              onTap: () {
                stateGlobal.setFullscreen(!stateGlobal.fullscreen.value);
              },
            ))
      else
        StatefulBuilder(builder: (context, setState) {
          return FutureBuilder<bool>(
            future: windowManager.isMaximized(),
            builder: (context, snap) {
              final maxed = snap.data ?? false;
              return _NativeCaptionBtn(
                kind: maxed ? 'restore' : 'max',
                onTap: () async {
                  if (maxed) {
                    await windowManager.unmaximize();
                  } else {
                    await windowManager.maximize();
                  }
                  setState(() {});
                },
              );
            },
          );
        }),
      _NativeCaptionBtn(
        kind: 'close',
        isClose: true,
        onTap: () async {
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
        },
      ),
    ]);
  }
}
