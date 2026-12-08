/// WebDAV 手动备份的平台桥接层。
///
/// 复用本地流式打包（`exportToFile`）与流式导入（`importFromFile`），
/// 搭配 `findr_core` 的 [WebDavClient] 完成上传、清理旧包与下载恢复。
/// 大文件传输期间复用 `UpdatePlatform` 的前台保活通知（非 Android / 测试自动跳过）。
library;

import 'dart:async';
import 'dart:io';

import 'package:findr_core/findr_core.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'backup.dart';
import 'update_install.dart';

/// WebDAV 客户端 Provider；测试可 override 注入假网络。
final webDavClientProvider = Provider<WebDavClient>((ref) => WebDavClient());

enum WebDavUploadPhase { packing, uploading, pruning }

enum WebDavRestorePhase { downloading, importing }

final class WebDavUploadOutcome {
  const WebDavUploadOutcome({
    required this.fileName,
    required this.report,
    required this.prunedCount,
    required this.uploadedAt,
  });

  final String fileName;
  final ExportReport report;
  final int prunedCount;

  /// 上传完成时间（UTC ISO 字符串）。
  final String uploadedAt;
}

/// 打包本机数据 → 流式上传到 WebDAV → 按 `keepCount` 清理远端旧备份 → 更新上次备份时间。
Future<WebDavUploadOutcome> uploadBackupToWebDav({
  required SqliteDriver db,
  required WebDavClient client,
  required WebDavSettings settings,
  required String password,
  String? version,
  Map<String, String> secrets = const <String, String>{},
  UpdatePlatform? platform,
  void Function(WebDavUploadPhase phase)? onPhase,
  void Function(int sent, int total)? onProgress,
}) async {
  final cfg = WebDavConfig(
    url: settings.url,
    username: settings.username,
    password: password,
    remoteDir: settings.remoteDir,
  );

  onPhase?.call(WebDavUploadPhase.packing);
  final exported = await exportToFile(
    db,
    version: version,
    secrets: secrets,
  );

  final file = File(exported.path);
  final length = await file.length();
  final keepAlive = platform ?? const MethodChannelUpdatePlatform();
  var keepAliveStarted = false;
  var lastPercent = -1;

  try {
    onPhase?.call(WebDavUploadPhase.uploading);
    await keepAlive.startKeepAlive('正在上传备份');
    keepAliveStarted = true;

    await client.uploadStream(
      cfg,
      fileName: exported.fileName,
      openStream: file.openRead,
      contentLength: length,
      onProgress: (sent, total) {
        onProgress?.call(sent, total);
        if (total > 0) {
          final pct = ((sent * 100) ~/ total).clamp(0, 100);
          if (pct != lastPercent) {
            lastPercent = pct;
            unawaited(keepAlive.updateKeepAlive(pct));
          }
        }
      },
    );

    var pruned = 0;
    if (settings.keepCount > 0) {
      onPhase?.call(WebDavUploadPhase.pruning);
      try {
        pruned = await client.pruneOldBackups(cfg, keepCount: settings.keepCount);
      } catch (_) {
        // 清理远端旧包失败不掩盖本次上传成功
      }
    }

    final uploadedAt = isoUtc(DateTime.now());
    writeWebDavSettings(db, settings.copyWith(lastBackupAt: uploadedAt));

    return WebDavUploadOutcome(
      fileName: exported.fileName,
      report: exported.report,
      prunedCount: pruned,
      uploadedAt: uploadedAt,
    );
  } finally {
    if (keepAliveStarted) {
      await keepAlive.stopKeepAlive(ready: false);
    }
  }
}

/// 从 WebDAV 流式下载指定 `.findrpack` 到临时文件 → 流式校验并导入 → 清理临时文件。
Future<ImportResult> downloadAndImportFromWebDav({
  required SqliteDriver db,
  required WebDavClient client,
  required WebDavSettings settings,
  required String password,
  required String fileName,
  bool fullReplace = false,
  UpdatePlatform? platform,
  void Function(WebDavRestorePhase phase)? onPhase,
  void Function(int received, int? total)? onProgress,
}) async {
  final cfg = WebDavConfig(
    url: settings.url,
    username: settings.username,
    password: password,
    remoteDir: settings.remoteDir,
  );

  final dir = backupDir();
  if (!dir.existsSync()) dir.createSync(recursive: true);
  final local = File('${dir.path}/webdav_import$backupExt');
  if (local.existsSync()) local.deleteSync();

  final keepAlive = platform ?? const MethodChannelUpdatePlatform();
  var keepAliveStarted = false;
  var lastPercent = -1;

  RandomAccessFile? raf;
  try {
    onPhase?.call(WebDavRestorePhase.downloading);
    await keepAlive.startKeepAlive('正在下载备份');
    keepAliveStarted = true;

    raf = await local.open(mode: FileMode.write);
    await client.downloadStream(
      cfg,
      fileName: fileName,
      onChunk: (chunk) => raf!.writeFrom(chunk),
      onProgress: (received, total) {
        onProgress?.call(received, total);
        if (total != null && total > 0) {
          final pct = ((received * 100) ~/ total).clamp(0, 100);
          if (pct != lastPercent) {
            lastPercent = pct;
            unawaited(keepAlive.updateKeepAlive(pct));
          }
        }
      },
    );
    await raf.flush();
    await raf.close();
    raf = null;

    onPhase?.call(WebDavRestorePhase.importing);
    return await importFromFile(db, local, fullReplace: fullReplace);
  } finally {
    if (raf != null) {
      try {
        await raf.close();
      } catch (_) {}
    }
    try {
      if (local.existsSync()) local.deleteSync();
    } catch (_) {}
    if (keepAliveStarted) {
      await keepAlive.stopKeepAlive(ready: false);
    }
  }
}
