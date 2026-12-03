/// 已入库卡片的再加工。
///
/// 五件事：补文字（没 ASR 时的兜底）、回答追问、重新整理（解析失败的卡）、
/// 补分析图片（事后反悔）、以及编辑字段后重新生成 desc。
///
/// **它们都建立在 [runUnderstanding] 之上**，都不用先把卡片降级成草稿 ——
/// 这正是把理解步骤从 [advanceCard] 里抽出来的原因。
library;

import '../db/driver.dart';
import '../db/repository.dart';
import '../parse/json_schemas.dart';
import '../parse/model_json.dart';
import '../parse/outputs.dart';
import '../parse/schema.dart';
import '../prompts/overrides.dart';
import '../prompts/render.dart';
import '../providers/types.dart';
import '../types.dart';
import '../util/iso.dart';
import 'capture.dart';

/// 原始录入对应的首条用户消息文案（无文字时用媒体占位）。
String originUserMessageText(MemoryCard card) {
  final t = card.transcript?.trim() ?? '';
  if (t.isNotEmpty) return t;
  final imgCount = card.images?.length ?? 0;
  final hasAudio = card.audioPath != null && card.audioPath!.isNotEmpty;
  if (imgCount > 0 && hasAudio) return '（上传了 $imgCount 张照片与一段语音）';
  if (imgCount > 0) return '（上传了 $imgCount 张照片）';
  if (hasAudio) return '（录了一段语音）';
  return '（原始记录）';
}

/// 初次整理结果的字段摘要（展示在首条助手气泡底部）。
String? summarizeInitialCard(
  MemoryCard card, {
  List<Category> categories = const <Category>[],
}) {
  final parts = <String>[];
  if (card.entity != null && card.entity!.trim().isNotEmpty) {
    parts.add('名称 → ${card.entity!.trim()}');
  }
  if (card.categoryId != null) {
    for (final c in categories) {
      if (c.id == card.categoryId) {
        parts.add('分类 → ${c.name}');
        break;
      }
    }
  }
  if (card.pathNames != null && card.pathNames!.trim().isNotEmpty) {
    parts.add('位置 → ${card.pathNames!.trim()}');
  }
  if (card.tags != null && card.tags!.isNotEmpty) {
    parts.add('标签：${card.tags!.join('、')}');
  }
  if (card.steps != null && card.steps!.isNotEmpty) {
    parts.add('${card.steps!.length} 个步骤');
  }
  if (parts.isEmpty) return null;
  return '已整理：${parts.join(' · ')}';
}

/// 初次整理结果对应的助手回复正文：优先使用模型自然口语 `reply`（若还有未包含的追问则补在末尾），
/// 否则退回到追问句或整理描述。
String initialAssistantMessageContent(MemoryCard card, {String reply = ''}) {
  final replyText = reply.trim();
  final ask = card.ask?.trim() ?? '';
  if (replyText.isNotEmpty) {
    return (ask.isNotEmpty && !replyText.contains(ask)) ? '$replyText\n$ask' : replyText;
  }
  if (ask.isNotEmpty) return ask;
  final desc = card.desc?.trim() ?? '';
  if (desc.isNotEmpty) return desc;
  return '已整理完成。';
}

/// 为卡片补写首轮「原始录入 → 初次整理结果」的一来一回记录（幂等：已有对话记录时不重复写入）。
///
/// 时间戳优先取 `card.createdAt`，确保即便在首次发对话之前已有手动修改的系统记录，
/// 按时间排序后首轮问答依然排在最前面。
void recordInitialCaptureExchange(
  SqliteDriver db,
  MemoryCard card,
  DateTime fallbackNow, {
  String reply = '',
  String? reasoning,
  ChatUsage? usage,
  String Function() idGen = makeId,
}) {
  final existing = listCardMessages(db, card.id);
  final hasDialog = existing.any((m) => m.role != CardMessageRole.system);
  if (hasDialog) return;

  final baseTime = DateTime.tryParse(card.createdAt) ?? fallbackNow;
  final userTs = isoUtc(baseTime);
  final assistantTs = isoUtc(baseTime.add(const Duration(milliseconds: 1)));
  final userMsgId = idGen();
  final rawAssistantId = idGen();
  final assistantMsgId = rawAssistantId == userMsgId ? '${rawAssistantId}_reply' : rawAssistantId;

  insertCardMessage(
    db,
    CardMessage(
      id: userMsgId,
      cardId: card.id,
      role: CardMessageRole.user,
      content: originUserMessageText(card),
      createdAt: userTs,
    ),
  );

  // 只要卡片已被解析过（active 或带 desc/ask/entity），把初次整理回执一起成对记下来
  final hasResult =
      card.status == CardStatus.active ||
      (card.ask != null && card.ask!.trim().isNotEmpty) ||
      (card.desc != null && card.desc!.trim().isNotEmpty) ||
      (card.entity != null && card.entity!.trim().isNotEmpty);
  if (hasResult) {
    final trimmedReasoning = reasoning?.trim();
    insertCardMessage(
      db,
      CardMessage(
        id: assistantMsgId,
        cardId: card.id,
        role: CardMessageRole.assistant,
        content: initialAssistantMessageContent(card, reply: reply),
        summary: summarizeInitialCard(card, categories: listCategories(db)),
        reasoning: (trimmedReasoning != null && trimmedReasoning.isNotEmpty)
            ? trimmedReasoning
            : null,
        usage: usage,
        createdAt: assistantTs,
      ),
    );
  }
}

