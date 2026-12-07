/// OpenAI Responses 协议适配器（/v1/responses）。
///
/// 适配 OpenAI 最新的 Responses 协议，与 Chat Completions（/v1/chat/completions）形成明确区分。
/// 参考 ccg-gateway (services/translate/openai_responses.rs) 的协议结构与用量统计语义。
library;

import 'dart:convert';

import 'package:http/http.dart' as http;

import 'sse.dart';
import 'transport.dart';
import 'types.dart';

const int _defaultResponsesTimeoutMs = 120000;

Map<String, String> _authHeaders(ProviderConfig cfg) {
  final headers = <String, String>{'authorization': 'Bearer ${cfg.apiKey ?? ''}'};
  final ua = cfg.userAgent;
  if (ua != null && ua.isNotEmpty) headers['user-agent'] = ua;
  return headers;
}

final class OpenAIResponsesAdapter implements LlmProviderAdapter {
  OpenAIResponsesAdapter({http.Client? client, int? timeoutMs})
    : _client = client ?? http.Client(),
      _timeoutMs = timeoutMs ?? _defaultResponsesTimeoutMs;

  final http.Client _client;
  final int _timeoutMs;

  @override
  Future<ChatResponse> chat(ChatRequest req, ProviderConfig cfg) async {
    final url = resolveEndpoint(cfg.baseUrl, '/responses', ProviderType.openaiResponses.wire);

    final content = <Map<String, Object?>>[];
    for (final part in req.parts) {
      switch (part) {
        case TextPart(:final text):
          content.add({'type': 'input_text', 'text': text});
        case ImagePart(:final mime, :final base64):
          content.add({
            'type': 'input_image',
            'image_url': 'data:$mime;base64,$base64',
          });
      }
    }

    final timeoutMs = req.timeoutMs ?? _timeoutMs;
    final bodyMap = <String, Object?>{
      'model': cfg.model,
      if (req.temperature != null) 'temperature': req.temperature,
      if (req.maxTokens != null) 'max_output_tokens': req.maxTokens,
      'store': false,
      'input': [
        {
          'role': 'user',
          'content': content,
        },
      ],
    };
    if (req.system.isNotEmpty) {
      bodyMap['instructions'] = req.system;
    }
    final effort = cfg.reasoningEffort;
    if (effort != null) {
      bodyMap['reasoning'] = <String, Object?>{'effort': effort.wire};
    }
    final format = _responsesTextFormat(cfg.structuredOutput, req.jsonSchema);
    if (format != null) {
      bodyMap['text'] = <String, Object?>{'format': format};
    }

    return withTimeout(timeoutMs, () async {
      final request = http.Request('POST', Uri.parse(url))
        ..headers.addAll({
          ..._authHeaders(cfg),
          'content-type': 'application/json',
          'accept': 'application/json',
        })
        ..body = jsonEncode(bodyMap);

      final okRes = await _client.send(request);
      if (okRes.statusCode < 200 || okRes.statusCode >= 300) {
        final errBody = await readAllTextSwallowing(okRes.stream);
        throw httpStatusError(ProviderType.openaiResponses.wire, okRes.statusCode, errBody);
      }

      final ctype = okRes.headers['content-type'] ?? '';
      if (ctype.contains('text/event-stream')) {
        ChatUsage? sseUsage;
        final sse = await readSseResult(
          withStreamTimeout(okRes.stream, timeoutMs),
          openaiResponsesDelta,
          extractReasoning: openaiResponsesReasoningDelta,
          onEvent: (event) {
            final parsed = _parseResponsesUsage(asMap(asMap(event['response'])?['usage']));
            if (parsed != null) sseUsage = parsed;
          },
        );
        return ChatResponse(text: sse.text, reasoning: sse.reasoning, usage: sseUsage);
      }

      final data = decodeObject(await readAllText(okRes.stream));

      // 遍历标准 output 数组提取正文与思考摘要
      final outputList = data?['output'];
      final textBuf = StringBuffer();
      String? reasoning;

      if (outputList is List) {
        for (final item in outputList) {
          if (item is! Map) continue;
          final type = item['type'];
          if (type == 'message') {
            final parts = item['content'];
            if (parts is List) {
              for (final p in parts) {
                if (p is Map && p['text'] is String) {
                  textBuf.write(p['text'] as String);
                }
              }
            }
          } else if (type == 'reasoning') {
            final summary = item['summary'];
            if (summary is List) {
              final r = summary
                  .whereType<Map>()
                  .map((m) => m['text'])
                  .whereType<String>()
                  .join('\n');
              if (r.isNotEmpty) reasoning = r;
            }
          }
        }
      }

      return ChatResponse(
        text: textBuf.toString(),
        reasoning: reasoning,
        usage: _parseResponsesUsage(asMap(data?['usage'])),
      );
    });
  }
}

ChatUsage? _parseResponsesUsage(Map<String, Object?>? usage) {
  if (usage == null) return null;
  final inputDetails = asMap(usage['input_tokens_details']);
  final cachedTokens = asInt(inputDetails?['cached_tokens']);
  final inputTokens = asInt(usage['input_tokens']);
  final outputTokens = asInt(usage['output_tokens']);
  final totalTokens = asInt(usage['total_tokens']) ??
      ((inputTokens != null || outputTokens != null)
          ? ((inputTokens ?? 0) + (outputTokens ?? 0))
          : null);
  if (inputTokens == null &&
      outputTokens == null &&
      totalTokens == null &&
      cachedTokens == null) {
    return null;
  }
  return ChatUsage(
    inputTokens: inputTokens,
    outputTokens: outputTokens,
    totalTokens: totalTokens,
    cachedInputTokens: cachedTokens,
  );
}

/// OpenAI Responses API 的 `text.format` 载荷：注意 `json_schema` 字段平铺在 `format` 下，
/// 不像 Chat Completions 那样再包一层 `json_schema` 键。
Map<String, Object?>? _responsesTextFormat(StructuredOutputMode? mode, JsonSchemaSpec? spec) {
  if (spec == null || mode == null) return null;
  return switch (mode) {
    StructuredOutputMode.jsonSchema => <String, Object?>{
      'type': 'json_schema',
      'name': spec.name,
      'strict': true,
      'schema': spec.schema,
    },
    StructuredOutputMode.jsonObject => const <String, Object?>{'type': 'json_object'},
    StructuredOutputMode.none => null,
  };
}
