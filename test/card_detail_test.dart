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
}) {
  final db = openAndMigrateDb();
  final id = makeId();
  final now = isoUtc(DateTime.now());
  insertCard(
    db,
    MemoryCard(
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
      createdAt: now,
      updatedAt: now,
    ),
  );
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

  testWidgets('取消顶部重复原文块，清除位置与位置标题同行右侧，手动修改记入补充对话', (tester) async {
    final id = _seedCard();
    await _pumpDetail(tester, id);

    // 两个 Tab 始终可见
    expect(find.text('卡片信息'), findsOneWidget);
    expect(find.text('补充对话'), findsOneWidget);

    // 顶部「原文」重复区块已移除
    expect(find.text('原文'), findsNothing);

    // 「位置」与「清除位置」位于同一行，且「清除位置」在右侧
    final titleRect = tester.getRect(find.text('位置'));
    final clearRect = tester.getRect(find.text('清除位置'));
    expect((titleRect.center.dy - clearRect.center.dy).abs(), lessThan(8));
    expect(clearRect.left, greaterThan(titleRect.left));

    // 点击清除位置 → 立即生效并在对话流记一条系统变更（不调 AI）
    await tester.tap(find.text('清除位置'));
    await _settle(tester);
    expect(find.text('暂未指定位置'), findsOneWidget);

    // 切换到「补充对话」Tab，能看到系统变更记录
    await tester.tap(find.text('补充对话'));
    await _settle(tester);
    expect(find.textContaining('手动修改了位置：已清除'), findsOneWidget);
  });

  testWidgets('有待确认追问时点击顶部提示条可直达补充对话并展示问题气泡', (tester) async {
    final id = _seedCard(pathNames: null, ask: '请问放在哪个房间？');
    await _pumpDetail(tester, id);

    expect(find.text('待确认：请问放在哪个房间？'), findsOneWidget);
    await tester.tap(find.text('去补充'));
    await _settle(tester);

    // 对话 Tab 内可以看到原始记录与助手追问气泡
    expect(find.text('原始记录'), findsOneWidget);
    expect(find.text('请问放在哪个房间？'), findsOneWidget);
  });
}
