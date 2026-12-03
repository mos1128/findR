/// 卡片详情页布局与双 Tab 交互验收。
///
/// 覆盖：
/// - 始终展示「卡片信息」「补充对话」两个 Tab；
/// - 顶部不再重复渲染「实体名称 + 原文」块，标题位于顶栏；
/// - 「清除位置」与「位置」标题位于同一行右侧；
/// - 在卡片信息页手动修改（如清除位置）会自动记入对话流系统记录，不主动调模型；
/// - 带追问的卡片点顶部提示条可直接跳到「补充对话」并看到助手追问气泡。
library;

import 'dart:io';

import 'package:findr_app/platform/app_paths.dart';
import 'package:findr_app/platform/db.dart';
import 'package:findr_app/platform/runtime.dart';
import 'package:findr_app/platform/secure.dart';
import 'package:findr_app/screens/card_detail_screen.dart';
import 'package:findr_app/theme/tokens.dart';
import 'package:findr_core/findr_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

late Directory _root;

Future<void> _settle(WidgetTester tester, {int frames = 8}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }
}

Future<void> _pumpDetail(
  WidgetTester tester,
  String cardId, {
  int initialTab = 0,
}) async {
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await _settle(tester, frames: 2);
  });
  await tester.pumpWidget(
    ProviderScope(
      overrides: [apiKeyStoreProvider.overrideWithValue(MemoryApiKeyStore())],
      child: MaterialApp(
        theme: buildFindrTheme(Brightness.dark),
        home: CardDetailScreen(cardId: cardId, initialTab: initialTab),
      ),
    ),
  );
  await _settle(tester);
}

String _seedCard({
  String entity = '布洛芬',
  String transcript = '布洛芬和感冒药放在一起的',
  String? pathNames = '衣帽间/白色抽屉盒/第二层',
  String? ask,
  bool withInitialMessages = true,
}) {
  final db = openAndMigrateDb();
  final id = makeId();
  final now = DateTime.now();
  final isoNow = isoUtc(now);
  final card = MemoryCard(
    id: id,
    status: CardStatus.active,
    needsOrganize: false,
    categoryId: null,
    entity: entity,
    pathIds: pathNames == null ? null : <String>['loc1'],
    pathNames: pathNames,
    steps: null,
    transcript: transcript,
    desc: '$entity放在${pathNames ?? "未指定位置"}。',
    images: null,
    audioPath: null,
    visionAnalyzed: null,
    visionRequested: null,
    tags: const <String>['药品'],
    confidence: 0.9,
    ask: ask,
    pathSuggestion: null,
    pathMatched: true,
    source: SourceKind.text,
    retryCount: 0,
    nextRetryAt: null,
    lastError: null,
    createdAt: isoNow,
    updatedAt: isoNow,
  );
  insertCard(db, card);
  if (withInitialMessages) {
    recordInitialCaptureExchange(db, card, now);
  }
  db.close();
  return id;
}

void main() {
  setUp(() async {
    _root = await Directory.systemTemp.createTemp('findr_card_detail_');
    AppPaths.initWith(_root);
  });

  tearDown(() {
    AppPaths.resetForTest();
    try {
      if (_root.existsSync()) _root.deleteSync(recursive: true);
    } catch (_) {}
  });

  testWidgets('取消顶部重复原文块与重生成按钮，改完点右上角对勾弹出底部重新整理条，对话页呈一来一回', (tester) async {
    final id = _seedCard();
    await _pumpDetail(tester, id);

    // 两个 Tab 始终可见
    expect(find.text('卡片信息'), findsOneWidget);
    expect(find.text('补充对话'), findsOneWidget);

    // 顶部「原文」重复区块和常驻「重新生成卡片描述」按钮均已移除
    expect(find.text('原文'), findsNothing);
    expect(find.text('根据修改重新生成卡片描述'), findsNothing);
    expect(find.text('重新生成卡片描述'), findsNothing);

    // 未修改时右上角「保存修改」对勾不显示
    expect(find.byTooltip('保存修改'), findsNothing);

    // 「位置」与「清除位置」位于同一行，且「清除位置」在右侧
    final titleRect = tester.getRect(find.text('位置'));
    final clearRect = tester.getRect(find.text('清除位置'));
    expect((titleRect.center.dy - clearRect.center.dy).abs(), lessThan(8));
    expect(clearRect.left, greaterThan(titleRect.left));

    // 点击清除位置 → 右上角对勾出现，对话流记一条系统变更（不调 AI）
    await tester.tap(find.text('清除位置'));
    await _settle(tester);
    expect(find.text('暂未指定位置'), findsOneWidget);
    expect(find.byTooltip('保存修改'), findsOneWidget);

    // 点击右上角对勾 → 留在本页并弹出底部「重新整理」操作条
    await tester.tap(find.byTooltip('保存修改'));
    await _settle(tester);
    expect(find.byTooltip('保存修改'), findsNothing);
    expect(find.text('已保存修改，可按新内容重新整理'), findsOneWidget);
    expect(find.text('重新整理'), findsOneWidget);

    // 切换到「补充对话」Tab：原始录入 + 初次整理回复呈一来一回，外加手动修改系统记录
    await tester.tap(find.text('补充对话'));
    await _settle(tester);
    expect(find.text('布洛芬和感冒药放在一起的'), findsOneWidget);
    expect(find.textContaining('布洛芬放在'), findsOneWidget);
    expect(find.textContaining('手动修改了位置：已清除'), findsOneWidget);
  });

  testWidgets('有待确认追问时点击顶部提示条可直达补充对话并展示首轮一来一回气泡', (tester) async {
    final id = _seedCard(pathNames: null, ask: '请问放在哪个房间？');
    await _pumpDetail(tester, id);

    expect(find.text('待确认：请问放在哪个房间？'), findsOneWidget);
    await tester.tap(find.text('去补充'));
    await _settle(tester);

    // 对话 Tab 内以一来一回气泡展示原始记录与助手追问
    expect(find.text('布洛芬和感冒药放在一起的'), findsOneWidget);
    expect(find.text('请问放在哪个房间？'), findsOneWidget);
  });

  testWidgets('助手消息包含思考过程时默认折叠，点击「思考过程」后展开', (tester) async {
    final id = _seedCard(withInitialMessages: false);
    final db = openAndMigrateDb();
    appendCardMessage(
      db,
      cardId: id,
      role: CardMessageRole.user,
      content: '布洛芬和感冒药放在一起的',
      now: DateTime.now(),
    );
    appendCardMessage(
      db,
      cardId: id,
      role: CardMessageRole.assistant,
      content: '记好了，已归到衣帽间白色抽屉盒第二层。',
      reasoning: '先匹配已知条目「感冒药」的位置，复用衣帽间/白色抽屉盒/第二层。',
      usage: const ChatUsage(
        inputTokens: 1200,
        outputTokens: 180,
        totalTokens: 1380,
        cachedInputTokens: 900,
      ),
      now: DateTime.now().add(const Duration(milliseconds: 10)),
    );
    db.close();

    await _pumpDetail(tester, id, initialTab: 1);

    expect(find.text('思考过程'), findsOneWidget);
    expect(find.textContaining('先匹配已知条目'), findsNothing);
    expect(find.text('1200'), findsOneWidget);
    expect(find.text('180'), findsOneWidget);
    expect(find.text('75%'), findsOneWidget);

    await tester.tap(find.text('思考过程'));
    await _settle(tester);
    expect(find.textContaining('先匹配已知条目'), findsOneWidget);
  });
}
