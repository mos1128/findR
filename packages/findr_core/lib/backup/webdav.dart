/// WebDAV 手动备份协议层（纯 Dart，零 Flutter / dart:io 依赖）。
///
/// 只依赖 `package:http`：通过注入 `http.Client` 即可完整单测，
/// 涵盖连接检测、逐级建目录（`MKCOL`）、列远端备份（`PROPFIND`）、
/// 流式上传（`PUT`）、流式下载（`GET`）、删除（`DELETE`）与旧备份清理。
///
/// 兼容性处理：
/// - 所有请求禁用 `package:http` 默认重定向，改为手动跟进最多 3 次 301/302/307/308，
///   保留方法名与同源 `Authorization` 头（坚果云 / Alist / Nginx 反代常见尾部 `/` 跳转）；
/// - `PROPFIND` XML 解析不绑定命名空间前缀（`D:` / `d:` / `lp1:` / 无前缀全兼容）；
/// - 流式上传通过工厂闭包 `openStream` 供重定向重放，避免大包整块进内存。
library;

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

const String _userAgent = 'findr-app';
const int _maxRedirects = 3;
const Duration _defaultMetaTimeout = Duration(seconds: 20);
const Duration _defaultTransferTimeout = Duration(minutes: 10);

const String _propfindBody =
    '<?xml version="1.0" encoding="utf-8"?>'
    '<d:propfind xmlns:d="DAV:">'
    '<d:prop>'
    '<d:displayname/>'
    '<d:getcontentlength/>'
    '<d:getlastmodified/>'
    '<d:resourcetype/>'
    '</d:prop>'
    '</d:propfind>';

/// WebDAV 运行时连接配置（含密码，不落库）。
final class WebDavConfig {
  const WebDavConfig({
    required this.url,
    required this.username,
    required this.password,
    this.remoteDir = 'findR',
  });

  final String url;
  final String username;
  final String password;
  final String remoteDir;
}

/// 远端备份文件条目。
final class WebDavRemoteFile {
  const WebDavRemoteFile({
    required this.name,
    required this.href,
    this.size,
    this.modifiedAt,
  });

  final String name;
  final String href;
  final int? size;
  final DateTime? modifiedAt;
}

/// WebDAV 协议或网络错误，[message] 已经是可直接展示给用户的书面原因。
final class WebDavException implements Exception {
  const WebDavException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => message;
}

/// 规范化 WebDAV 基础地址（只允许 http / https，保证末尾带 `/`）。
Uri normalizeWebDavBaseUri(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) {
    throw const WebDavException('请填写 WebDAV 服务器地址');
  }
  final uri = Uri.tryParse(trimmed);
  if (uri == null || !uri.hasAuthority || (uri.scheme != 'http' && uri.scheme != 'https')) {
    throw const WebDavException('服务器地址格式无效，请以 http:// 或 https:// 开头');
  }
  final normalizedPath = uri.path.isEmpty
      ? '/'
      : (uri.path.endsWith('/') ? uri.path : '${uri.path}/');
  return uri.replace(path: normalizedPath, query: null, fragment: null);
}

