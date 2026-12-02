/// 已入库卡片的再加工。
///
/// 五件事：补文字（没 ASR 时的兜底）、回答追问、重新整理（解析失败的卡）、
/// 补分析图片（事后反悔）、以及编辑字段后重新生成 desc。
///
/// **它们都建立在 [runUnderstanding] 之上**，都不用先把卡片降级成草稿 ——
/// 这正是把理解步骤从 [advanceCard] 里抽出来的原因。
library;

import '../db/repository.dart';
import '../parse/model_json.dart';
import '../parse/outputs.dart';
import '../parse/schema.dart';
import '../prompts/overrides.dart';
import '../prompts/render.dart';
import '../providers/types.dart';
import '../types.dart';
import 'capture.dart';

/// 把一次成功的理解结果落到卡片上（重新整理与补分析共用）。
void _applyUnderstanding(
  AdvanceDeps deps,
  String cardId,
  UnderstandingParsed result,
  DateTime now, {
  bool recordAsk = true,
}) {
  applyParseResult(deps.db, cardId, result.fields, now, idGen: deps.idGenerator);
  if (recordAsk) {
    ensureAskMessage(deps.db, cardId, result.fields.ask, now, idGen: deps.idGenerator);
  }
  if (result.usedImages) setVisionAnalyzed(deps.db, cardId, true, now);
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

const String _cardChatExtraSystem = r'''补充对话模式：用户在原始录入之后通过多轮对话补充或修正了信息，也可能在卡片信息页手动改过字段。
1. 请结合「原始记录」「当前卡片已整理字段」与「补充对话与修改记录」，输出更新后的完整 JSON 对象。
2. 对话中未提及要改动的既有字段（尤其是用户手动确认过的位置、分类、标签、步骤）请尽量保持原样，不要随意清空或覆盖。
3. 若仍有关键信息缺失（例如仍未说明物品放在哪），在 "ask" 里给一句简短口语追问；信息足够时 "ask" 必须返回空字符串。
4. 可额外输出字符串字段 "reply"：用 1~2 句自然简洁的话回应用户（确认已更新的内容，或直接提出追问）。''';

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
  // 若卡片来自旧版本或历史未写入，先把待答追问补进对话时间线
  ensureAskMessage(deps.db, cardId, beforeCard.ask, nowStart, idGen: deps.idGenerator);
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
    extraSystem: _cardChatExtraSystem,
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
    case UnderstandingParsed(:final fields, :final reply, :final usage):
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
