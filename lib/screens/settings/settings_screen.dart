/// 设置主页。
///
/// 正式商用发版标准架构：
/// - 模型服务：LLM 与 ASR 状态
/// - 智能偏好：多模态分析、搜索智能解答、提示词
/// - 空间与分类：位置树与分类管理
/// - 数据与维护：备份恢复与后台队列诊断
/// - 关于：独立二级页（版本信息、检查更新、下载加速、开源仓库与开源许可）
library;

import 'dart:async';

import 'package:findr_core/findr_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../platform/build_info.dart';
import '../../platform/runtime.dart';
import '../../selfcheck/self_check_screen.dart';
import '../../state/update_check.dart';
import '../../theme/tokens.dart';
import '../../ui/kit.dart';
import 'about_screen.dart';
import 'archived_screen.dart';
import 'backup_screen.dart';
import 'categories_screen.dart';
import 'locations_screen.dart';
import 'prompts_screen.dart';
import 'provider_settings_screen.dart';

class SettingsScreen extends ConsumerStatefulWidget {
  const SettingsScreen({super.key});

  @override
  ConsumerState<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends ConsumerState<SettingsScreen> {
  bool _busy = false;

  /// 设置写库的统一兜底：失败要让用户知道，而不是静默留在旧值上。
  void _guarded(void Function() write) {
    try {
      write();
    } catch (e) {
      if (mounted) _toast('保存失败：${plainError(e)}');
    }
  }

  RuntimeState get _rt {
    final v = ref.read(runtimeProvider).value;
    if (v == null) throw StateError('运行时尚未就绪');
    return v;
  }

  Future<void> _run(Future<String?> Function(RuntimeState rt) body, {String? title}) async {
    setState(() => _busy = true);
    try {
      final msg = await body(_rt);
      if (mounted && msg != null) _dialog(title ?? '完成', msg);
    } catch (e) {
      if (mounted) _dialog(title == null ? '失败' : '$title失败', plainError(e));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 本页统一的弹窗外壳（底色与标题样式只在这一处，别在各弹窗里各写一份）。
  AlertDialog _alert(
    BuildContext ctx, {
    required String title,
    required Widget content,
    required List<Widget> actions,
  }) {
    final c = FindrColors.of(ctx);
    return AlertDialog(
      title: Text(
        title,
        style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: c.text),
      ),
      content: content,
      actions: actions,
    );
  }

  void _dialog(String title, String body) {
    showDialog<void>(
      context: context,
      builder: (ctx) => _alert(
        ctx,
        title: title,
        content: Text(
          body,
          style: TextStyle(fontSize: 13, height: 1.5, color: FindrColors.of(ctx).textSecondary),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(
              '确定',
              style: TextStyle(color: FindrColors.of(ctx).record, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }

  void _toast(String message) => showFindrToast(context, message);

  /// 版本展示串（与「关于 Findr」页口径一致）。
  String _versionLabel(RuntimeState rt) => formatDisplayVersion(rt.version ?? '1.0.0');

  Future<void> _push(Widget screen) async {
    await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => screen));
    if (mounted) setState(() {});
  }

  void _showDiagnosticsSheet() {
    final c = FindrColors.of(context);
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: c.surface,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(Radii.xl)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            Spacing.four,
            Spacing.three,
            Spacing.four,
            Spacing.five,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Center(
                child: Container(
                  width: 36,
                  height: 4,
                  margin: const EdgeInsets.only(bottom: Spacing.three),
                  decoration: BoxDecoration(
                    color: c.borderStrong,
                    borderRadius: BorderRadius.circular(Radii.pill),
                  ),
                ),
              ),
              Text(
                '处理队列与系统诊断',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: c.text),
              ),
              const SizedBox(height: Spacing.four),
              FindrButton(
                title: '推进解析队列',
                variant: FindrButtonVariant.secondary,
                loading: _busy,
                onPressed: () {
                  Navigator.of(ctx).pop();
                  _run((rt) async {
                    final res = await runQueueNow(rt);
                    if (res == null) return '尚未配置主模型，队列未执行。';
                    return '已处理 ${res.processed} 条，入库 ${res.settled} 条'
                        '${res.failed > 0 ? '，待重试 ${res.failed} 条' : ''}'
                        '${res.skippedNoAsr > 0 ? '，${res.skippedNoAsr} 条等待语音转写' : ''}。';
                  }, title: '处理队列');
                },
              ),
              const SizedBox(height: Spacing.two),
              FindrButton(
                title: '重试未完成的语音转写',
                variant: FindrButtonVariant.secondary,
                loading: _busy,
                onPressed: () {
                  Navigator.of(ctx).pop();
                  _run((rt) async {
                    // 没配主模型时 requireDeps 会抛，这里先挡一道 —— 两条队列入口的提示要一致，
                    // 否则会出现「推进队列」说人话、「语音转写重试」却甩出 Bad state。
                    if (!llmConfigured(rt.llm)) return '尚未配置主模型，转写未执行。';
                    final res = await retryAllTranscriptions(requireDeps(rt));
                    await ref.read(runtimeProvider.notifier).refresh();
                    return '重置 ${res.reset} 条任务，已成功完成 ${res.run.settled} 条。';
                  }, title: '语音转写重试');
                },
              ),
              const SizedBox(height: Spacing.two),
              FindrButton(
                title: '运行系统诊断与自检',
                variant: FindrButtonVariant.ghost,
                icon: Icons.health_and_safety_outlined,
                onPressed: () {
                  Navigator.of(ctx).pop();
                  _push(const SelfCheckScreen());
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = FindrColors.of(context);
    final rt = ref.watch(runtimeProvider).value;
    if (rt == null) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }

    final llmName = rt.llm == null
        ? '未配置'
        : '${rt.llm!.model}（${rt.llm!.providerType.wire}）';
    // 本机那条路没有模型名，只有「下没下」这一个状态值得说 —— 它决定转写能不能跑
    final asr = rt.asr;
    final asrName = asr == null
        ? '未配置'
        : asr.engine == AsrEngine.local
        ? (asrReady(asr) ? '本机 · 模型已下载' : '本机 · 模型尚未下载')
        : (asr.model.isEmpty ? '未配置' : asr.model);

    // 首页齿轮上那个点的含义靠这一行补上：进了设置页，「关于 Findr」上也有同一个点。
    // 只用 `value`：静默检查还没回来时不打点，别让用户白跑一趟。
    final updateTag = ref.watch(updateHintProvider).value;
    final hasUpdate = updateTag != null;

    return Scaffold(
      appBar: FindrTopBar(title: '设置'),
      body: ScreenBody.column(
        padding: const EdgeInsets.fromLTRB(Spacing.four, Spacing.four, Spacing.four, Spacing.six),
        children: <Widget>[
          // ── 模型服务 ──────────────────────────────────
          Panel(
            title: '模型服务',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                ListRow(
                  title: '主模型 (LLM)',
                  subtitle: llmName,
                  onTap: () => _push(const ProviderSettingsScreen(initialSlot: ProviderSlot.llm)),
                  right: Icon(Icons.chevron_right_rounded, size: 20, color: c.textMuted),
                ),
                FindrDivider(),
                ListRow(
                  title: '语音识别 (ASR)',
                  subtitle: asrName,
                  onTap: () => _push(const ProviderSettingsScreen(initialSlot: ProviderSlot.asr)),
                  right: Icon(Icons.chevron_right_rounded, size: 20, color: c.textMuted),
                ),
              ],
            ),
          ),

          // ── 智能偏好 ──────────────────────────────────
          Panel(
            title: '智能偏好',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                ListRow(
                  title: '多模态图片分析',
                  subtitle: '录入图片时自动解析画面与文字',
                  right: Switch(
                    value: rt.capture.visionDefault,
                    onChanged: (v) => _guarded(() {
                      writeCaptureSettings(
                        rt.driver,
                        CaptureSettings(
                          visionDefault: v,
                          maxAnalyzeImages: rt.capture.maxAnalyzeImages,
                        ),
                      );
                      unawaited(ref.read(runtimeProvider.notifier).refresh());
                    }),
                  ),
                ),
                FindrDivider(),
                ListRow(
                  title: '搜索智能解答',
                  subtitle: '检索时综合多条记忆，直接给答复',
                  right: Switch(
                    value: rt.search.autoAnswer,
                    onChanged: (v) => _guarded(() {
                      writeSearchSettings(rt.driver, SearchSettings(autoAnswer: v));
                      unawaited(ref.read(runtimeProvider.notifier).refresh());
                    }),
                  ),
                ),
                FindrDivider(),
                ListRow(
                  title: '提示词',
                  onTap: () => _push(const PromptsScreen()),
                  right: Icon(Icons.chevron_right_rounded, size: 20, color: c.textMuted),
                ),
              ],
            ),
          ),

          // ── 外观 ──────────────────────────────────────
          Panel(
            title: '外观',
            child: Wrap(
              spacing: Spacing.two,
              runSpacing: Spacing.two,
              children: <Widget>[
                for (final mode in ThemeModePreference.values)
                  FindrChip(
                    label: mode.label,
                    dense: true,
                    active: rt.appearance.themeMode == mode,
                    onPressed: () => _guarded(() {
                      writeAppearanceSettings(
                        rt.driver,
                        AppearanceSettings(themeMode: mode),
                      );
                      unawaited(ref.read(runtimeProvider.notifier).refresh());
                    }),
                  ),
              ],
            ),
          ),

          // ── 空间与分类 ──────────────────────────────────
          Panel(
            title: '空间与分类',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                ListRow(
                  title: '空间位置树',
                  onTap: () => _push(const LocationsScreen()),
                  right: Icon(Icons.chevron_right_rounded, size: 20, color: c.textMuted),
                ),
                FindrDivider(),
                ListRow(
                  title: '分类标签',
                  onTap: () => _push(const CategoriesScreen()),
                  right: Icon(Icons.chevron_right_rounded, size: 20, color: c.textMuted),
                ),
              ],
            ),
          ),

          // ── 数据与维护 ──────────────────────────────────
          Panel(
            title: '数据与维护',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                ListRow(
                  title: '数据备份与恢复',
                  onTap: () => _push(const BackupScreen()),
                  right: Icon(Icons.chevron_right_rounded, size: 20, color: c.textMuted),
                ),
                FindrDivider(),
                ListRow(
                  title: '已归档',
                  onTap: () => _push(const ArchivedScreen()),
                  right: Icon(Icons.chevron_right_rounded, size: 20, color: c.textMuted),
                ),
                FindrDivider(),
                ListRow(
                  title: '处理队列与诊断',
                  onTap: _showDiagnosticsSheet,
                  right: Icon(Icons.chevron_right_rounded, size: 20, color: c.textMuted),
                ),
              ],
            ),
          ),

          // ── 关于 ──────────────────────────────────────
          // 完整关于模块（版本详情、检查更新、下载加速、开源仓库与开源许可）收进独立二级页；
          // 有新版本时在这里同步亮红点与版本号，保持「首页齿轮 → 设置 → 关于 → 检查更新」的红点链路。
          Panel(
            padding: const EdgeInsets.symmetric(
              horizontal: Spacing.four,
              vertical: Spacing.two,
            ),
            child: ListRow(
              // 图标本体自带透明圆角（`tool/gen_icons.dart` 生成的 1024 主图），
              // 别再套一层圆角容器 —— 两层圆角对不齐，边上会露出底色。
              leading: Image.asset(
                'assets/branding/icon.png',
                width: 32,
                height: 32,
              ),
              title: '关于 Findr',
              subtitle: hasUpdate
                  ? '发现新版本 $updateTag'
                  : '版本 ${_versionLabel(rt)}',
              onTap: () => _push(const AboutScreen()),
              right: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  if (hasUpdate) ...<Widget>[
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(color: c.danger, shape: BoxShape.circle),
                    ),
                    const SizedBox(width: Spacing.two),
                  ],
                  Icon(Icons.chevron_right_rounded, size: 20, color: c.textMuted),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
