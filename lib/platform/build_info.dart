/// 编译期构建指纹（通过 `--dart-define` 注入，不修改 `pubspec.yaml` 版本号）。
///
/// 正式发版（推 `v*` tag）不传这些宏，界面只显示纯版本号（如 `1.1.0`）；
/// 测试版（`workflow_dispatch` 打的 `preview`）由 CI 注入通道、短 SHA 与构建时间，
/// 方便在手机「关于 Findr」与「获取测试版」弹窗中直接核对当前安装的构建。
library;

const String kBuildChannel = String.fromEnvironment('FINDR_CHANNEL');
const String kBuildCommit = String.fromEnvironment('FINDR_COMMIT');
const String kBuildTime = String.fromEnvironment('FINDR_BUILT_AT');

bool isPreviewBuild({String channel = kBuildChannel}) => channel == 'preview';

/// 供界面展示的版本串。正式版原样返回 [baseVersion]，测试版追加 `(preview · <sha>)`。
///
/// ⚠️ 只用于界面展示，**不要传给更新版本比较**（后者必须用原始 `rt.version`）。
String formatDisplayVersion(
  String baseVersion, {
  String channel = kBuildChannel,
  String commit = kBuildCommit,
}) {
  if (!isPreviewBuild(channel: channel)) return baseVersion;
  final sha = commit.trim();
  return sha.isEmpty ? '$baseVersion (preview)' : '$baseVersion (preview · $sha)';
}
