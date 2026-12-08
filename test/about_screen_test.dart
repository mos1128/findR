/// 「关于 Findr」独立页与设置页入口的验收网。
library;

import 'dart:convert';
import 'dart:io';

import 'package:findr_app/platform/app_paths.dart';
import 'package:findr_app/platform/build_info.dart';
import 'package:findr_app/platform/runtime.dart';
import 'package:findr_app/platform/secure.dart';
import 'package:findr_app/screens/settings/about_screen.dart';
import 'package:findr_app/screens/settings/settings_screen.dart';
import 'package:findr_app/state/update_check.dart';
import 'package:findr_app/state/update_download.dart';
import 'package:findr_app/theme/tokens.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

late Directory _root;

Future<void> settle(WidgetTester tester, {int frames = 10}) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 60));
  }
}

Future<void> pumpScreen(
  WidgetTester tester,
  Widget home, {
  String? updateTag,
  http.Client? httpClient,
}) async {
  addTearDown(() async {
    await tester.pumpWidget(const SizedBox.shrink());
    await settle(tester, frames: 2);
  });
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        apiKeyStoreProvider.overrideWithValue(MemoryApiKeyStore()),
        updateHintProvider.overrideWith((_) async => updateTag),
        if (httpClient != null) updateHttpClientProvider.overrideWithValue(httpClient),
      ],
      child: MaterialApp(
        locale: const Locale('zh'),
        supportedLocales: const <Locale>[Locale('zh')],
        localizationsDelegates: GlobalMaterialLocalizations.delegates,
        theme: buildFindrTheme(Brightness.light),
        home: home,
      ),
    ),
  );
  await settle(tester);
}

void main() {
  setUp(() async {
    _root = await Directory.systemTemp.createTemp('findr_about_');
    AppPaths.initWith(_root);
  });

  tearDown(() {
    AppPaths.resetForTest();
    try {
      if (_root.existsSync()) _root.deleteSync(recursive: true);
    } catch (_) {
      // Windows 上偶发句柄未释放，不影响结论
    }
  });

  testWidgets('设置页收拢为「关于 Findr」单入口，点击进入独立关于页并延续新版本提示', (tester) async {
    await pumpScreen(tester, const SettingsScreen(), updateTag: 'v9.9.9');

    // 原来的明细项已搬离设置主页
    expect(find.text('检查更新'), findsNothing);
    expect(find.text('开源仓库'), findsNothing);

    await tester.scrollUntilVisible(find.text('关于 Findr'), 200);
    await settle(tester, frames: 3);
    expect(find.text('关于 Findr'), findsOneWidget);
    expect(find.text('发现新版本 v9.9.9'), findsOneWidget);

    await tester.tap(find.text('关于 Findr'));
    await settle(tester);

    final about = find.byType(AboutScreen);
    expect(about, findsOneWidget);
    expect(find.descendant(of: about, matching: find.text('检查更新')), findsOneWidget);
    expect(
      find.descendant(of: about, matching: find.text('发现新版本 v9.9.9')),
      findsOneWidget,
    );
  });

  testWidgets('关于页包含全部功能项：检查更新、下载加速开关、开源仓库、开源许可与长按系统信息', (tester) async {
    await pumpScreen(tester, const AboutScreen());

    expect(find.text('Findr'), findsOneWidget);
    expect(find.text('检查更新'), findsOneWidget);
    expect(find.text('GitHub 下载加速'), findsOneWidget);
    expect(find.text('加速地址'), findsOneWidget);
    expect(find.text('开源仓库'), findsOneWidget);
    expect(find.text('开源许可'), findsOneWidget);

    // 开关 GitHub 下载加速会收起 / 展开加速地址框
    await tester.tap(find.byType(Switch));
    await settle(tester, frames: 4);
    expect(find.text('加速地址'), findsNothing);

    // 开源仓库弹窗列出 GitHub 与 Gitee
    await tester.tap(find.text('开源仓库'));
    await settle(tester, frames: 4);
    expect(find.text('GitHub'), findsOneWidget);
    expect(find.text('Gitee'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await settle(tester, frames: 4);

    // 长按应用身份弹出系统信息
    await tester.longPress(find.text('Findr'));
    await settle(tester, frames: 4);
    expect(find.text('系统信息'), findsOneWidget);
    await tester.tap(find.text('好'));
    await settle(tester, frames: 4);

    // 点击「开源许可」打开系统许可页，并包含补登的 SenseVoice
    await tester.tap(find.text('开源许可'));
    await settle(tester, frames: 12);
    final licensePage = find.byType(LicensePage);
    expect(licensePage, findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('SenseVoice'),
      300,
      scrollable: find.descendant(of: licensePage, matching: find.byType(Scrollable)).first,
    );
    expect(find.text('SenseVoice'), findsOneWidget);
  });

  testWidgets('长按系统信息内的「获取测试版」可拉取 preview 并弹出单渠道下载框', (tester) async {
    final mock = MockClient((req) async {
      return http.Response.bytes(
        utf8.encode(
          jsonEncode(<String, Object?>{
            'tag_name': 'preview',
            'body': '分支：feat/webdav\n提交：a1b2c3d · 测试包',
            'assets': <Map<String, Object?>>[
              <String, Object?>{
                'name': 'app-release.apk',
                'browser_download_url':
                    'https://github.com/mos1128/findR/releases/download/preview/app-release.apk',
              },
            ],
          }),
        ),
        200,
      );
    });

    await pumpScreen(tester, const AboutScreen(), httpClient: mock);

    await tester.longPress(find.text('Findr'));
    await settle(tester, frames: 4);
    expect(find.text('获取测试版'), findsOneWidget);

    await tester.tap(find.text('获取测试版'));
    await settle(tester, frames: 6);

    expect(find.text('测试版（preview）'), findsOneWidget);
    expect(find.textContaining('feat/webdav'), findsOneWidget);
    expect(find.text('GitHub'), findsOneWidget);
    expect(find.text('Gitee'), findsNothing);
  });

  test('formatDisplayVersion：正式版只显示版本号，测试版附带 preview 与短 commit', () {
    expect(formatDisplayVersion('1.1.0', channel: '', commit: 'd98f745'), '1.1.0');
    expect(
      formatDisplayVersion('1.1.0', channel: 'preview', commit: 'd98f745'),
      '1.1.0 (preview · d98f745)',
    );
    expect(
      formatDisplayVersion('1.1.0', channel: 'preview', commit: ''),
      '1.1.0 (preview)',
    );
  });
}
