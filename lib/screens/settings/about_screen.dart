/// 关于 Findr。
///
/// 收纳原设置页底部的整块「关于」功能：
/// - 应用身份与版本号（长按弹出系统信息）
/// - 检查更新与 GitHub 下载加速配置
/// - 开源仓库入口与开源许可（含运行时按需下载的 SenseVoice 模型声明）
library;

import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../platform/build_info.dart';
import '../../platform/runtime.dart';
import '../../platform/update.dart';
import '../../state/update_check.dart';
import '../../state/update_download.dart';
import '../../theme/tokens.dart';
import '../../ui/kit.dart';
import '../../ui/runtime_fallback.dart';
import 'update_flow.dart';

bool _extraLicensesRegistered = false;

/// 补登不在 pubspec 里的开源模型许可（SenseVoice 权重按需下载，Flutter 不会自动收进 NOTICES）。
void _ensureExtraLicensesRegistered() {
  if (_extraLicensesRegistered) return;
  _extraLicensesRegistered = true;
  LicenseRegistry.addLicense(() async* {
    yield const LicenseEntryWithLineBreaks(
      <String>['SenseVoice'],
      'SenseVoiceSmall (FunAudioLLM / Alibaba Group)\n'
      'https://github.com/FunAudioLLM/SenseVoice\n\n'
      '本机离线语音识别使用由 k2-fsa/sherpa-onnx 导出的 SenseVoiceSmall INT8 ONNX 模型权重，'
      '模型权重遵循上游 FunASR Model License 开源许可协议。',
    );
  });
}

class AboutScreen extends ConsumerStatefulWidget {
  const AboutScreen({super.key});

  @override
  ConsumerState<AboutScreen> createState() => _AboutScreenState();
}

class _AboutScreenState extends ConsumerState<AboutScreen> {
  bool _busy = false;

  /// GitHub 加速地址输入框（初值在第一次拿到运行时快照时填入，见 build）。
  final _accelCtrl = TextEditingController();
  bool _accelInited = false;
  Timer? _accelSaveTimer;

  @override
  void dispose() {
    _accelSaveTimer?.cancel();
    _accelCtrl.dispose();
    super.dispose();
  }

  /// 设置写库的统一兜底：失败要让用户知道，而不是静默留在旧值上。
  void _guarded(void Function() write) {
    try {
      write();
    } catch (e) {
      if (mounted) _toast('保存失败：${plainError(e)}');
    }
  }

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

  /// 版本展示串。正式版只显示版本号；测试版追加 `(preview · <sha>)`，
  /// 正式更新检查仍只使用原始 `rt.version`。
  String _versionLabel(RuntimeState rt) => formatDisplayVersion(rt.version ?? '1.0.0');

  /// 打开外部链接。**失败要说话** —— 静默失败会被当成「点了没反应」。
  Future<void> _openUrl(String url) async {
    var ok = false;
    try {
      ok = await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
    } catch (_) {
      ok = false;
    }
    if (!ok && mounted) _toast('无法打开浏览器，请手动访问：$url');
  }

