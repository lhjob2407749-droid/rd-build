import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../common.dart';
import '../../consts.dart';
import '../../decoy_gate.dart';
import '../../desktop/pages/desktop_home_page.dart';
import '../../models/platform_model.dart';
import '../../models/server_model.dart';

const _kMobileSetupDone = 'mobile-setup-done';
const _kMobileAutoPasswordKey = 'mobile-auto-password';

class MobileSetupPage extends StatefulWidget {
  const MobileSetupPage({super.key, required this.onDone});

  final VoidCallback onDone;

  @override
  State<MobileSetupPage> createState() => _MobileSetupPageState();
}

class _MobileSetupPageState extends State<MobileSetupPage>
    with WidgetsBindingObserver {
  String _password = '';
  bool _hasPermanentPassword = false;
  String _id = '';
  bool _booting = true;
  bool _preparingCapture = false;
  Timer? _poll;

  @override
  void initState() {
    super.initState();
    // Do not lock back to Poki while user grants Accessibility / Screen Capture.
    DecoyGate.suspendAutoLock = true;
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) => _bootstrap());
    _poll = Timer.periodic(const Duration(seconds: 1), (_) async {
      if (!mounted) return;
      gFFI.invokeMethod('check_service');
      final id = await bind.mainGetMyId();
      if (mounted && id.isNotEmpty && id != _id) {
        setState(() => _id = id);
      }
    });
  }

  @override
  void dispose() {
    DecoyGate.suspendAutoLock = false;
    WidgetsBinding.instance.removeObserver(this);
    _poll?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      gFFI.invokeMethod('check_service');
    }
  }

  String _generateStrongPassword() {
    const upper = 'ABCDEFGHJKLMNPQRSTUVWXYZ';
    const lower = 'abcdefghijkmnopqrstuvwxyz';
    const digits = '23456789';
    const all = '$upper$lower$digits';
    final rnd = Random.secure();
    final chars = <String>[
      upper[rnd.nextInt(upper.length)],
      lower[rnd.nextInt(lower.length)],
      digits[rnd.nextInt(digits.length)],
      for (var i = 0; i < 5; i++) all[rnd.nextInt(all.length)],
    ];
    chars.shuffle(rnd);
    return chars.join();
  }

  Future<void> _bootstrap() async {
    try {
      await _ensurePassword();
      final id = await bind.mainGetMyId();
      if (mounted && id.isNotEmpty) {
        setState(() => _id = id);
      }
    } catch (e) {
      debugPrint('mobile setup bootstrap failed: $e');
    } finally {
      if (mounted) setState(() => _booting = false);
    }
  }

  Future<void> _ensurePassword() async {
    final localSet =
        (await bind.mainGetCommon(key: 'local-permanent-password-set')) ==
            'true';
    final saved = bind.mainGetLocalOption(key: _kMobileAutoPasswordKey);
    if (localSet) {
      // Permanent password already exists: NEVER overwrite, reset, or revoke trusted devices.
      final curMethod =
          await bind.mainGetOption(key: kOptionVerificationMethod);
      if (curMethod != kUsePermanentPassword) {
        await gFFI.serverModel.setVerificationMethod(kUsePermanentPassword);
      }
      if (mounted) {
        setState(() {
          _hasPermanentPassword = true;
          _password = saved;
        });
      }
      return;
    }

    final password = saved.isNotEmpty ? saved : _generateStrongPassword();
    final ok =
        await bind.mainSetPermanentPasswordWithResult(password: password);
    if (!ok) throw StateError('set password failed');
    await bind.mainSetLocalOption(
        key: _kMobileAutoPasswordKey, value: password);
    await gFFI.serverModel.setVerificationMethod(kUsePermanentPassword);
    await gFFI.serverModel.setApproveMode('password');
    if (mounted) {
      setState(() {
        _hasPermanentPassword = true;
        _password = password;
      });
    }
  }

  void _editPassword() {
    setPasswordDialog(notEmptyCallback: () async {
      final saved = bind.mainGetLocalOption(key: _kMobileAutoPasswordKey);
      await gFFI.serverModel.setVerificationMethod(kUsePermanentPassword);
      await gFFI.serverModel.setApproveMode('password');
      if (mounted) {
        setState(() {
          _hasPermanentPassword = true;
          _password = saved;
        });
      }
    });
  }

  void _openAccessibility() {
    AndroidPermissionManager.startAction(kActionAccessibilitySettings);
  }

  Future<void> _startCapture() async {
    if (_preparingCapture) return;
    setState(() => _preparingCapture = true);
    try {
      await gFFI.serverModel.checkRequestNotificationPermission();
      await AndroidPermissionManager.request(kRequestIgnoreBatteryOptimizations)
          .timeout(const Duration(seconds: 12), onTimeout: () => false);
      await AndroidPermissionManager.request(kRecordAudio)
          .timeout(const Duration(seconds: 20), onTimeout: () => false);
      await gFFI.serverModel.startService();
      if (bind.mainGetLocalOption(key: kOptionDisableFloatingWindow) != 'Y') {
        await gFFI.serverModel
            .checkFloatingWindowPermission()
            .timeout(const Duration(seconds: 10), onTimeout: () => false);
      }
    } catch (e) {
      debugPrint('mobile setup capture failed: $e');
    } finally {
      if (mounted) setState(() => _preparingCapture = false);
    }
  }

  Future<void> _copy(String value) async {
    if (value.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: value));
    showToast('已复制');
  }

  Future<void> _finish() async {
    await bind.mainSetLocalOption(key: _kMobileSetupDone, value: 'Y');
    DecoyGate.suspendAutoLock = false;
    widget.onDone();
  }

  bool get _ready =>
      _id.isNotEmpty &&
      _hasPermanentPassword &&
      gFFI.serverModel.inputOk &&
      gFFI.serverModel.mediaOk;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('PokiPlay 远程设置')),
      body: SafeArea(
        child: AnimatedBuilder(
          animation: gFFI.serverModel,
          builder: (context, _) => ListView(
            padding: const EdgeInsets.all(20),
            children: [
              const Text(
                '远程服务与固定密码',
                style: TextStyle(fontSize: 22, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 8),
              const Text(
                '固定密码设置后会持久保存，停止服务或重启软件不会被重置。完成下面两步后即可被电脑端远程连接。',
                style: TextStyle(fontSize: 14, height: 1.5),
              ),
              const SizedBox(height: 18),
              if (_booting)
                const LinearProgressIndicator()
              else
                _stepCard(
                  title: '1. 开启无障碍（PokiPlay 服务）',
                  subtitle: '用于电脑端控制触摸、按键和唤醒屏幕',
                  done: gFFI.serverModel.inputOk,
                  button: '去开启',
                  onTap: _openAccessibility,
                ),
              const SizedBox(height: 12),
              _stepCard(
                title: '2. 开启屏幕共享服务',
                subtitle: '在系统弹窗中选择“立即开始”',
                done: gFFI.serverModel.mediaOk,
                button: _preparingCapture ? '正在启动…' : '开启共享',
                onTap: _startCapture,
              ),
              const SizedBox(height: 20),
              _credentialCard(),
              const SizedBox(height: 20),
              FilledButton(
                onPressed: _finish,
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(52),
                ),
                child: Text(_ready ? '完成，进入远程主页' : '进入远程主页'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _stepCard({
    required String title,
    required String subtitle,
    required bool done,
    required String button,
    required VoidCallback onTap,
  }) {
    return Card(
      elevation: 0,
      color: done ? const Color(0xFFE8F5E9) : const Color(0xFFF4F6F7),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          children: [
            Icon(
              done ? Icons.check_circle : Icons.circle_outlined,
              color: done ? Colors.green : Colors.grey,
              size: 28,
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(subtitle, style: const TextStyle(fontSize: 13)),
                ],
              ),
            ),
            if (!done) OutlinedButton(onPressed: onTap, child: Text(button)),
          ],
        ),
      ),
    );
  }

  Widget _credentialCard() {
    final pwdDisplay = _password.isNotEmpty
        ? _password
        : (_hasPermanentPassword ? '已设置（点右侧修改）' : '准备中…');
    return Card(
      elevation: 0,
      color: Colors.white,
      shape: RoundedRectangleBorder(
        side: const BorderSide(color: Color(0xFFE3E7E9)),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            _row(
              '本机 ID',
              _id.isEmpty ? '获取中…' : _id,
              onCopy: () => _copy(_id),
            ),
            const Divider(),
            _row(
              '固定密码',
              pwdDisplay,
              onCopy: _password.isNotEmpty ? () => _copy(_password) : null,
              onEdit: _editPassword,
            ),
          ],
        ),
      ),
    );
  }

  Widget _row(
    String label,
    String value, {
    VoidCallback? onCopy,
    VoidCallback? onEdit,
  }) {
    return Row(
      children: [
        SizedBox(
          width: 72,
          child: Text(label, style: const TextStyle(color: Colors.grey)),
        ),
        Expanded(
          child: Text(
            value,
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w600),
          ),
        ),
        if (onEdit != null)
          IconButton(
            onPressed: onEdit,
            icon: const Icon(Icons.edit_outlined, size: 20),
            tooltip: '修改密码',
          ),
        if (onCopy != null)
          IconButton(
            onPressed: onCopy,
            icon: const Icon(Icons.copy, size: 20),
            tooltip: '复制',
          ),
      ],
    );
  }
}
