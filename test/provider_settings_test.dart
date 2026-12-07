/// 模型配置页「检测并保存」主链路验收。
///
/// 覆盖：
/// - 主模型点击「检测并保存」通过：同时保存 API Key、配置与完整能力探测缓存（含结构化输出档位）；
/// - 主模型检测失败（401）：不覆盖已保存配置，展示失败详情与「仍然保存」显式逃生口；
/// - 语音识别切到「本机」：主按钮为「保存配置」，无需联网直接落库。
library;

import 'dart:convert';
import 'dart:io';

import 'package:findr_app/platform/app_paths.dart';
import 'package:findr_app/platform/db.dart';
import 'package:findr_app/platform/runtime.dart';
import 'package:findr_app/platform/secure.dart';
import 'package:findr_app/screens/settings/provider_settings_screen.dart';
import 'package:findr_app/theme/tokens.dart';
import 'package:findr_core/findr_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

late Directory _root;

Future<void> _settle(WidgetTester tester, {int frames = 8}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }
}

Future<void> _pumpProviderSettings(
  WidgetTester tester, {
  required MemoryApiKeyStore keyStore,
  ProviderSlot slot = ProviderSlot.llm,
  http.Client? client,
}) async {
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await _settle(tester, frames: 2);
  });
  await tester.pumpWidget(
    ProviderScope(
      overrides: [apiKeyStoreProvider.overrideWithValue(keyStore)],
      child: MaterialApp(
        theme: buildFindrTheme(Brightness.dark),
        home: ProviderSettingsScreen(initialSlot: slot, httpClient: client),
      ),
    ),
  );
  await _settle(tester);
}

http.Response _jsonResp(Map<String, Object?> data, {int status = 200}) => http.Response(
  jsonEncode(data),
  status,
  headers: const <String, String>{'content-type': 'application/json'},
);

Future<void> _scrollTo(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(
    finder,
    250,
    scrollable: find.byType(Scrollable).first,
  );
  await _settle(tester, frames: 3);
}

void main() {
  setUp(() async {
    _root = await Directory.systemTemp.createTemp('findr_provider_settings_');
    AppPaths.initWith(_root);
  });

  tearDown(() {
    AppPaths.resetForTest();
    try {
      if (_root.existsSync()) _root.deleteSync(recursive: true);
    } catch (_) {}
  });

  testWidgets('主模型点击「检测并保存」通过：同时保存 Key、配置与结构化输出探测缓存', (tester) async {
    final keyStore = MemoryApiKeyStore();
    var callIdx = 0;
    final sentBodies = <Map<String, Object?>>[];
    final client = MockClient((req) async {
      callIdx++;
      sentBodies.add((jsonDecode(req.body) as Map).cast<String, Object?>());
      if (callIdx == 1) {
        return _jsonResp({
          'choices': [
            {
              'message': {'content': 'ok'},
            },
          ],
        });
      }
      if (callIdx == 2) {
        return _jsonResp({
          'choices': [
            {
              'message': {'content': '棋盘'},
            },
          ],
        });
      }
      return _jsonResp({
        'choices': [
          {
            'message': {'content': '{"ok": true}'},
          },
        ],
      });
    });

    await _pumpProviderSettings(tester, keyStore: keyStore, client: client);

    // 选 OpenAI Chat 预设，填 API Key，并选择思考等级「低」
    await tester.tap(find.text('OpenAI'));
    await _settle(tester);
    await _scrollTo(tester, find.widgetWithText(TextField, 'sk-...'));
    await tester.enterText(find.widgetWithText(TextField, 'sk-...'), 'sk-live-123');
    await _scrollTo(tester, find.text('低'));
    await tester.tap(find.text('低'));
    await _settle(tester);

    await _scrollTo(tester, find.text('检测并保存'));
    expect(find.text('开始检测连接'), findsNothing);
    expect(find.text('检测并保存'), findsOneWidget);
    await tester.tap(find.text('检测并保存'));
    await _settle(tester, frames: 12);

    expect(callIdx, 3);
    expect(sentBodies.every((b) => b['reasoning_effort'] == 'low'), isTrue);
    expect(sentBodies.every((b) => !b.containsKey('temperature')), isTrue);
    expect(sentBodies.every((b) => !b.containsKey('max_tokens')), isTrue);
    expect(await keyStore.read(ApiKeySlot.llm), 'sk-live-123');
    final db = openAndMigrateDb();
    final saved = readLlmSettings(db);
    db.close();
    expect(saved, isNotNull);
    expect(saved!.model, 'gpt-6.1-sol');
    expect(saved.reasoningEffort, ReasoningEffort.low);
    expect(saved.capabilities?.text, isTrue);
    expect(saved.capabilities?.vision, isTrue);
    expect(saved.capabilities?.structuredOutput, StructuredOutputMode.jsonSchema);
    await _scrollTo(tester, find.textContaining('严格 JSON Schema'));
    expect(find.textContaining('严格 JSON Schema'), findsOneWidget);
    expect(find.text('仍然保存'), findsNothing);
  });

  testWidgets('主模型检测失败（401）：默认不落库并展示「仍然保存」逃生口', (tester) async {
    final keyStore = MemoryApiKeyStore();
    final client = MockClient(
      (_) async => http.Response('{"error":{"message":"invalid api key"}}', 401),
    );

    await _pumpProviderSettings(tester, keyStore: keyStore, client: client);

    await tester.tap(find.text('OpenAI'));
    await _settle(tester);
    await _scrollTo(tester, find.widgetWithText(TextField, 'sk-...'));
    await tester.enterText(find.widgetWithText(TextField, 'sk-...'), 'sk-wrong');

    await _scrollTo(tester, find.text('检测并保存'));
    await tester.tap(find.text('检测并保存'));
    await _settle(tester, frames: 12);

    // 未通过检测：不覆盖安全存储和 DB，展示失败原因与「仍然保存」
    expect(await keyStore.read(ApiKeySlot.llm), isNull);
    var db = openAndMigrateDb();
    expect(readLlmSettings(db), isNull);
    db.close();
    await _scrollTo(tester, find.text('仍然保存'));
    expect(find.textContaining('认证失败'), findsOneWidget);
    expect(find.text('仍然保存'), findsOneWidget);

    // 显式点「仍然保存」后写入配置，且不写 capabilities 缓存
    await tester.tap(find.text('仍然保存'));
    await _settle(tester);

    expect(await keyStore.read(ApiKeySlot.llm), 'sk-wrong');
    db = openAndMigrateDb();
    final saved = readLlmSettings(db);
    db.close();
    expect(saved?.model, 'gpt-6.1-sol');
    expect(saved?.capabilities, isNull);
  });

  testWidgets('语音识别切到「本机」：主按钮切换为「保存配置」并直接落库', (tester) async {
    final keyStore = MemoryApiKeyStore();
    await _pumpProviderSettings(tester, keyStore: keyStore, slot: ProviderSlot.asr);

    await tester.tap(find.text('本机'));
    await _settle(tester);
    await _scrollTo(tester, find.text('保存配置'));
    expect(find.text('保存配置'), findsOneWidget);

    await tester.tap(find.text('保存配置'));
    await _settle(tester);

    final db = openAndMigrateDb();
    final saved = readAsrSettings(db);
    db.close();
    expect(saved?.engine, AsrEngine.local);
  });
}
