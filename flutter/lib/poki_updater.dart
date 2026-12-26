import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

/// PokiPlay version metadata (bump both when publishing an update).
const String kPokiAppVersion = '1.0.4';
const int kPokiBuildNumber = 104;

/// Self-hosted manifest on Singapore VPS.
const String kPokiUpdateManifestUrl = 'https://cdn.kuu669.life/pkg/version.json';

class PokiReleaseInfo {
  final String version;
  final int build;
  final String url;
  final String sha256;
  final int size;
  final String notes;

  const PokiReleaseInfo({
    required this.version,
    required this.build,
    required this.url,
    required this.sha256,
    required this.size,
    required this.notes,
  });

  factory PokiReleaseInfo.fromJson(Map<String, dynamic> json) {
    final win = (json['windows'] as Map<String, dynamic>?) ?? const {};
    return PokiReleaseInfo(
      version: (json['version'] ?? '').toString(),
      build: (json['build'] is int)
          ? json['build'] as int
          : int.tryParse('${json['build']}') ?? 0,
      url: (win['url'] ?? '').toString(),
      sha256: (win['sha256'] ?? '').toString().toLowerCase(),
      size: (win['size'] is int)
          ? win['size'] as int
          : int.tryParse('${win['size']}') ?? 0,
      notes: (json['notes'] ?? '').toString(),
    );
  }
}

enum PokiUpdateStatus {
  idle,
  checking,
  upToDate,
  available,
  downloading,
  verifying,
  installing,
  error,
}

class PokiUpdater extends ChangeNotifier {
  PokiUpdater._();
  static final PokiUpdater instance = PokiUpdater._();

  PokiUpdateStatus status = PokiUpdateStatus.idle;
  PokiReleaseInfo? latest;
  double progress = 0.0;
  String statusMessage = '';
  bool _checkedOnUnlock = false;

  void checkOnUnlock() {
    if (!Platform.isWindows) return;
    if (_checkedOnUnlock) return;
    _checkedOnUnlock = true;
    unawaited(checkNow(silent: true));
  }

  Future<void> checkNow({bool silent = false}) async {
    if (!Platform.isWindows) return;
    if (status == PokiUpdateStatus.checking ||
        status == PokiUpdateStatus.downloading ||
        status == PokiUpdateStatus.verifying ||
        status == PokiUpdateStatus.installing) {
      return;
    }
    status = PokiUpdateStatus.checking;
    statusMessage = '正在检查更新...';
    notifyListeners();

    try {
      final uri = Uri.parse(
          '$kPokiUpdateManifestUrl?t=${DateTime.now().millisecondsSinceEpoch}');
      final resp = await http
          .get(uri, headers: {'Cache-Control': 'no-cache'})
          .timeout(const Duration(seconds: 12));
      if (resp.statusCode != 200) {
        throw Exception('HTTP ${resp.statusCode}');
      }
      final map = jsonDecode(utf8.decode(resp.bodyBytes)) as Map<String, dynamic>;
      final info = PokiReleaseInfo.fromJson(map);
      if (info.build > kPokiBuildNumber && info.url.isNotEmpty) {
        latest = info;
        status = PokiUpdateStatus.available;
        statusMessage = '发现新版本 v${info.version}';
      } else {
        latest = info;
        status = PokiUpdateStatus.upToDate;
        statusMessage = silent ? '' : '已是最新版本';
      }
    } catch (e) {
      if (silent) {
        status = PokiUpdateStatus.idle;
        statusMessage = '';
      } else {
        status = PokiUpdateStatus.error;
        statusMessage = '检查更新失败，请稍后重试';
      }
    }
    notifyListeners();
  }

  Future<void> downloadAndInstall() async {
    final info = latest;
    if (!Platform.isWindows || info == null || info.url.isEmpty) return;
    if (status == PokiUpdateStatus.downloading ||
        status == PokiUpdateStatus.verifying ||
        status == PokiUpdateStatus.installing) {
      return;
    }

    status = PokiUpdateStatus.downloading;
    progress = 0.0;
    statusMessage = '正在下载 v${info.version}...';
    notifyListeners();

    HttpClient? client;
    try {
      final tmpDir = await getTemporaryDirectory();
      final outPath = '${tmpDir.path}\\PokiPlay_Update_${info.version}.exe';
      final outFile = File(outPath);
      if (await outFile.exists()) {
        await outFile.delete();
      }

      client = HttpClient()..connectionTimeout = const Duration(seconds: 15);
      final req = await client.getUrl(Uri.parse(info.url));
      final resp = await req.close();
      if (resp.statusCode != 200) {
        throw Exception('下载失败 (HTTP ${resp.statusCode})');
      }
      final total = resp.contentLength > 0 ? resp.contentLength : info.size;
      final sink = outFile.openWrite();
      int received = 0;
      int lastNotifyMs = 0;

      await for (final chunk in resp) {
        sink.add(chunk);
        received += chunk.length;
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        if (nowMs - lastNotifyMs >= 150) {
          lastNotifyMs = nowMs;
          if (total > 0) {
            progress = (received / total).clamp(0.0, 1.0);
            final pct = (progress * 100).toStringAsFixed(0);
            final mb = (received / (1024 * 1024)).toStringAsFixed(1);
            statusMessage = '下载中 $pct% ($mb MB)';
          } else {
            final mb = (received / (1024 * 1024)).toStringAsFixed(1);
            statusMessage = '下载中 $mb MB...';
          }
          notifyListeners();
        }
      }
      await sink.flush();
      await sink.close();

      if (info.sha256.isNotEmpty) {
        status = PokiUpdateStatus.verifying;
        progress = 1.0;
        statusMessage = '正在校验安装包...';
        notifyListeners();
        final digest = await sha256.bind(outFile.openRead()).first;
        final actual = digest.toString().toLowerCase();
        if (actual != info.sha256) {
          try {
            await outFile.delete();
          } catch (_) {}
          throw Exception('安装包校验失败');
        }
      }

      status = PokiUpdateStatus.installing;
      statusMessage = '正在启动静默升级...';
      notifyListeners();

      await Process.start(
        outPath,
        [
          '/VERYSILENT',
          '/SUPPRESSMSGBOXES',
          '/NORESTART',
          '/CLOSEAPPLICATIONS',
          '/RESTARTAPPLICATIONS',
        ],
        mode: ProcessStartMode.detached,
      );

      await Future.delayed(const Duration(milliseconds: 500));
      exit(0);
    } catch (e) {
      status = PokiUpdateStatus.error;
      statusMessage = '升级失败：$e';
      notifyListeners();
    } finally {
      client?.close(force: true);
    }
  }
}

