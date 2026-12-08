/// 「检查更新」查到新版本之后的那个弹窗：分成「一键更新」与「手动更新」两块。
///
/// **这里不做下载**：点完源就把活交给 `state/update_download.dart` 的控制器 ——
/// 下载在后台跑，进度看右下角的小图标（`ui/update_pill.dart`）。所以这个文件很小：
/// 它只负责「问清楚用户想要什么」和「兜底开浏览器」。
///
/// 三条界面上的硬约束（真机反馈改出来的，别再退回去）：
/// 1. **按钮横排** —— 竖着排四个按钮会把弹窗撑得又长又没主次；
/// 2. **浏览器兜底收进渠道按钮的右半格** —— 不再单独放「浏览器打开下载页」按钮：
///    每个渠道是一个分裂按钮，右半格 `↗` 就在浏览器打开该渠道的**发布页**
///    （长按同一个按钮也还是这条路，但界面上不再用一行字去教它）；
/// 3. **正文只显示 `---` 之前的更新说明**（`releaseNotesForApp`）—— 之后的安装须知
///    是给发布页读者看的，塞进弹窗既占地方又要跟着版本维护。
library;

import 'package:findr_core/findr_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../platform/update.dart';
import '../../state/update_check.dart';
import '../../state/update_download.dart';
import '../../theme/tokens.dart';
import '../../ui/kit.dart';

/// 弹窗里「开浏览器」这个选择（它不是某个渠道，单独当一种结果传出来）。
final class _BrowserChoice {
  const _BrowserChoice(this.url);

  final String url;
}

/// 发现新版本时弹「怎么更新」。用户点了某个源就交给控制器开始下载。
Future<void> showUpdateFlow(
  BuildContext context,
  WidgetRef ref, {
  required UpdateInfo info,
  required String currentLabel,
}) async {
  final channels = downloadChannels(info, accelPrefix: ref.read(updateAccelPrefixProvider));
  if (channels.isEmpty) return;
  final pick = await showDialog<Object?>(
    context: context,
    builder: (ctx) => _sourceDialog(ctx, info: info, currentLabel: currentLabel, channels: channels),
  );
  if (!context.mounted) return;
  switch (pick) {
    case UpdateChannel channel:
      await _startDownload(context, ref, info, channel);
    case _BrowserChoice(:final url):
      await _openUrl(context, url);
  }
}