/// 把一次成功的理解结果落到卡片上（重新整理与补分析共用）。
void _applyUnderstanding(
  AdvanceDeps deps,
  String cardId,
  UnderstandingParsed result,
  DateTime now, {
  bool recordAsk = true,
}) {
  applyParseResult(deps.db, cardId, result.fields, now, idGen: deps.idGenerator);
  if (result.usedImages) setVisionAnalyzed(deps.db, cardId, true, now);
  if (recordAsk) {
    final latest = getCard(deps.db, cardId);
    if (latest != null) {
      recordInitialCaptureExchange(
        deps.db,
        latest,
        now,
        reply: result.reply,
        reasoning: result.reasoning,
        usage: result.usage,
        idGen: deps.idGenerator,
      );
    }
  }
}

AdvanceResult _toAdvanceResult(
  AdvanceDeps deps,
  String cardId,
  UnderstandingResult result,
  DateTime now,
) {
  switch (result) {
    case UnderstandingPlain():
      return AdvanceResult(card: getCard(deps.db, cardId)!, outcome: AdvanceOutcome.plainCard);
    case UnderstandingParseFailed():
      return AdvanceResult(card: getCard(deps.db, cardId)!, outcome: AdvanceOutcome.needsOrganize);
    case UnderstandingError(:final error):
      // 失败时卡片保持原样：不能把一张已经可用的卡片降级成草稿
      return AdvanceResult(
        card: getCard(deps.db, cardId)!,
        outcome: AdvanceOutcome.retry,
        error: error,
      );
    case UnderstandingParsed(:final usage):
      _applyUnderstanding(deps, cardId, result, now);
      return AdvanceResult(
        card: getCard(deps.db, cardId)!,
        outcome: AdvanceOutcome.activated,
        usage: usage,
      );
  }
}

/// 比较卡片更新前后的关键字段变化，生成展示在对话气泡里的简短变更摘要。
String? summarizeCardChanges(
  MemoryCard before,
  MemoryCard after, {
  List<Category> categories = const <Category>[],
}) {
  final parts = <String>[];
  String? categoryNameOf(String? id) {
    if (id == null) return null;
    for (final c in categories) {
      if (c.id == id) return c.name;
    }
    return null;
  }

  if (before.pathNames != after.pathNames) {
    if (after.pathNames != null && after.pathNames!.isNotEmpty) {
      parts.add('位置 → ${after.pathNames}');
    } else {
      parts.add('位置已清除');
    }
  }
  if ((before.entity ?? '') != (after.entity ?? '') &&
      (after.entity ?? '').isNotEmpty) {
    parts.add('名称 → ${after.entity}');
  }
  if (before.categoryId != after.categoryId) {
    final name = categoryNameOf(after.categoryId);
    parts.add(name != null ? '分类 → $name' : '分类已清除');
  }
  if ((before.desc ?? '') != (after.desc ?? '') && (after.desc ?? '').isNotEmpty) {
    parts.add('描述');
  }
  final beforeTags = (before.tags ?? const <String>[]).join(',');
  final afterTags = (after.tags ?? const <String>[]).join(',');
  if (beforeTags != afterTags) {
    parts.add('标签');
  }
  final beforeSteps = (before.steps ?? const <StepItem>[]).map((s) => s.text).join('\n');
  final afterSteps = (after.steps ?? const <StepItem>[]).map((s) => s.text).join('\n');
  if (beforeSteps != afterSteps) {
    parts.add('步骤');
  }
  if (parts.isEmpty) return null;
  return '已更新：${parts.join(' · ')}';
}