/// Compact update banner shown ONLY inside the unlocked DesktopHomePage sidebar.
class PokiUpdateCard extends StatelessWidget {
  const PokiUpdateCard({super.key});

  @override
  Widget build(BuildContext context) {
    if (!Platform.isWindows) return const SizedBox.shrink();
    return AnimatedBuilder(
      animation: PokiUpdater.instance,
      builder: (context, _) {
        final u = PokiUpdater.instance;
        final isDark = Theme.of(context).brightness == Brightness.dark;
        final hasUpdate = u.status == PokiUpdateStatus.available ||
            u.status == PokiUpdateStatus.downloading ||
            u.status == PokiUpdateStatus.verifying ||
            u.status == PokiUpdateStatus.installing;

        if (hasUpdate && u.latest != null) {
          final info = u.latest!;
          return Container(
            margin: const EdgeInsets.fromLTRB(14, 10, 14, 6),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: isDark
                  ? const Color(0xFF143534)
                  : const Color(0xFFE7F8F5),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: const Color(0xFF19B5A5)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const Icon(Icons.system_update_alt_rounded,
                        size: 16, color: Color(0xFF11998E)),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '发现新版本 v${info.version}',
                        style: const TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF0E7C73),
                        ),
                      ),
                    ),
                  ],
                ),
                if (info.notes.isNotEmpty) ...[
                  const SizedBox(height: 4),
                  Text(
                    info.notes,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      color: isDark ? Colors.white70 : const Color(0xFF475569),
                    ),
                  ),
                ],
                const SizedBox(height: 8),
                if (u.status == PokiUpdateStatus.available)
                  SizedBox(
                    width: double.infinity,
                    height: 28,
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF14B8A6),
                        foregroundColor: Colors.white,
                        padding: EdgeInsets.zero,
                        elevation: 0,
                        shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(6)),
                      ),
                      onPressed: () => u.downloadAndInstall(),
                      child: const Text('立即升级',
                          style: TextStyle(
                              fontSize: 12, fontWeight: FontWeight.w600)),
                    ),
                  )
                else ...[
                  LinearProgressIndicator(
                    value: u.status == PokiUpdateStatus.downloading
                        ? u.progress
                        : null,
                    minHeight: 5,
                    borderRadius: BorderRadius.circular(4),
                    color: const Color(0xFF14B8A6),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    u.statusMessage,
                    style: TextStyle(
                      fontSize: 11,
                      color: isDark ? Colors.white70 : const Color(0xFF334155),
                    ),
                  ),
                ],
              ],
            ),
          );
        }

        return Container(
          margin: const EdgeInsets.fromLTRB(14, 10, 14, 4),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            color: isDark
                ? Colors.white.withOpacity(0.05)
                : const Color(0xFFF3F6F8),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'v$kPokiAppVersion',
                      style: TextStyle(
                        fontSize: 11.5,
                        color: isDark ? Colors.white60 : const Color(0xFF64748B),
                      ),
                    ),
                  ),
                  InkWell(
                    onTap: u.status == PokiUpdateStatus.checking
                        ? null
                        : () => u.checkNow(silent: false),
                    borderRadius: BorderRadius.circular(4),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 4, vertical: 2),
                      child: Text(
                        u.status == PokiUpdateStatus.checking
                            ? '检查中...'
                            : '检查更新',
                        style: const TextStyle(
                          fontSize: 11.5,
                          color: Color(0xFF14B8A6),
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              if (u.statusMessage.isNotEmpty &&
                  u.status != PokiUpdateStatus.checking) ...[
                const SizedBox(height: 3),
                Text(
                  u.statusMessage,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 10.5,
                    color: u.status == PokiUpdateStatus.error
                        ? Colors.redAccent
                        : (isDark ? Colors.white54 : const Color(0xFF64748B)),
                  ),
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}
