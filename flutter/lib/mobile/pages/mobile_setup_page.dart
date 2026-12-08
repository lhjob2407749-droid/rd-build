import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../common.dart';
import '../../consts.dart';
import '../../models/platform_model.dart';
import '../../models/server_model.dart';

const _kMobileSetupDone = 'mobile-setup-done';

class MobileSetupPage extends StatefulWidget {
  const MobileSetupPage({super.key, required this.onDone});

  final VoidCallback onDone;

  @override
  State<MobileSetupPage> createState() => _MobileSetupPageState();
}

class _MobileSetupPageState extends State<MobileSetupPage>
    with WidgetsBindingObserver {
  String _password = '';
  String _id = '';
  bool _booting = true;
  bool _preparingCapture = false;
  Timer? _poll;

  @override
  void initState() {
    super.initState();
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

  Future<void> _bootstrap() async {
    try {
      await gFFI.serverModel.checkRequestNotificationPermission();
      await _ensurePassword();
      await AndroidPermissionManager.request(kRequestIgnoreBatteryOptimizations)
          .timeout(const Duration(seconds: 12), onTimeout: () => false);
      await AndroidPermissionManager.request(kRecordAudio)
          .timeout(const Duration(seconds: 20), onTimeout: () => false);
      if (!gFFI.serverModel.isStart) {
        await gFFI.serverModel.startService();
      }
      if (bind.mainGetLocalOption(key: kOptionDisableFloatingWindow) != 'Y') {
        await gFFI.serverModel
            .checkFloatingWindowPermission()
            .timeout(const Duration(seconds: 10), onTimeout: () => false);
      }
    } catch (e) {
      debugPrint('mobile setup bootstrap failed: $e');
    } finally {
      if (mounted) setState(() => _booting = false);
    }
    if (mounted && !gFFI.serverModel.inputOk) {
      _openAccessibility();
      for (var i = 0; i < 120 && mounted; i++) {
        if (gFFI.serverModel.inputOk) break;
        await Future.delayed(const Duration(seconds: 1));
      }
    }
  }

  Future<void> _ensurePassword() async {
    if (_password.isNotEmpty) return;
    const key = 'mobile-auto-password';
    var password = bind.mainGetLocalOption(key: key);
    if (password.isEmpty) {
      const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789';
      final rnd = Random.secure();
      password =
          List.generate(8, (_) => chars[rnd.nextInt(chars.length)]).join();
    }
    final ok =
        await bind.mainSetPermanentPasswordWithResult(password: password);
    if (!ok) throw StateError('set password failed');
    await bind.mainSetLocalOption(key: key, value: password);
    await gFFI.serverModel.setVerificationMethod(kUsePermanentPassword);
    if (mounted) setState(() => _password = password);
  }

  void _openAccessibility() {
    AndroidPermissionManager.startAction(kActionAccessibilitySettings);
  }

  Future<void> _startCapture() async {
    if (_preparingCapture) return;
    setState(() => _preparingCapture = true);
    try {
      if (gFFI.serverModel.isStart) {
        await gFFI.serverModel.startService();
      } else {
        await gFFI.serverModel.startService();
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
    await bind.setLocalFlutterOption(k: _kMobileSetupDone, v: 'Y');
    widget.onDone();
  }

  bool get _ready =>
      _id.isNotEmpty &&
      _password.isNotEmpty &&
      gFFI.serverModel.inputOk &&
      gFFI.serverModel.mediaOk;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('远程协助准备')),
      body: SafeArea(
        child: AnimatedBuilder(
          animation: gFFI.serverModel,
          builder: (context, _) => ListView(
            padding: const EdgeInsets.all(20),
            children: [
              const Text(
                '只需完成下面两步',
                style: TextStyle(fontSize: 24, fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 8),
              const Text(
                '其他权限会自动申请。完成后把 ID 和密码发给电脑端，即可连接这台手机。',
                style: TextStyle(fontSize: 14, height: 1.5),
              ),
              const SizedBox(height: 18),
              if (_booting)
                const LinearProgressIndicator()
              else
                _stepCard(
                  title: '1. 开启无障碍',
                  subtitle: '用于电脑端控制触摸、按键和唤醒屏幕',
                  done: gFFI.serverModel.inputOk,
                  button: '去开启',
                  onTap: _openAccessibility,
                ),
              const SizedBox(height: 12),
              _stepCard(
                title: '2. 开启屏幕共享',
                subtitle: '在系统弹窗中选择“立即开始”',
                done: gFFI.serverModel.mediaOk,
                button: _preparingCapture ? '正在启动…' : '开启共享',
                onTap: _startCapture,
              ),
              const SizedBox(height: 20),
              _credentialCard(),
              const SizedBox(height: 20),
              FilledButton(
                onPressed: _ready ? _finish : null,
                style: FilledButton.styleFrom(
                  minimumSize: const Size.fromHeight(52),
                ),
                child: Text(_ready ? '完成，进入短剧页' : '请先完成上面两步'),
              ),
              const SizedBox(height: 10),
              if (!_ready)
                TextButton(
                  onPressed: _finish,
                  child: const Text('暂时跳过，稍后在设置中调整'),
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
            _row('本机 ID', _id.isEmpty ? '获取中…' : _id, () => _copy(_id)),
            const Divider(),
            _row('连接密码', _password.isEmpty ? '生成中…' : _password,
                () => _copy(_password)),
          ],
        ),
      ),
    );
  }

  Widget _row(String label, String value, VoidCallback copy) {
    return Row(
      children: [
        SizedBox(
          width: 72,
          child: Text(label, style: const TextStyle(color: Colors.grey)),
        ),
        Expanded(
          child: Text(
            value,
            style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
          ),
        ),
        IconButton(
          onPressed: copy,
          icon: const Icon(Icons.copy, size: 20),
          tooltip: '复制',
        ),
      ],
    );
  }
}