/// 补文字：把 `pending_transcript` 推进到 `pending` 并立刻跑一次理解。
/// 需求 3.2 的兜底路径 —— 没有 ASR 时用户随时可以自己补一句。
Future<AdvanceResult> submitTranscript(
  AdvanceDeps deps,
  String cardId,
  String text, {
  bool? vision,
}) async {
  setTranscript(deps.db, cardId, text, deps.clock());
  return advanceCard(deps, cardId, vision: vision);
}

/// 卡片多轮补充对话：把用户消息写入 `card_messages`（不污染原始 `transcript`），
/// 连同卡片当前字段快照与历史对话一起发给模型，更新卡片并记录助手回复与字段变更摘要。
Future<AdvanceResult> chatWithCard(
  AdvanceDeps deps,
  String cardId,
  String message,
) async {
  final clock = deps.clock;
  final beforeCard = getCard(deps.db, cardId);
  if (beforeCard == null) throw StateError('卡片不存在: $cardId');
  final text = message.trim();
  if (text.isEmpty) {
    return AdvanceResult(card: beforeCard, outcome: AdvanceOutcome.skippedNotPending);
  }

  final nowStart = clock();
  // 若首轮尚未入对话表（如离线录入后直接点进对话），补齐原始录入消息
  recordInitialCaptureExchange(deps.db, beforeCard, nowStart, idGen: deps.idGenerator);
  appendCardMessage(
    deps.db,
    cardId: cardId,
    role: CardMessageRole.user,
    content: text,
    now: clock(),
    idGen: deps.idGenerator,
  );
  // 用户已作答：先清掉旧追问，即便本次网络失败也不重复挂着旧提示
  if (beforeCard.ask != null) {
    updateCardFields(deps.db, cardId, const CardPatch(ask: null), clock());
  }

  final currentCard = getCard(deps.db, cardId)!;
  final history = listCardMessages(deps.db, cardId);
  final categories = listCategories(deps.db);
  String? categoryName;
  if (currentCard.categoryId != null) {
    for (final c in categories) {
      if (c.id == currentCard.categoryId) {
        categoryName = c.name;
        break;
      }
    }
  }

  final userPrompt = buildCardChatUser(
    currentCard,
    history,
    categoryName: categoryName,
  );
  final knownQuery = <String>[
    if (currentCard.transcript != null && currentCard.transcript!.isNotEmpty)
      currentCard.transcript!,
    for (final m in history)
      if (m.role == CardMessageRole.user) m.content,
  ].join('\n');

  // 已有描述时走轻量纯文本对话，避免每轮重复传图；尚未成功生成描述时按卡片设置决定是否带图
  final needImages =
      (currentCard.desc == null || currentCard.desc!.trim().isEmpty) &&
      (currentCard.visionRequested ?? true);

  final result = await runUnderstanding(
    deps,
    currentCard,
    vision: needImages,
    userPromptOverride: userPrompt,
    knownQueryOverride: knownQuery,
  );

  final nowDone = clock();
  switch (result) {
    case UnderstandingPlain():
      return AdvanceResult(card: getCard(deps.db, cardId)!, outcome: AdvanceOutcome.plainCard);
    case UnderstandingParseFailed():
      return AdvanceResult(card: getCard(deps.db, cardId)!, outcome: AdvanceOutcome.needsOrganize);
    case UnderstandingError(:final error):
      return AdvanceResult(
        card: getCard(deps.db, cardId)!,
        outcome: AdvanceOutcome.retry,
        error: error,
      );
    case UnderstandingParsed(:final fields, :final reply, :final reasoning, :final usage):
      _applyUnderstanding(deps, cardId, result, nowDone, recordAsk: false);
      final afterCard = getCard(deps.db, cardId)!;
      final summary = summarizeCardChanges(beforeCard, afterCard, categories: categories);
      final askText = fields.ask?.trim() ?? '';
      final replyText = reply.trim();
      final String assistantContent;
      if (replyText.isNotEmpty) {
        assistantContent = (askText.isNotEmpty && !replyText.contains(askText))
            ? '$replyText\n$askText'
            : replyText;
      } else if (askText.isNotEmpty) {
        assistantContent = askText;
      } else if (summary != null) {
        assistantContent = '已根据补充内容更新卡片信息。';
      } else {
        assistantContent = '已收到你的补充，当前卡片信息无需改动。';
      }
      appendCardMessage(
        deps.db,
        cardId: cardId,
        role: CardMessageRole.assistant,
        content: assistantContent,
        summary: summary,
        reasoning: reasoning,
        usage: usage,
        now: nowDone,
        idGen: deps.idGenerator,
      );
      return AdvanceResult(
        card: afterCard,
        outcome: AdvanceOutcome.activated,
        usage: usage,
      );
  }
}

