/// WebDAV 手动备份端到端与设置页 Widget 测试。
///
/// 覆盖：
/// 1. 端到端：`uploadBackupToWebDav` 上传 `.findrpack` → 清空本机数据 →
///    `downloadAndImportFromWebDav` 全量恢复，验证数据与 API Key 还原且本机 WebDAV 配置/密码未被覆盖；
/// 2. Widget：`WebDavScreen` 手动填写配置 → 测试并保存 → 立即上传备份 → 读取云端列表 → 恢复备份；
/// 3. Widget：连接测试 401 失败展示错误与「仍然保存」逃生口。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:findr_app/platform/app_paths.dart';
import 'package:findr_app/platform/backup.dart';
import 'package:findr_app/platform/db.dart';
import 'package:findr_app/platform/runtime.dart';
import 'package:findr_app/platform/secure.dart';
import 'package:findr_app/platform/update_install.dart';
import 'package:findr_app/platform/webdav_backup.dart';
import 'package:findr_app/screens/settings/backup_screen.dart';
import 'package:findr_app/theme/tokens.dart';
import 'package:findr_core/findr_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// 内存假 WebDAV 服务器，支持 PROPFIND / MKCOL / PUT / GET / DELETE。
final class _FakeWebDavServer {
  final Map<String, Uint8List> files = <String, Uint8List>{};
  final Set<String> dirs = <String>{'/dav/'};
  bool failAuth = false;

  WebDavClient createClient() => WebDavClient(
    client: MockClient.streaming((req, bodyStream) async {
      if (failAuth) {
        return http.StreamedResponse(const Stream<List<int>>.empty(), 401);
      }
      final path = req.url.path;
      switch (req.method) {
        case 'PROPFIND':
          final depth = req.headers['depth'] ?? '0';
          final dirPath = path.endsWith('/') ? path : '$path/';
          if (!dirs.contains(dirPath)) {
            return http.StreamedResponse(const Stream<List<int>>.empty(), 404);
          }
          if (depth == '0') {
            return http.StreamedResponse(const Stream<List<int>>.empty(), 207);
          }
          final buf = StringBuffer('<?xml version="1.0" encoding="utf-8"?><d:multistatus xmlns:d="DAV:">');
          buf.write('<d:response><d:href>$dirPath</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop></d:propstat></d:response>');
          for (final entry in files.entries) {
            if (!entry.key.startsWith(dirPath)) continue;
            final rest = entry.key.substring(dirPath.length);
            if (rest.contains('/')) continue;
            buf.write(
              '<d:response><d:href>${entry.key}</d:href><d:propstat><d:prop>'
              '<d:getcontentlength>${entry.value.length}</d:getcontentlength>'
              '<d:getlastmodified>Tue, 08 Dec 2026 02:30:00 GMT</d:getlastmodified>'
              '</d:prop></d:propstat></d:response>',
            );
          }
          buf.write('</d:multistatus>');
          final bytes = buf.toString().codeUnits;
          return http.StreamedResponse(
            Stream<List<int>>.value(bytes),
            207,
            contentLength: bytes.length,
          );
        case 'MKCOL':
          final dirPath = path.endsWith('/') ? path : '$path/';
          dirs.add(dirPath);
          return http.StreamedResponse(const Stream<List<int>>.empty(), 201);
        case 'PUT':
          final bytes = await bodyStream.toBytes();
          files[path] = bytes;
          return http.StreamedResponse(const Stream<List<int>>.empty(), 201);
        case 'GET':
          final data = files[path];
          if (data == null) {
            return http.StreamedResponse(const Stream<List<int>>.empty(), 404);
          }
          return http.StreamedResponse(
            Stream<List<int>>.value(data),
            200,
            contentLength: data.length,
          );
        case 'DELETE':
          files.remove(path);
          return http.StreamedResponse(const Stream<List<int>>.empty(), 204);
        default:
          return http.StreamedResponse(const Stream<List<int>>.empty(), 405);
      }
    }),
  );
}

final class _NoopUpdatePlatform implements UpdatePlatform {
  @override
  Future<InstallOutcome> installApk(String path) async => InstallOutcome.unavailable;

  @override
  Future<void> openInstallSettings() async {}