/// 将远端相对目录切分为安全路径段（去首尾斜杠，拒绝 `..`）。
List<String> normalizeWebDavDirSegments(String raw) {
  final parts = raw.trim().replaceAll(r'\', '/').split('/');
  final out = <String>[];
  for (final p in parts) {
    final seg = p.trim();
    if (seg.isEmpty || seg == '.') continue;
    if (seg == '..') {
      throw const WebDavException('远端目录不能包含上级路径（..）');
    }
    out.add(seg);
  }
  return out;
}

/// 拼出集合（目录）URI，末尾恒带 `/`。
Uri resolveWebDavDirUri(Uri baseUri, List<String> dirSegments) {
  if (dirSegments.isEmpty) return baseUri;
  final encoded = dirSegments.map(Uri.encodeComponent).join('/');
  final basePath = baseUri.path.endsWith('/') ? baseUri.path : '${baseUri.path}/';
  return baseUri.replace(path: '$basePath$encoded/');
}

/// 拼出文件 URI。
Uri resolveWebDavFileUri(Uri baseUri, List<String> dirSegments, String fileName) {
  final cleanName = fileName.trim();
  if (cleanName.isEmpty || cleanName.contains('/') || cleanName.contains(r'\') || cleanName == '..') {
    throw const WebDavException('远端文件名无效');
  }
  final dirUri = resolveWebDavDirUri(baseUri, dirSegments);
  return dirUri.replace(path: '${dirUri.path}${Uri.encodeComponent(cleanName)}');
}

/// WebDAV 客户端。
final class WebDavClient {
  WebDavClient({
    this.client,
    this.metaTimeout = _defaultMetaTimeout,
    this.transferTimeout = _defaultTransferTimeout,
  });

  final http.Client? client;
  final Duration metaTimeout;
  final Duration transferTimeout;

  Future<T> _withClient<T>(Future<T> Function(http.Client c) fn) async {
    final external = client;
    if (external != null) return fn(external);
    final own = http.Client();
    try {
      return await fn(own);
    } finally {
      own.close();
    }
  }

  Map<String, String> _baseHeaders(WebDavConfig cfg, {bool includeAuth = true}) {
    final headers = <String, String>{'User-Agent': _userAgent};
    if (includeAuth && (cfg.username.isNotEmpty || cfg.password.isNotEmpty)) {
      final raw = utf8.encode('${cfg.username}:${cfg.password}');
      headers['Authorization'] = 'Basic ${base64Encode(raw)}';
    }
    return headers;
  }

  /// 测试连接并确保目标目录可访问（不存在时尝试逐级创建，借此一并校验写权限）。
  Future<void> testConnection(WebDavConfig cfg) => _withClient((client) async {
    final baseUri = normalizeWebDavBaseUri(cfg.url);
    final segments = normalizeWebDavDirSegments(cfg.remoteDir);

    // 先检查基础路径可达且鉴权通过
    final baseRes = await _sendMeta(
      client,
      cfg,
      method: 'PROPFIND',
      uri: baseUri,
      extraHeaders: const <String, String>{
        'Depth': '0',
        'Content-Type': 'application/xml; charset=utf-8',
      },
      body: _propfindBody,
    );
    if (baseRes.statusCode == 401 || baseRes.statusCode == 403) {
      throw _statusError('连接失败', baseRes.statusCode);
    }
    if (baseRes.statusCode == 404) {
      throw const WebDavException('服务器地址不存在（HTTP 404）', statusCode: 404);
    }
    if (baseRes.statusCode != 207 && (baseRes.statusCode < 200 || baseRes.statusCode >= 300)) {
      throw _statusError('连接失败', baseRes.statusCode);
    }

    if (segments.isNotEmpty) {
      await _ensureDirInternal(client, cfg, baseUri, segments);
    }
  });

  /// 确保远端目录存在；按层级检查并在缺失时发送 `MKCOL`。
  Future<void> ensureDir(WebDavConfig cfg) => _withClient((client) async {
    final baseUri = normalizeWebDavBaseUri(cfg.url);
    final segments = normalizeWebDavDirSegments(cfg.remoteDir);
    if (segments.isEmpty) return;
    await _ensureDirInternal(client, cfg, baseUri, segments);
  });

  Future<void> _ensureDirInternal(
    http.Client client,
    WebDavConfig cfg,
    Uri baseUri,
    List<String> segments,
  ) async {
    // 先直接查最深层目录：绝大多数情况下目录已经存在，只需 1 次请求（对坚果云友好）
    final targetUri = resolveWebDavDirUri(baseUri, segments);
    final check = await _sendMeta(
      client,
      cfg,
      method: 'PROPFIND',
      uri: targetUri,
      extraHeaders: const <String, String>{
        'Depth': '0',
        'Content-Type': 'application/xml; charset=utf-8',
      },
      body: _propfindBody,
    );
    if (check.statusCode == 207 || (check.statusCode >= 200 && check.statusCode < 300)) {
      return;
    }
    if (check.statusCode == 401 || check.statusCode == 403) {
      throw _statusError('无法访问远端目录', check.statusCode);
    }
    if (check.statusCode != 404) {
      throw _statusError('无法检查远端目录', check.statusCode);
    }

    // 逐级创建缺失目录：多级路径先检查中间层是否已存在，避免对只读父目录误发 MKCOL 报 403
    for (var i = 1; i <= segments.length; i++) {
      final subUri = resolveWebDavDirUri(baseUri, segments.sublist(0, i));
      if (i < segments.length) {
        final subCheck = await _sendMeta(
          client,
          cfg,
          method: 'PROPFIND',
          uri: subUri,
          extraHeaders: const <String, String>{
            'Depth': '0',
            'Content-Type': 'application/xml; charset=utf-8',
          },
          body: _propfindBody,
        );
        if (subCheck.statusCode == 207 ||
            (subCheck.statusCode >= 200 && subCheck.statusCode < 300)) {
          continue;
        }
        if (subCheck.statusCode != 404) {
          throw _statusError('无法检查远端目录', subCheck.statusCode);
        }
      }
      final mk = await _sendMeta(client, cfg, method: 'MKCOL', uri: subUri);
      // 201 Created / 200 OK / 204 No Content / 405 Method Not Allowed（部分服务端对已存在目录返回 405）
      if (mk.statusCode == 201 ||
          mk.statusCode == 200 ||
          mk.statusCode == 204 ||
          mk.statusCode == 405) {
        continue;
      }
      if (mk.statusCode == 409) {
        throw const WebDavException('无法创建远端目录：上级目录不存在（HTTP 409）', statusCode: 409);
      }
      throw _statusError('创建远端目录失败', mk.statusCode);
    }
  }

  /// 列出远端目录下的 `.findrpack` 备份文件（按时间降序，缺失时间则按文件名降序）。
  ///
  /// 远端目录尚不存在（404）时返回空列表。
  Future<List<WebDavRemoteFile>> listBackups(WebDavConfig cfg) => _withClient((client) async {
    final baseUri = normalizeWebDavBaseUri(cfg.url);
    final segments = normalizeWebDavDirSegments(cfg.remoteDir);
    final dirUri = resolveWebDavDirUri(baseUri, segments);

    final res = await _sendMeta(
      client,
      cfg,
      method: 'PROPFIND',
      uri: dirUri,
      extraHeaders: const <String, String>{
        'Depth': '1',
        'Content-Type': 'application/xml; charset=utf-8',
      },
      body: _propfindBody,
    );
    if (res.statusCode == 404) return const <WebDavRemoteFile>[];
    if (res.statusCode != 207 && (res.statusCode < 200 || res.statusCode >= 300)) {
      throw _statusError('获取云端备份列表失败', res.statusCode);
    }

    final xml = utf8.decode(res.bodyBytes, allowMalformed: true);
    final files = parseWebDavMultistatus(xml)
        .where((f) => f.name.toLowerCase().endsWith('.findrpack'))
        .toList();
    files.sort((a, b) {
      final at = a.modifiedAt;
      final bt = b.modifiedAt;
      if (at != null && bt != null) {
        final cmp = bt.compareTo(at);
        if (cmp != 0) return cmp;
      }
      return b.name.compareTo(a.name);
    });
    return files;
  });

  /// 流式上传一个备份文件到远端目录（自动确保目录存在）。
  ///
  /// [openStream] 在需要跟随重定向时可被再次调用以重新打开字节流。
  Future<void> uploadStream(
    WebDavConfig cfg, {
    required String fileName,
    required Stream<List<int>> Function() openStream,
    required int contentLength,
    void Function(int sent, int total)? onProgress,
  }) => _withClient((client) async {
    final baseUri = normalizeWebDavBaseUri(cfg.url);
    final segments = normalizeWebDavDirSegments(cfg.remoteDir);
    if (segments.isNotEmpty) {
      await _ensureDirInternal(client, cfg, baseUri, segments);
    }
    var targetUri = resolveWebDavFileUri(baseUri, segments, fileName);

    for (var hop = 0; hop <= _maxRedirects; hop++) {
      final includeAuth = _sameOrigin(baseUri, targetUri);
      final req = http.StreamedRequest('PUT', targetUri)
        ..followRedirects = false
        ..contentLength = contentLength
        ..headers.addAll(_baseHeaders(cfg, includeAuth: includeAuth))
        ..headers['Content-Type'] = 'application/octet-stream';

      final responseFuture = client.send(req).timeout(transferTimeout);
      var sent = 0;
      try {
        await for (final chunk in openStream()) {
          req.sink.add(chunk);
          sent += chunk.length;
          onProgress?.call(sent, contentLength);
        }
        await req.sink.close();
      } catch (e) {
        // 源流读取失败时尽快通知 sink 并消费响应 Future，避免未捕获异常
        try {
          await req.sink.close();
        } catch (_) {}
        unawaited(responseFuture.then((r) => r.stream.drain<void>()).catchError((_) {}));
        throw WebDavException('读取本地备份文件失败：$e');
      }

      final http.StreamedResponse res;
      try {
        res = await responseFuture;
      } on TimeoutException {
        throw const WebDavException('上传超时，请检查网络连接');
      } catch (e) {
        throw WebDavException('无法连接到 WebDAV 服务器：$e');
      }
      await res.stream.drain<void>();

      final redirect = _redirectTarget(targetUri, res.statusCode, res.headers['location']);
      if (redirect != null) {
        if (hop == _maxRedirects) {
          throw const WebDavException('上传失败：重定向次数过多');
        }
        targetUri = redirect;
        continue;
      }

      if (res.statusCode >= 200 && res.statusCode < 300) {
        return;
      }
      throw _statusError('上传备份失败', res.statusCode);
    }
  });

  /// 流式下载远端备份文件，按块回调 [onChunk]。
  Future<void> downloadStream(
    WebDavConfig cfg, {
    required String fileName,
    required Future<void> Function(List<int> chunk) onChunk,
    void Function(int received, int? total)? onProgress,
  }) => _withClient((client) async {
    final baseUri = normalizeWebDavBaseUri(cfg.url);
    final segments = normalizeWebDavDirSegments(cfg.remoteDir);
    var targetUri = resolveWebDavFileUri(baseUri, segments, fileName);

    for (var hop = 0; hop <= _maxRedirects; hop++) {
      final includeAuth = _sameOrigin(baseUri, targetUri);
      final req = http.Request('GET', targetUri)
        ..followRedirects = false
        ..headers.addAll(_baseHeaders(cfg, includeAuth: includeAuth));

      final http.StreamedResponse res;
      try {
        res = await client.send(req).timeout(transferTimeout);
      } on TimeoutException {
        throw const WebDavException('下载超时，请检查网络连接');
      } catch (e) {
        throw WebDavException('无法连接到 WebDAV 服务器：$e');
      }

      final redirect = _redirectTarget(targetUri, res.statusCode, res.headers['location']);
      if (redirect != null) {
        await res.stream.drain<void>();
        if (hop == _maxRedirects) {
          throw const WebDavException('下载失败：重定向次数过多');
        }
        targetUri = redirect;
        continue;
      }

      if (res.statusCode < 200 || res.statusCode >= 300) {
        await res.stream.drain<void>();
        throw _statusError('下载备份失败', res.statusCode);
      }

      final total = res.contentLength != null && res.contentLength! > 0
          ? res.contentLength
          : null;
      var received = 0;
      try {
        await for (final chunk in res.stream.timeout(transferTimeout)) {
          await onChunk(chunk);
          received += chunk.length;
          onProgress?.call(received, total);
        }
      } on TimeoutException {
        throw const WebDavException('下载中断：传输超时');
      } catch (e) {
        if (e is WebDavException) rethrow;
        throw WebDavException('下载备份失败：$e');
      }
      return;
    }
  });

  /// 删除远端单个文件（404 视为已不存在）。
  Future<void> deleteFile(WebDavConfig cfg, String fileName) => _withClient((client) async {
    final baseUri = normalizeWebDavBaseUri(cfg.url);
    final segments = normalizeWebDavDirSegments(cfg.remoteDir);
    final fileUri = resolveWebDavFileUri(baseUri, segments, fileName);

    final res = await _sendMeta(client, cfg, method: 'DELETE', uri: fileUri);
    if (res.statusCode == 404 || (res.statusCode >= 200 && res.statusCode < 300)) {
      return;
    }
    throw _statusError('删除云端备份失败', res.statusCode);
  });

  /// 清理远端多余的自动命名旧备份（只清理 `findr-*.findrpack`，保留最近 [keepCount] 份）。
  ///
  /// 返回实际删除的份数；单份删除失败不影响其余删除，也不让整次上传失败。
  Future<int> pruneOldBackups(WebDavConfig cfg, {required int keepCount}) async {
    if (keepCount <= 0) return 0;
    final all = await listBackups(cfg);
    final managed = all
        .where((f) => f.name.startsWith('findr-') && f.name.endsWith('.findrpack'))
        .toList();
    if (managed.length <= keepCount) return 0;

    var deleted = 0;
    for (final stale in managed.skip(keepCount)) {
      try {
        await deleteFile(cfg, stale.name);
        deleted++;
      } catch (_) {
        // 清理旧包失败不阻断本次上传
      }
    }
    return deleted;
  }

  Future<http.Response> _sendMeta(
    http.Client client,
    WebDavConfig cfg, {
    required String method,
    required Uri uri,
    Map<String, String> extraHeaders = const <String, String>{},
    String? body,
  }) async {
    final baseUri = normalizeWebDavBaseUri(cfg.url);
    var current = uri;
    for (var hop = 0; hop <= _maxRedirects; hop++) {
      final includeAuth = _sameOrigin(baseUri, current);
      final req = http.Request(method, current)
        ..followRedirects = false
        ..headers.addAll(_baseHeaders(cfg, includeAuth: includeAuth))
        ..headers.addAll(extraHeaders);
      if (body != null) req.body = body;

      final http.StreamedResponse streamed;
      try {
        streamed = await client.send(req).timeout(metaTimeout);
      } on TimeoutException {
        throw const WebDavException('连接 WebDAV 服务器超时');
      } catch (e) {
        throw WebDavException('无法连接到 WebDAV 服务器：$e');
      }
      final res = await http.Response.fromStream(streamed);
      final redirect = _redirectTarget(current, res.statusCode, res.headers['location']);
      if (redirect != null) {
        if (hop == _maxRedirects) {
          throw const WebDavException('请求失败：重定向次数过多');
        }
        current = redirect;
        continue;
      }
      return res;
    }
    throw const WebDavException('请求失败：重定向次数过多');
  }
}

bool _sameOrigin(Uri a, Uri b) =>
    a.scheme == b.scheme && a.host.toLowerCase() == b.host.toLowerCase() && a.port == b.port;

Uri? _redirectTarget(Uri current, int statusCode, String? location) {
  if (location == null || location.isEmpty) return null;
  if (statusCode != 301 &&
      statusCode != 302 &&
      statusCode != 303 &&
      statusCode != 307 &&
      statusCode != 308) {
    return null;
  }
  return current.resolve(location);
}

WebDavException _statusError(String action, int code) => switch (code) {
  401 || 403 => WebDavException('$action：认证失败，请检查账号或应用密码（HTTP $code）', statusCode: code),
  404 => WebDavException('$action：远端路径不存在（HTTP 404）', statusCode: code),
  405 => WebDavException('$action：服务端不支持当前操作（HTTP 405）', statusCode: code),
  409 => WebDavException('$action：上级目录不存在（HTTP 409）', statusCode: code),
  429 => WebDavException('$action：请求过于频繁，请稍后重试（HTTP 429）', statusCode: code),
  507 => WebDavException('$action：云端存储空间不足（HTTP 507）', statusCode: code),
  >= 500 => WebDavException('$action：服务端异常（HTTP $code）', statusCode: code),
  _ => WebDavException('$action（HTTP $code）', statusCode: code),
};

// ─────────────────────────────────────────────────────────────
// PROPFIND Multistatus XML 解析（无外部依赖，命名空间前缀无关）
// ─────────────────────────────────────────────────────────────

final RegExp _responseTagRe = RegExp(
  r'<(?:[A-Za-z_][\w.-]*:)?response(?:\s[^>]*)?>([\s\S]*?)</(?:[A-Za-z_][\w.-]*:)?response>',
  caseSensitive: false,
);

final RegExp _collectionTagRe = RegExp(
  r'<(?:[A-Za-z_][\w.-]*:)?collection(?:\s[^>]*)?/?>',
  caseSensitive: false,
);

/// 解析 WebDAV `PROPFIND` 返回的 `multistatus` XML，提取非目录文件列表。
List<WebDavRemoteFile> parseWebDavMultistatus(String xml) {
  final out = <WebDavRemoteFile>[];
  for (final m in _responseTagRe.allMatches(xml)) {
    final block = m.group(1) ?? '';
    final rawHref = _extractTagText(block, 'href');
    if (rawHref == null || rawHref.isEmpty) continue;
    final href = _unescapeXml(rawHref).trim();

    // 跳过集合（目录本身或子目录）
    final resourceType = _extractTagText(block, 'resourcetype');
    if (resourceType != null && _collectionTagRe.hasMatch(resourceType)) continue;
    if (href.endsWith('/')) continue;

    final name = _fileNameFromHref(href);
    if (name == null || name.isEmpty) continue;

    final sizeRaw = _extractTagText(block, 'getcontentlength');
    final size = sizeRaw == null ? null : int.tryParse(sizeRaw.trim());

    final modifiedRaw = _extractTagText(block, 'getlastmodified');
    final modifiedAt = modifiedRaw == null ? null : parseHttpOrIsoDate(_unescapeXml(modifiedRaw));

    out.add(
      WebDavRemoteFile(
        name: name,
        href: href,
        size: size,
        modifiedAt: modifiedAt,
      ),
    );
  }
  return out;
}

String? _extractTagText(String block, String localName) {
  final re = RegExp(
    '<(?:[A-Za-z_][\\w.-]*:)?$localName(?:\\s[^>]*)?>([\\s\\S]*?)</(?:[A-Za-z_][\\w.-]*:)?$localName>',
    caseSensitive: false,
  );
  return re.firstMatch(block)?.group(1);
}

String? _fileNameFromHref(String href) {
  final parsed = Uri.tryParse(href);
  final path = parsed != null ? parsed.path : href;
  final trimmed = path.endsWith('/') ? path.substring(0, path.length - 1) : path;
  if (trimmed.isEmpty) return null;
  final idx = trimmed.lastIndexOf('/');
  final rawName = idx >= 0 ? trimmed.substring(idx + 1) : trimmed;
  if (rawName.isEmpty) return null;
  try {
    return Uri.decodeComponent(rawName);
  } catch (_) {
    return rawName;
  }
}

String _unescapeXml(String s) => s
    .replaceAll('&amp;', '&')
    .replaceAll('&lt;', '<')
    .replaceAll('&gt;', '>')
    .replaceAll('&quot;', '"')
    .replaceAll('&apos;', "'");

const Map<String, int> _rfcMonths = <String, int>{
  'jan': 1,
  'feb': 2,
  'mar': 3,
  'apr': 4,
  'may': 5,
  'jun': 6,
  'jul': 7,
  'aug': 8,
  'sep': 9,
  'oct': 10,
  'nov': 11,
  'dec': 12,
};

final RegExp _rfc1123Re = RegExp(
  r'^(?:[A-Za-z]{3},\s*)?(\d{1,2})\s+([A-Za-z]{3})\s+(\d{4})\s+(\d{2}):(\d{2}):(\d{2})(?:\s+\w+)?$',
);

/// 解析 WebDAV `getlastmodified`（支持 RFC 1123 如 `Tue, 08 Dec 2026 02:30:00 GMT` 与 ISO 8601）。
DateTime? parseHttpOrIsoDate(String raw) {
  final s = raw.trim();
  if (s.isEmpty) return null;
  final m = _rfc1123Re.firstMatch(s);
  if (m != null) {
    final day = int.tryParse(m.group(1)!);
    final month = _rfcMonths[m.group(2)!.toLowerCase()];
    final year = int.tryParse(m.group(3)!);
    final hour = int.tryParse(m.group(4)!);
    final minute = int.tryParse(m.group(5)!);
    final second = int.tryParse(m.group(6)!);
    if (day != null &&
        month != null &&
        year != null &&
        hour != null &&
        minute != null &&
        second != null) {
      return DateTime.utc(year, month, day, hour, minute, second);
    }
  }
  return DateTime.tryParse(s)?.toUtc();
}