  void _showDevDetails(RuntimeState rt) {
    final c = FindrColors.of(context);
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          '系统信息',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: c.text),
        ),
        content: SelectableText(
          '数据库文件：\n${rt.dbPath}\n\n'
          '版本号：${_versionLabel(rt)}\n'
          '${kBuildTime.isNotEmpty ? '构建时间：$kBuildTime (UTC+8)\n' : ''}'
          '图片处理：长边 ≤1600px，WebP 质量 0.8\n'
          '单卡图片上限：${rt.capture.maxAnalyzeImages} 张',
          style: TextStyle(fontSize: 12, height: 1.6, color: c.textSecondary),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: _busy
                ? null
                : () {
                    Navigator.of(ctx).pop();
                    unawaited(_checkPreviewUpdate(rt));
                  },
            child: Text('获取测试版', style: TextStyle(color: c.textSecondary)),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text('好', style: TextStyle(color: c.record)),
          ),
        ],
      ),
    );
  }

  /// 获取 GitHub 上的固定 `preview` 测试版（隐藏入口，仅在系统信息弹窗触发）。
  Future<void> _checkPreviewUpdate(RuntimeState rt) async {
    if (_busy) return;
    setState(() => _busy = true);
    final info = await fetchPreviewRelease(client: ref.read(updateHttpClientProvider));
    if (!mounted) return;
    setState(() => _busy = false);
    if (info != null) {
      unawaited(showUpdateFlow(context, ref, info: info, currentLabel: _versionLabel(rt)));
      return;
    }
    showDialog<void>(
      context: context,
      builder: (ctx) {
        final c = FindrColors.of(ctx);
        return _alert(
          ctx,
          title: '获取测试版',
          content: Text(
            '无法获取测试版信息。尚未发布测试版，或暂时无法连接 GitHub。',
            style: TextStyle(fontSize: 13, height: 1.5, color: c.textSecondary),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () {
                Navigator.of(ctx).pop();
                _openUrl(previewReleasePageUrl);
              },
              child: Text(
                '前往发布页',
                style: TextStyle(color: c.record, fontWeight: FontWeight.w600),
              ),
            ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text('取消', style: TextStyle(color: c.textSecondary)),
            ),
          ],
        );
      },
    );
  }

  /// 检查更新。**三态分别给三种说法**（理由见 `platform/update.dart` 文件头）——
  /// 「查不到」不许说成「已是最新」。
  Future<void> _checkUpdate(RuntimeState rt) async {
    final version = rt.version;
    if (version == null) {
      _dialog('检查更新', '无法读取当前版本号，请稍后重试。');
      return;
    }
    setState(() => _busy = true);
    UpdateCheckResult res;
    try {
      res = await checkForUpdate(
        currentVersion: version,
        currentBuild: int.tryParse(rt.buildNumber ?? '') ?? 0,
      );
    } catch (_) {
      res = const UpdateCheckFailed();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (!mounted) return;
    switch (res) {
      case UpdateAvailable(:final info):
        // 手动查到的结果同样记下来：首页与设置页红点跟着它走，不会说反话
        recordUpdateCheck(ref.read(dbProvider), latestTag: info.tag);
        ref.invalidate(updateHintProvider);
        // 怎么更新（选源 → 应用内下载 → 安装）整个交给 update_flow，这里只管「查」
        unawaited(showUpdateFlow(context, ref, info: info, currentLabel: _versionLabel(rt)));
      case UpToDate():
        recordUpdateCheck(ref.read(dbProvider), latestTag: null);
        ref.invalidate(updateHintProvider);
        _dialog('检查更新', '已是最新版本 ${_versionLabel(rt)}。');
      case UpdateCheckFailed():
        _showUpdateFailedDialog();
    }
  }

  void _showUpdateFailedDialog() {
    showDialog<void>(
      context: context,
      builder: (ctx) {
        final c = FindrColors.of(ctx);
        return _alert(
          ctx,
          title: '检查更新',
          content: Text(
            '无法读取更新信息，请稍后重试。',
            style: TextStyle(fontSize: 13, height: 1.5, color: c.textSecondary),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () {
                Navigator.of(ctx).pop();
                _openUrl(releasePageUrl);
              },
              child: Text(
                '前往下载页',
                style: TextStyle(color: c.record, fontWeight: FontWeight.w600),
              ),
            ),
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text('取消', style: TextStyle(color: c.textSecondary)),
            ),
          ],
        );
      },
    );
  }

  /// 开源仓库：GitHub / Gitee 两个入口，用系统浏览器打开。
  void _showRepoDialog() {
    showDialog<void>(
      context: context,
      builder: (ctx) {
        final c = FindrColors.of(ctx);
        return _alert(
          ctx,
          title: '开源仓库',
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              _repoTile(ctx, name: 'GitHub', url: githubRepoUrl),
              const SizedBox(height: Spacing.two),
              _repoTile(ctx, name: 'Gitee', url: giteeRepoUrl),
            ],
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: Text('关闭', style: TextStyle(color: c.textSecondary)),
            ),
          ],
        );
      },
    );
  }

  Widget _repoTile(BuildContext ctx, {required String name, required String url}) {
    final c = FindrColors.of(ctx);
    return InkWell(
      borderRadius: BorderRadius.circular(Radii.md),
      onTap: () {
        Navigator.of(ctx).pop();
        _openUrl(url);
      },
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: Spacing.three, vertical: Spacing.three),
        decoration: BoxDecoration(
          color: c.surfaceSunken,
          borderRadius: BorderRadius.circular(Radii.md),
        ),
        child: Row(
          children: <Widget>[
            Icon(Icons.code, size: 18, color: c.record),
            const SizedBox(width: Spacing.three),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    name,
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: c.text),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    url.replaceFirst(RegExp(r'^https?://'), ''),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: c.textMuted),
                  ),
                ],
              ),
            ),
            Icon(Icons.open_in_new_rounded, size: 18, color: c.textMuted),
          ],
        ),
      ),
    );
  }

  void _openLicenses(RuntimeState rt) {
    _ensureExtraLicensesRegistered();
    showLicensePage(
      context: context,
      applicationName: 'Findr',
      applicationVersion: _versionLabel(rt),
      applicationIcon: Padding(
        padding: const EdgeInsets.symmetric(vertical: Spacing.two),
        child: Image.asset('assets/branding/icon.png', width: 48, height: 48),
      ),
      applicationLegalese: 'GNU AGPL-3.0 · Copyright © 2026 mos',
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = FindrColors.of(context);
    final runtimeState = ref.watch(runtimeProvider);
    final rt = runtimeState.value;
    if (rt == null) {
      return RuntimeFallback(title: '关于 Findr', state: runtimeState);
    }

    final updateTag = ref.watch(updateHintProvider).value;
    final hasUpdate = updateTag != null;

    // 加速设置是本机偏好，直接读写 settings 表（不经过运行时快照，改完立即可用）
    final accelEnabled = readUpdateAccelEnabled(rt.driver);
    if (!_accelInited) {
      _accelCtrl.text = readUpdateAccelPrefix(rt.driver);
      _accelInited = true;
    }

    return Scaffold(
      appBar: const FindrTopBar(title: '关于 Findr'),
      body: ScreenBody.column(
        padding: const EdgeInsets.fromLTRB(Spacing.four, Spacing.four, Spacing.four, Spacing.six),
        children: <Widget>[
          // ── 应用身份（长按看系统信息）──────────────────────
          GestureDetector(
            onLongPress: () => _showDevDetails(rt),
            behavior: HitTestBehavior.opaque,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: Spacing.three),
              child: Column(
                children: <Widget>[
                  // 图标本体自带透明圆角（`tool/gen_icons.dart` 生成的 1024 主图），
                  // 别再套一层圆角容器 —— 两层圆角对不齐，边上会露出底色。
                  Image.asset(
                    'assets/branding/icon.png',
                    width: 64,
                    height: 64,
                  ),
                  const SizedBox(height: Spacing.three),
                  Text(
                    'Findr',
                    style: TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w700,
                      letterSpacing: -0.3,
                      color: c.text,
                    ),
                  ),
                  const SizedBox(height: Spacing.one),
                  Text(
                    '版本 ${_versionLabel(rt)}',
                    style: TextStyle(fontSize: 13, color: c.textMuted),
                  ),
                ],
              ),
            ),
          ),

          // ── 更新 ──────────────────────────────────────
          Panel(
            title: '更新',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                ListRow(
                  title: '检查更新',
                  // 已经知道有新版本时，直接把版本报出来（红点配上这句话才不靠猜）。
                  subtitle: _busy
                      ? '正在检查…'
                      : hasUpdate
                      ? '发现新版本 $updateTag'
                      : null,
                  onTap: _busy ? null : () => _checkUpdate(rt),
                  right: _busy
                      ? SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2, color: c.record),
                        )
                      : Row(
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
                const FindrDivider(),
                ListRow(
                  title: 'GitHub 下载加速',
                  right: Switch(
                    value: accelEnabled,
                    onChanged: (v) => _guarded(() {
                      writeUpdateAccel(rt.driver, enabled: v, prefix: _accelCtrl.text);
                      ref.invalidate(updateAccelPrefixProvider);
                      setState(() {});
                    }),
                  ),
                ),
                if (accelEnabled)
                  // 左右用 Spacing.two：ListRow 的横向内边距就是 8，
                  // 合起来才和上面的「GitHub 下载加速」左右对齐（真机反馈）。
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      Spacing.two,
                      Spacing.two,
                      Spacing.two,
                      Spacing.three,
                    ),
                    child: FindrField(
                      label: '加速地址',
                      controller: _accelCtrl,
                      placeholder: 'https://gh-proxy.com/',
                      onChanged: (v) {
                        // 逐键写库没有必要：停手 400ms 后再落一次
                        _accelSaveTimer?.cancel();
                        _accelSaveTimer = Timer(const Duration(milliseconds: 400), () {
                          if (!mounted) return;
                          _guarded(() {
                            writeUpdateAccel(rt.driver, enabled: true, prefix: v);
                            ref.invalidate(updateAccelPrefixProvider);
                          });
                        });
                      },
                    ),
                  ),
              ],
            ),
          ),

          // ── 开源 ──────────────────────────────────────
          Panel(
            title: '开源',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                ListRow(
                  title: '开源仓库',
                  onTap: _showRepoDialog,
                  right: Icon(Icons.chevron_right_rounded, size: 20, color: c.textMuted),
                ),
                const FindrDivider(),
                ListRow(
                  title: '开源许可',
                  onTap: () => _openLicenses(rt),
                  right: Icon(Icons.chevron_right_rounded, size: 20, color: c.textMuted),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