AlertDialog _sourceDialog(
  BuildContext ctx, {
  required UpdateInfo info,
  required String currentLabel,
  required List<UpdateChannel> channels,
}) {
  final c = FindrColors.of(ctx);
  final isPreview = info.tag == previewTag;
  final notes = releaseNotesForApp(info.notes) ?? '暂无更新说明。';
  return AlertDialog(
    titlePadding: const EdgeInsets.fromLTRB(Spacing.four, Spacing.four, Spacing.four, 0),
    contentPadding: const EdgeInsets.fromLTRB(Spacing.four, Spacing.three, Spacing.four, Spacing.three),
    actionsPadding: const EdgeInsets.fromLTRB(Spacing.four, 0, Spacing.four, Spacing.two),
    title: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          isPreview ? '测试版（preview）' : '发现新版本 v${info.version}',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: c.text),
        ),
        const SizedBox(height: 2),
        Text('当前版本 $currentLabel', style: TextStyle(fontSize: 12, color: c.textMuted)),
      ],
    ),
    content: SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(notes, style: TextStyle(fontSize: 13, height: 1.55, color: c.textSecondary)),
          const SizedBox(height: Spacing.four),
          // 更新说明和「怎么装」是两件事，用一条线断开。`c.border` 在弹窗白底上
          // 淡到看不见（4% 黑），这里要 `borderStrong` 才画得出来。
          Container(height: 1, color: c.borderStrong),
          const SizedBox(height: Spacing.four),
          Text(
            '选择下载源',
            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: c.textSecondary),
          ),
          const SizedBox(height: Spacing.two),
          // 选源交给用户：两个源并列、一样大、**同一个样式** ——
          // 不设"默认源"的视觉暗示（真机上反馈过：把 GitHub 塞进"手动"里读着别扭）。
          Row(
            children: <Widget>[
              for (var i = 0; i < channels.length; i++) ...<Widget>[
                if (i > 0) const SizedBox(width: Spacing.two),
                Expanded(
                  child: _ChannelButton(
                    channel: channels[i],
                    onDownload: () => Navigator.of(ctx).pop(channels[i]),
                    onBrowser: () => Navigator.of(ctx).pop(
                      _BrowserChoice(
                        isPreview ? previewReleasePageUrl : releasePageFor(channels[i]),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    ),
    actions: <Widget>[
      TextButton(
        onPressed: () => Navigator.of(ctx).pop(),
        child: Text('稍后再说', style: TextStyle(color: c.textSecondary)),
      ),
    ],
  );
}

/// 一个下载渠道：左半开始应用内下载，右半直接在浏览器打开发布页。
///
/// 两半共用一张底、中间一条竖线 ⇒ 读起来是**一个控件**，弹窗里可点区域的数量
/// 没变（这正是当初把浏览器收进长按的原因）；不同的是它现在看得见。
/// 所以这里不用 `FindrButton`：它四角全圆，左半右缘的圆角缺口会在两半之间
/// 裂出一道白缝，四个圆角方块并排就是四个按钮（真机上就是这么裂开的）。
class _ChannelButton extends StatelessWidget {
  const _ChannelButton({
    required this.channel,
    required this.onDownload,
    required this.onBrowser,
  });

  final UpdateChannel channel;
  final VoidCallback onDownload;
  final VoidCallback onBrowser;

  @override
  Widget build(BuildContext context) {
    final c = FindrColors.of(context);
    final style = TextStyle(
      fontSize: 13,
      fontWeight: FontWeight.w600,
      letterSpacing: 0.1,
      color: c.text,
    );
    return Material(
      color: c.surfaceSunken,
      borderRadius: BorderRadius.circular(Radii.md),
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        height: 36,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            // 长按保留：老用户的手已经会了，不花一分钱
            Expanded(
              child: InkWell(
                onTap: onDownload,
                onLongPress: onBrowser,
                child: Center(
                  child: Text(
                    channel.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: style,
                  ),
                ),
              ),
            ),
            Container(width: 1, color: c.borderStrong),
            InkWell(
              onTap: onBrowser,
              child: SizedBox(
                width: 36,
                child: Center(
                  child: Icon(
                    Icons.open_in_new_rounded,
                    size: 16,
                    color: c.textSecondary,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 把源交给控制器。三种「不用重下」的情形在这里挡掉，别打断正在跑的任务。
Future<void> _startDownload(
  BuildContext context,
  WidgetRef ref,
  UpdateInfo info,
  UpdateChannel channel,
) async {
  final current = ref.read(updateDownloadProvider);
  if (current is UpdateDownloading) {
    _toast(context, '更新正在下载中，进度见右下角小图标');
    return;
  }
  final isPreview = info.tag == previewTag;
  if (!isPreview && current is UpdateReady && current.info.tag == info.tag) {
    _toast(context, '安装包已下载好，正在打开安装界面');
    await ref.read(updateDownloadProvider.notifier).install();
    return;
  }
  ref.read(updateDownloadProvider.notifier).start(
    info: info,
    channel: channel,
    forceRedownload: isPreview,
  );
  // 起下载不弹提示：控制器会立刻把状态切成「下载中」，右下角小图标自己出现并展开
  // （`ui/update_pill.dart`），再喊一句「已开始下载」就是同一件事说两遍。
}

/// 打开外部链接。**失败要说话** —— 静默失败会被当成「点了没反应」。
Future<void> _openUrl(BuildContext context, String url) async {
  var ok = false;
  try {
    ok = await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
  } catch (_) {
    ok = false;
  }
  if (!ok && context.mounted) _toast(context, '无法打开浏览器，请手动访问：$url');
}

void _toast(BuildContext context, String message) => showFindrToast(context, message);