  @override
  Future<void> startKeepAlive(String title) async {}

  @override
  Future<void> stopKeepAlive({required bool ready}) async {}

  @override
  Future<void> updateKeepAlive(int? percent) async {}
}

late Directory _root;

Future<void> _settle(WidgetTester tester, {int frames = 8}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }
}

/// 涉及真实磁盘文件 IO 的异步流程（流式打包 / 下载落盘）需要在真实异步区与 FakeAsync 之间交替推进。
Future<void> _waitUntil(
  WidgetTester tester,
  bool Function() condition, {
  int maxRounds = 40,
}) async {
  for (var i = 0; i < maxRounds; i++) {
    if (condition()) {
      await _settle(tester, frames: 3);
      return;
    }
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 25)));
    await tester.pump(const Duration(milliseconds: 30));
  }
  await _settle(tester, frames: 3);
}

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(
    finder,
    250,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.ensureVisible(finder);
  await _settle(tester, frames: 2);
  await tester.tap(finder);
  await _settle(tester);
}

void main() {
  setUp(() async {
    _root = await Directory.systemTemp.createTemp('findr_webdav_test_');
    AppPaths.initWith(_root);
  });

  tearDown(() {
    AppPaths.resetForTest();
    try {
      if (_root.existsSync()) _root.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('端到端：WebDAV 上传备份 → 清空本机 → 下载全量恢复，保留 WebDAV 配置与密码', () async {
    final server = _FakeWebDavServer();
    final client = server.createClient();
    final db = openAndMigrateDb();
    final apiKeys = MemoryApiKeyStore(<ApiKeySlot, String>{ApiKeySlot.llm: 'sk-llm-123'});
    final webdavPwd = MemoryWebDavPasswordStore('secret-dav-pwd');

    try {
      createDraft(
        db,
        const CaptureInput(source: SourceKind.text, text: '感冒药放在药箱第二层'),
        id: 'card_med',
      );
      const settings = WebDavSettings(
        url: 'https://dav.jianguoyun.com/dav/',
        username: 'user@example.com',
        remoteDir: 'findR',
        keepCount: 3,
      );
      writeWebDavSettings(db, settings);

      final outcome = await uploadBackupToWebDav(
        db: db,
        client: client,
        settings: settings,
        password: (await webdavPwd.read())!,
        version: '1.1.0',
        secrets: await collectApiSecrets(apiKeys),
        platform: _NoopUpdatePlatform(),
      );

      expect(outcome.report.cards, 1);
      expect(server.files.keys, contains('/dav/findR/${outcome.fileName}'));
      expect(readWebDavSettings(db)?.lastBackupAt, isNotNull);

      // 模拟新设备或清空本机业务数据与 API Key（WebDAV 连接与密码留在本机）
      clearAllUserData(db);
      await apiKeys.write(ApiKeySlot.llm, null);
      expect(readAllCards(db), isEmpty);

      final res = await downloadAndImportFromWebDav(
        db: db,
        client: client,
        settings: readWebDavSettings(db)!,
        password: (await webdavPwd.read())!,
        fileName: outcome.fileName,
        fullReplace: true,
        platform: _NoopUpdatePlatform(),
      );
      final restoredKeys = await restoreApiSecrets(apiKeys, res.apiKeys);

      expect(restoredKeys.restored, 1);
      expect(await apiKeys.read(ApiKeySlot.llm), 'sk-llm-123');
      expect(readAllCards(db).map((c) => c.id), contains('card_med'));
      // 本机 WebDAV 配置与密码不受全量导入影响
      expect(readWebDavSettings(db)?.username, 'user@example.com');
      expect(await webdavPwd.read(), 'secret-dav-pwd');
    } finally {
      db.close();
    }
  });

  testWidgets('BackupScreen 切换到 WebDAV：配置测试通过 → 上传备份 → 读取云端列表 → 恢复', (tester) async {
    final server = _FakeWebDavServer();
    final apiKeys = MemoryApiKeyStore();
    final webdavPwd = MemoryWebDavPasswordStore();

    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await _settle(tester, frames: 2);
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          apiKeyStoreProvider.overrideWithValue(apiKeys),
          webDavPasswordStoreProvider.overrideWithValue(webdavPwd),
          webDavClientProvider.overrideWithValue(server.createClient()),
        ],
        child: MaterialApp(
          theme: buildFindrTheme(Brightness.dark),
          home: const BackupScreen(),
        ),
      ),
    );
    await _settle(tester);

    // 默认在「本地」标签，切到「WebDAV」标签无需跳转二级页
    expect(find.text('导出并分享'), findsOneWidget);
    await tester.tap(find.text('WebDAV'));
    await _settle(tester, frames: 4);

    // 未配置时不显示冗余的「服务器配置 / 未配置」标题
    expect(find.text('服务器配置'), findsNothing);
    expect(find.text('未配置'), findsNothing);

    // 填服务器地址、用户名与密码
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'https://dav.example.com/dav/');
    await tester.enterText(fields.at(1), 'demo@example.com');
    await tester.enterText(fields.at(2), 'my-app-pass');
    await _settle(tester, frames: 2);

    // 滚动并点「测试并保存」
    await _tapVisible(tester, find.text('测试并保存'));

    expect(await webdavPwd.read(), 'my-app-pass');
    expect(find.text('立即上传备份'), findsOneWidget);

    // 点「立即上传备份」（含真实磁盘打包 + 流式上传，并自动同步云端列表）
    await _tapVisible(tester, find.text('立即上传备份'));
    await _waitUntil(
      tester,
      () =>
          server.files.isNotEmpty &&
          find.text('立即上传备份').evaluate().isNotEmpty &&
          find.text('恢复').evaluate().isNotEmpty,
    );
    expect(server.files, isNotEmpty);
    expect(find.text('刷新云端列表'), findsOneWidget);
    expect(find.text('恢复'), findsOneWidget);

    // 点「恢复」完成增量导入（含真实磁盘下载 + 流式导入）
    await _tapVisible(tester, find.text('恢复'));
    await _waitUntil(tester, () => find.textContaining('导入完成 · 备份来自').evaluate().isNotEmpty);
    expect(find.textContaining('导入完成 · 备份来自'), findsOneWidget);
  });

  test('backupStamp 精确到秒：同一分钟内不同秒生成不同文件名，避免覆盖同名文件', () {
    final a = backupStamp(DateTime(2026, 12, 8, 22, 54, 1));
    final b = backupStamp(DateTime(2026, 12, 8, 22, 54, 18));
    expect(a, '20261208-225401');
    expect(b, '20261208-225418');
    expect(a, isNot(equals(b)));
  });

  testWidgets('BackupScreen WebDAV：认证失败展示错误与「仍然保存」逃生口', (tester) async {
    final server = _FakeWebDavServer()..failAuth = true;
    final webdavPwd = MemoryWebDavPasswordStore();

    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await _settle(tester, frames: 2);
    });

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          apiKeyStoreProvider.overrideWithValue(MemoryApiKeyStore()),
          webDavPasswordStoreProvider.overrideWithValue(webdavPwd),
          webDavClientProvider.overrideWithValue(server.createClient()),
        ],
        child: MaterialApp(
          theme: buildFindrTheme(Brightness.dark),
          home: const BackupScreen(initialChannel: BackupChannel.webdav),
        ),
      ),
    );
    await _settle(tester);

    final fields = find.byType(TextField);
    // 格式不合法（缺少协议头）时只提示错误，不误亮「仍然保存」
    await tester.enterText(fields.at(0), 'dav.example.com');
    await _tapVisible(tester, find.text('测试并保存'));
    expect(find.text('仍然保存'), findsNothing);

    await tester.enterText(fields.at(0), 'https://dav.example.com/dav/');
    await tester.enterText(fields.at(1), 'bad@example.com');
    await tester.enterText(fields.at(2), 'wrong');

    await _tapVisible(tester, find.text('测试并保存'));

    expect(find.text('连接失败'), findsOneWidget);
    expect(find.text('仍然保存'), findsOneWidget);

    // 点「仍然保存」仍可落盘配置
    await _tapVisible(tester, find.text('仍然保存'));

    expect(await webdavPwd.read(), 'wrong');
    expect(find.text('立即上传备份'), findsOneWidget);
  });
}
