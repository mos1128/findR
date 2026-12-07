/// Anthropic Messages 协议适配器（/v1/messages）。
///
/// - 认证头统一发 `Authorization: Bearer`。
/// - 非空 `system` 附带 `cache_control: {"type": "ephemeral"}` 以触发提示词前缀缓存。
/// - 结构化输出按 `cfg.structuredOutput == StructuredOutputMode.jsonSchema` 附带 `output_config.format`。
/// - 只送文本与图片 —— 语音转写走专用 ASR（Anthropic 协议本身没有音频输入）。
library;

import 'dart:convert';

import 'package:http/http.dart' as http;

import 'sse.dart';
import 'transport.dart';
import 'types.dart';

const int _defaultTimeoutMs = 120000;

/// Anthropic Messages 协议强制要求传 `max_tokens`（不可省略）。
/// 自适应思考与正文共用输出预算，16384 留足思考空间而不易被截断。
const int _defaultMaxTokens = 16384;

/// Anthropic 协议版本。**这是协议的一部分，不是可调参数。**
const String _anthropicVersion = '2023-06-01';

final class AnthropicAdapter implements LlmProviderAdapter {
  AnthropicAdapter({http.Client? client, int? timeoutMs})
    : _client = client ?? http.Client(),
      _timeoutMs = timeoutMs ?? _defaultTimeoutMs;

  final http.Client _client;
  final int _timeoutMs;

  @override
  Future<ChatResponse> chat(ChatRequest req, ProviderConfig cfg) async {
    final baseUrl = cfg.baseUrl;
    if (baseUrl == null || baseUrl.isEmpty) {
      throw StateError('anthropic 适配器需要 baseUrl');
    }
    final url = resolveEndpoint(baseUrl, '/messages', 'anthropic');

    // Anthropic 的图片块和 OpenAI 完全不同：不是 data URI，而是显式的 base64 source 块
    final content = <Map<String, Object?>>[];
    for (final part in req.parts) {
      switch (part) {
        case TextPart(:final text):
          content.add({'type': 'text', 'text': text});
        case ImagePart(:final mime, :final base64):
          content.add({
            'type': 'image',
            'source': {'type': 'base64', 'media_type': mime, 'data': base64},
          });
      }
    }

    final headers = <String, String>{
      'authorization': 'Bearer ${cfg.apiKey ?? ''}',
      'content-type': 'application/json',
      'accept': 'application/json',
      'anthropic-version': _anthropicVersion,
    };
    final ua = cfg.userAgent;
    if (ua != null && ua.isNotEmpty) headers['user-agent'] = ua;

    final timeoutMs = req.timeoutMs ?? _timeoutMs;

    final Object systemPayload = req.system.isNotEmpty
        ? <Map<String, Object?>>[
            <String, Object?>{
              'type': 'text',
              'text': req.system,
              'cache_control': const <String, Object?>{'type': 'ephemeral'},
            },
          ]
        : '';
    final bodyMap = <String, Object?>{
      'model': cfg.model,
      'max_tokens': req.maxTokens ?? _defaultMaxTokens,
      if (req.temperature != null) 'temperature': req.temperature,
      'system': systemPayload,
      'messages': [
        {'role': 'user', 'content': content},
      ],
    };
    final outputConfig = <String, Object?>{};
    if (cfg.structuredOutput == StructuredOutputMode.jsonSchema && req.jsonSchema != null) {
      outputConfig['format'] = <String, Object?>{
        'type': 'json_schema',
        'schema': req.jsonSchema!.schema,
      };
    }
    final effort = cfg.reasoningEffort;
    if (effort != null) {
      outputConfig['effort'] = effort.wire;
    }
    if (outputConfig.isNotEmpty) {
      bodyMap['output_config'] = outputConfig;
    }

    return withTimeout(timeoutMs, () async {
      final request = http.Request('POST', Uri.parse(url))
        ..headers.addAll(headers)
        ..body = jsonEncode(bodyMap);

      final okRes = await _client.send(request);
      if (okRes.statusCode < 200 || okRes.statusCode >= 300) {
        final errBody = await readAllTextSwallowing(okRes.stream);
        throw httpStatusError(ProviderType.anthropic.wire, okRes.statusCode, errBody);
      }

      final ctype = okRes.headers['content-type'] ?? '';
      if (ctype.contains('text/event-stream')) {
        final acc = _AnthropicUsageAcc();
        final sse = await readSseResult(
          withStreamTimeout(okRes.stream, timeoutMs),
          anthropicDelta,
          extractReasoning: anthropicThinkingDelta,
          onEvent: (event) {
            final msg = asMap(event['message']);
            if (msg != null) acc.apply(asMap(msg['usage']));
            acc.apply(asMap(event['usage']));
          },
        );
        return ChatResponse(text: sse.text, reasoning: sse.reasoning, usage: acc.build());
      }

      final data = decodeObject(await readAllText(okRes.stream));
      // 正文与思考过程可能是多个内容块拼起来的（Anthropic 允许 content 是数组）
      final blocks = data?['content'];
      final text = blocks is List
          ? blocks
                .whereType<Map>()
                .where((b) => b['type'] == 'text' && b['text'] is String)
                .map((b) => b['text'] as String)
                .join()
          : '';
      final reasoningStr = blocks is List
          ? blocks
                .whereType<Map>()
                .where((b) => b['type'] == 'thinking' && b['thinking'] is String)
                .map((b) => b['thinking'] as String)
                .join('\n')
          : '';
      final acc = _AnthropicUsageAcc()..apply(asMap(data?['usage']));
      return ChatResponse(
        text: text,
        reasoning: reasoningStr.isEmpty ? null : reasoningStr,
        usage: acc.build(),
      );
    });
  }
}

final class _AnthropicUsageAcc {
  int? rawInput;
  int? cacheRead;
  int? cacheWrite;
  int? output;

  void apply(Map<String, Object?>? usage) {
    if (usage == null) return;
    rawInput = asInt(usage['input_tokens']) ?? rawInput;
    cacheRead = asInt(usage['cache_read_input_tokens']) ?? cacheRead;
    cacheWrite = asInt(usage['cache_creation_input_tokens']) ?? cacheWrite;
    output = asInt(usage['output_tokens']) ?? output;
  }

  ChatUsage? build() {
    if (rawInput == null && cacheRead == null && cacheWrite == null && output == null) {
      return null;
    }
    final totalInput = (rawInput != null || cacheRead != null || cacheWrite != null)
        ? ((rawInput ?? 0) + (cacheRead ?? 0) + (cacheWrite ?? 0))
        : null;
    final total = (totalInput != null && output != null) ? (totalInput + output!) : null;
    return ChatUsage(
      inputTokens: totalInput,
      outputTokens: output,
      totalTokens: total,
      cachedInputTokens: cacheRead,
    );
  }
}