/// 回答追问的便捷入口，委托给多轮补充对话 [chatWithCard]。
Future<AdvanceResult> answerAsk(AdvanceDeps deps, String cardId, String answer) =>
    chatWithCard(deps, cardId, answer);

/// 重新整理：针对解析失败（「待整理」）的卡片重跑一次理解。
///
/// 「待整理」不能只清标志就算修好 —— 清了之后卡片既没有 desc 也没有结构化字段。
/// 所以清标志必须与一次成功的重跑绑在一起。
Future<AdvanceResult> reorganizeCard(AdvanceDeps deps, String cardId) async {
  final clock = deps.clock;
  final card = getCard(deps.db, cardId);
  if (card == null) throw StateError('卡片不存在: $cardId');

  final result = await runUnderstanding(deps, card, vision: card.visionRequested ?? true);
  final now = clock();
  final out = _toAdvanceResult(deps, cardId, result, now);
  if (out.outcome == AdvanceOutcome.activated) clearNeedsOrganize(deps.db, cardId, now);
  return out;
}

/// 补分析图片（需求 5.1「关 + 事后反悔」）：对已入库卡片重跑一次带图的视觉理解，
/// 重新生成 desc 与结构化字段。
///
/// 与 [regenerateDesc] 的区别：这个会覆盖结构化字段，界面上要二次确认。
Future<AdvanceResult> reanalyzeCard(AdvanceDeps deps, String cardId) async {
  final clock = deps.clock;
  final card = getCard(deps.db, cardId);
  if (card == null) throw StateError('卡片不存在: $cardId');
  if (card.images == null || card.images!.isEmpty) {
    return AdvanceResult(
      card: card,
      outcome: AdvanceOutcome.skippedNotPending,
      error: '卡片没有图片可分析',
    );
  }

  final result = await runUnderstanding(deps, card, vision: true);
  return _toAdvanceResult(deps, cardId, result, clock());
}

final class RegenerateDescResult {
  const RegenerateDescResult({
    required this.card,
    required this.ok,
    this.error,
    this.usage,
  });

  final MemoryCard? card;
  final bool ok;
  final String? error;
  final ChatUsage? usage;
}

/// 编辑结构化字段后重新生成 desc（需求四）。
///
/// **刻意不带图片**：这是一条便宜的纯文本调用，图里的信息早在第一次理解时就写进 desc 了。
/// **只取回 desc**，其余字段以用户编辑后的为准，绝不被模型覆盖。
Future<RegenerateDescResult> regenerateDesc(AdvanceDeps deps, String cardId) async {
  final clock = deps.clock;
  final card = getCard(deps.db, cardId);
  if (card == null) throw StateError('卡片不存在: $cardId');

  final system = buildP1System(
    categories: formatCategoriesForPrompt(listCategories(deps.db)),
    locations: formatLocationsForPrompt(listLocations(deps.db)),
    textOnly: TextOnlyMode.off,
    body: readPromptBody(deps.db, PromptId.p1),
  );

  try {
    final res = await deps.llm.chat(
      ChatRequest(
        system: system,
        parts: [
          TextPart(buildRegenerateDescUser(card, messages: listCardMessages(deps.db, cardId))),
        ],
        temperature: 0.1,
        jsonSchema: p1JsonSchema,
      ),
      deps.cfg,
    );
    final parsed = parseModelJson(res.text, P1OutputSchema.tryParse);
    if (parsed is! ParseOk<P1Output>) {
      return RegenerateDescResult(
        card: getCard(deps.db, cardId),
        ok: false,
        error: (parsed as ParseFailure<P1Output>).error,
        usage: res.usage,
      );
    }

    updateCardFields(
      deps.db,
      cardId,
      CardPatch(desc: parsed.value.desc, lastError: null),
      clock(),
    );
    return RegenerateDescResult(
      card: getCard(deps.db, cardId),
      ok: true,
      usage: res.usage,
    );
  } catch (e) {
    return RegenerateDescResult(card: getCard(deps.db, cardId), ok: false, error: e.toString());
  }
}
