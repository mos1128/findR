/// WebDAV 协议层与设备本地设置隔离单元测试。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:findr_core/findr_core.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import 'helpers.dart';

final class _MemoryMediaStore implements MediaStorePort, ResettableMediaStore {
  final Map<String, Uint8List> _files = <String, Uint8List>{};

  @override
  FutureOr<Uint8List?> read(String relPath) => _files[relPath];

  @override
  FutureOr<void> write(String relPath, Uint8List data) {
    _files[relPath] = data;
  }

  @override
  FutureOr<bool> Function(String relPath)? get exists => _files.containsKey;

  @override
  FutureOr<void> reset() {
    _files.clear();
  }
}

void main() {
  group('URL 与路径规范化', () {
    test('规范化基础 URL 保证结尾带斜杠', () {
      expect(
        normalizeWebDavBaseUri('https://dav.jianguoyun.com/dav').toString(),
        'https://dav.jianguoyun.com/dav/',
      );
      expect(
        normalizeWebDavBaseUri('  http://192.168.1.10:5244/dav/  ').toString(),
        'http://192.168.1.10:5244/dav/',
      );
    });

    test('拒绝非法协议与路径穿越', () {
      expect(() => normalizeWebDavBaseUri(''), throwsA(isA<WebDavException>()));
      expect(() => normalizeWebDavBaseUri('ftp://example.com'), throwsA(isA<WebDavException>()));
      expect(() => normalizeWebDavDirSegments('findR/../secret'), throwsA(isA<WebDavException>()));
    });

    test('支持多级与中文目录编码', () {
      final base = normalizeWebDavBaseUri('https://dav.example.com/dav');
      final segs = normalizeWebDavDirSegments('/备份/findR/');
      expect(segs, <String>['备份', 'findR']);
      expect(
        resolveWebDavFileUri(base, segs, 'findr-20261208-1030.findrpack').toString(),
        'https://dav.example.com/dav/%E5%A4%87%E4%BB%BD/findR/findr-20261208-1030.findrpack',
      );
    });
  });

  group('PROPFIND XML 解析', () {
    test('兼容多种命名空间前缀，跳过目录并正确解码文件名与时间', () {
      const xml = '''
<?xml version="1.0" encoding="utf-8"?>
<D:multistatus xmlns:D="DAV:" xmlns:lp1="DAV:">
  <D:response>
    <D:href>/dav/findR/</D:href>
    <D:propstat>
      <D:prop>
        <D:resourcetype><D:collection/></D:resourcetype>
      </D:prop>
    </D:propstat>
  </D:response>
  <d:response xmlns:d="DAV:">
    <d:href>/dav/findR/subdir</d:href>
    <d:propstat>
      <d:prop>
        <d:resourcetype><d:collection /></d:resourcetype>
      </d:prop>
    </d:propstat>
  </d:response>
  <response>
    <href>/dav/findR/findr-20261208-1030.findrpack</href>
    <propstat>
      <prop>
        <getcontentlength>4096</getcontentlength>
        <getlastmodified>Tue, 08 Dec 2026 02:30:00 GMT</getlastmodified>
        <resourcetype/>
      </prop>
    </propstat>
  </response>
  <D:response>
    <D:href>https://dav.example.com/dav/findR/%E6%89%8B%E5%8A%A8%261.findrpack</D:href>
    <D:propstat>
      <D:prop>
        <lp1:getcontentlength>2048</lp1:getcontentlength>
        <lp1:getlastmodified>2026-12-07T08:00:00Z</lp1:getlastmodified>
      </D:prop>
    </D:propstat>
  </D:response>
</D:multistatus>
''';

      final files = parseWebDavMultistatus(xml);
      expect(files, hasLength(2));
      expect(files[0].name, 'findr-20261208-1030.findrpack');
      expect(files[0].size, 4096);
      expect(files[0].modifiedAt, DateTime.utc(2026, 12, 8, 2, 30, 0));

      expect(files[1].name, '手动&1.findrpack');
      expect(files[1].size, 2048);
      expect(files[1].modifiedAt, DateTime.utc(2026, 12, 7, 8, 0, 0));
    });
  });

  group('WebDavClient 协议行为', () {
    const cfg = WebDavConfig(
      url: 'https://dav.example.com/dav',
      username: 'alice',
      password: 'app-password',
      remoteDir: 'backups/findR',
    );

    test('testConnection 校验 Basic 鉴权并逐级创建缺失目录', () async {
      final calls = <String>[];
      final expectedAuth = 'Basic ${base64Encode(utf8.encode('alice:app-password'))}';
      final mock = MockClient((req) async {
        expect(req.headers['authorization'], expectedAuth);
        calls.add('${req.method} ${req.url.path}');
        if (req.method == 'PROPFIND' && req.url.path == '/dav/') {
          return http.Response('', 207);
        }
        if (req.method == 'PROPFIND' &&
            (req.url.path == '/dav/backups/findR/' || req.url.path == '/dav/backups/')) {
          return http.Response('', 404);
        }
        if (req.method == 'MKCOL') {
          return http.Response('', 201);
        }
        return http.Response('', 500);
      });

      final client = WebDavClient(client: mock);
      await client.testConnection(cfg);

      expect(calls, <String>[
        'PROPFIND /dav/',
        'PROPFIND /dav/backups/findR/',
        'PROPFIND /dav/backups/',
        'MKCOL /dav/backups/',
        'MKCOL /dav/backups/findR/',
      ]);
    });

    test('401 认证失败抛出清晰错误', () async {
      final mock = MockClient((_) async => http.Response('Unauthorized', 401));
      final client = WebDavClient(client: mock);

      await expectLater(
        () => client.testConnection(cfg),
        throwsA(
          isA<WebDavException>()
              .having((e) => e.statusCode, 'statusCode', 401)
              .having((e) => e.message, 'message', contains('认证失败')),
        ),
      );
    });

    test('uploadStream 支持同源 307 重定向重放流并回报进度', () async {
      final payload = Uint8List.fromList(List<int>.generate(1024, (i) => i % 256));
      Uint8List? uploaded;
      var putAttempts = 0;

      final mock = MockClient.streaming((req, bodyStream) async {
        if (req.method == 'PROPFIND') {
          return http.StreamedResponse(const Stream<List<int>>.empty(), 207);
        }
        if (req.method == 'PUT') {
          putAttempts++;
          final bytes = await bodyStream.toBytes();
          if (putAttempts == 1) {
            return http.StreamedResponse(
              const Stream<List<int>>.empty(),
              307,
              headers: const <String, String>{
                'location': 'https://dav.example.com/dav2/backups/findR/a.findrpack',
              },
            );
          }
          expect(req.headers['authorization'], isNotNull);
          uploaded = bytes;
          return http.StreamedResponse(const Stream<List<int>>.empty(), 201);
        }
        return http.StreamedResponse(const Stream<List<int>>.empty(), 500);
      });

      final progress = <int>[];
      final client = WebDavClient(client: mock);
      await client.uploadStream(
        cfg,
        fileName: 'a.findrpack',
        openStream: () => Stream<List<int>>.fromIterable(<List<int>>[
          payload.sublist(0, 512),
          payload.sublist(512),
        ]),
        contentLength: payload.length,
        onProgress: (sent, total) {
          expect(total, payload.length);
          progress.add(sent);
        },
      );

      expect(putAttempts, 2);
      expect(uploaded, payload);
      expect(progress, containsAll(<int>[512, 1024]));
    });

    test('listBackups 过滤非 .findrpack 文件并按修改时间降序，pruneOldBackups 只删自动命名旧包', () async {
      const xml = '''
<d:multistatus xmlns:d="DAV:">
  <d:response>
    <d:href>/dav/backups/findR/readme.txt</d:href>
    <d:propstat><d:prop><d:getcontentlength>10</d:getcontentlength></d:prop></d:propstat>
  </d:response>
  <d:response>
    <d:href>/dav/backups/findR/findr-20261201-0800.findrpack</d:href>
    <d:propstat><d:prop>
      <d:getcontentlength>100</d:getcontentlength>
      <d:getlastmodified>Tue, 01 Dec 2026 00:00:00 GMT</d:getlastmodified>
    </d:prop></d:propstat>
  </d:response>
  <d:response>
    <d:href>/dav/backups/findR/findr-20261203-0800.findrpack</d:href>
    <d:propstat><d:prop>
      <d:getcontentlength>300</d:getcontentlength>
      <d:getlastmodified>Thu, 03 Dec 2026 00:00:00 GMT</d:getlastmodified>
    </d:prop></d:propstat>
  </d:response>
  <d:response>
    <d:href>/dav/backups/findR/findr-20261202-0800.findrpack</d:href>
    <d:propstat><d:prop>
      <d:getcontentlength>200</d:getcontentlength>
      <d:getlastmodified>Wed, 02 Dec 2026 00:00:00 GMT</d:getlastmodified>
    </d:prop></d:propstat>
  </d:response>
  <d:response>
    <d:href>/dav/backups/findR/manual-keep.findrpack</d:href>
    <d:propstat><d:prop>
      <d:getcontentlength>50</d:getcontentlength>
      <d:getlastmodified>Mon, 30 Nov 2026 00:00:00 GMT</d:getlastmodified>
    </d:prop></d:propstat>
  </d:response>
</d:multistatus>
''';
      final deleted = <String>[];
      final mock = MockClient((req) async {
        if (req.method == 'PROPFIND') {
          return http.Response(xml, 207);
        }
        if (req.method == 'DELETE') {
          deleted.add(req.url.pathSegments.last);
          return http.Response('', 204);
        }
        return http.Response('', 500);
      });

      final client = WebDavClient(client: mock);
      final files = await client.listBackups(cfg);
      expect(files.map((f) => f.name).toList(), <String>[
        'findr-20261203-0800.findrpack',
        'findr-20261202-0800.findrpack',
        'findr-20261201-0800.findrpack',
        'manual-keep.findrpack',
      ]);

      final pruned = await client.pruneOldBackups(cfg, keepCount: 2);
      expect(pruned, 1);
      expect(deleted, <String>['findr-20261201-0800.findrpack']);
    });
  });

  group('WebDavSettings 设备本地隔离', () {
    test('备份导出不包含 webdav 设置，全量导入保留本机 webdav 设置', () async {
      final dbA = makeDb();
      final dbB = makeDb();
      try {
        writeWebDavSettings(
          dbA,
          const WebDavSettings(
            url: 'https://dav-a.example.com/dav/',
            username: 'userA',
            remoteDir: 'findR-A',
            keepCount: 3,
          ),
        );
        final mediaA = _MemoryMediaStore();
        final exported = await exportBackup(
          BackupDeps(db: dbA, media: mediaA),
          now: testNow,
        );

        writeWebDavSettings(
          dbB,
          const WebDavSettings(
            url: 'https://dav-b.example.com/dav/',
            username: 'userB',
            remoteDir: 'findR-B',
            keepCount: 10,
          ),
        );
        final mediaB = _MemoryMediaStore();
        await importBackup(
          BackupDeps(db: dbB, media: mediaB),
          exported.bytes,
          fullReplace: true,
        );

        final after = readWebDavSettings(dbB);
        expect(after, isNotNull);
        expect(after!.url, 'https://dav-b.example.com/dav/');
        expect(after.username, 'userB');
        expect(after.remoteDir, 'findR-B');
        expect(after.keepCount, 10);
      } finally {
        dbA.close();
        dbB.close();
      }
    });
  });
}
