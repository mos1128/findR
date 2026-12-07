/// 适配器工厂。
///
/// 职责只有一件：**把「设置项 + Key」翻译成「可用的适配器」**。
/// Key 由调用方从安全存储取出后传进来 —— core 不碰 SecureStore。
library;

import 'package:http/http.dart' as http;

import '../settings.dart';
import 'anthropic.dart';
import 'media.dart';
import 'openai_compat.dart';
import 'openai_responses.dart';
import 'types.dart';

/// 建适配器时可注入的传输件（测试用假 client 换掉整条网络）。
final class AdapterOptions {
  const AdapterOptions({this.client, this.timeoutMs});

  final http.Client? client;
  final int? timeoutMs;
}

/// 设置项 + Key → 适配器可用的配置。
///
/// 未探测过结构化输出能力时传 `null`（纯提示词约束）；探测后会按探测到的协议档位下发。
ProviderConfig toProviderConfig(LlmSettings llm, String? apiKey) => ProviderConfig(
  providerType: llm.providerType,
  baseUrl: llm.baseUrl,
  model: llm.model,
  apiKey: apiKey,
  userAgent: llm.userAgent,
  structuredOutput: llm.capabilities?.structuredOutput,
  reasoningEffort: llm.reasoningEffort,
);

ProviderConfig toAsrProviderConfig(AsrSettings asr, String? apiKey) => ProviderConfig(
  providerType: ProviderType.openaiCompat,
  baseUrl: asr.baseUrl,
  model: asr.model,
  apiKey: apiKey,
);

/// 按设置里的协议建主模型适配器。
LlmProviderAdapter makeLlmAdapter(LlmSettings llm, [AdapterOptions opts = const AdapterOptions()]) {
  switch (llm.providerType) {
    case ProviderType.anthropic:
      return AnthropicAdapter(client: opts.client, timeoutMs: opts.timeoutMs);
    case ProviderType.openaiCompat:
      return OpenAICompatAdapter(client: opts.client, timeoutMs: opts.timeoutMs);
    case ProviderType.openaiResponses:
      return OpenAIResponsesAdapter(client: opts.client, timeoutMs: opts.timeoutMs);
    case ProviderType.fake:
      throw UnsupportedError('主模型不支持 ${llm.providerType.wire} 协议');
  }
}

/// 按设置建 ASR 适配器。
///
/// ASR 只有 OpenAI Chat 一个协议，所以 `AsrSettings` 里没有 `providerType` —— 一个合法值
/// 存进 JSON 只会多一处能写错的地方。
AsrProviderAdapter makeAsrAdapter(
  AsrSettings asr,
  MediaIo media, [
  AdapterOptions opts = const AdapterOptions(),
]) => OpenAICompatAsrAdapter(
  media,
  client: opts.client,
  timeoutMs: opts.timeoutMs,
);
