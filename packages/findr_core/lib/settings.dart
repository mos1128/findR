/// 设置项的**唯一权威定义**。
///
/// DB 的 `settings` 表存这里定义的用户设置；API Key 只进 SecureStore（键 `llm` / `asr`），
/// 不写进 settings。备份导出时 settings 是整表快照，API Key 走 `apiKeys` 单独字段。
///
/// 历史上有个 `pipeline` 键（只装「低置信确认阈值」），它连整条「待确认」功能一起删掉了。
/// 老安装的 settings 表里会残留一行没人读的 `pipeline` JSON
/// —— **无害，不做迁移**；设置表整表进备份，这行残留也会跟着走，导入时照旧插进表，没人读。
///
/// ⚠️ **本节最重要的一条**：
/// 不能「结构类型直接当类型用」，
/// 缺字段就是 `undefined`；`{...DEFAULTS, ...(stored ?? {})}` 是**浅合并**。
/// Dart 没有结构类型，所以这里为每个设置项写了显式的 `fromJson`，
/// 并**逐字复刻浅合并的语义**（`containsKey` 判断，键在就取它、哪怕值是 null）。
library;

import 'db/driver.dart';
import 'db/settings.dart' as db_settings;
import 'providers/capabilities.dart';
import 'providers/transport.dart';
import 'providers/types.dart';

/// settings 表的键名。**这就是存在库里的字面值，改不得。**
abstract final class SettingsKeys {
  static const String llm = 'llm';
  static const String asr = 'asr';
  static const String capture = 'capture';
  static const String search = 'search';
  static const String appearance = 'appearance';

  /// 用户改过的提示词正文（`prompts/overrides.dart`）。
  static const String prompts = 'prompts';
}

/// 设备本地状态：**不进备份，导入时也不覆盖本机**。
///
/// 前两项是自动更新检查的节流时间与上次看到的 tag，用户看不到；
/// 换机后应由本机重新检查，跟着备份走没有意义。
/// 最近搜索同理：换台手机，搜过什么也该从零开始。
const String kUpdateCheckAtKey = 'update_check_at';
const String kUpdateLatestTagKey = 'update_latest_tag';
const String kRecentSearchesKey = 'recent_searches';

/// WebDAV 连接配置（不含密码，密码只存系统安全存储）。
///
/// 属于设备本地状态：换机时用户通常先配好新机的 WebDAV 再拉云端备份，
/// 如果备份里带着旧配置并覆盖回来，反而会把刚连上的配置冲掉。
const String kWebDavSettingsKey = 'webdav';

const Set<String> deviceLocalSettingKeys = <String>{
  kUpdateCheckAtKey,
  kUpdateLatestTagKey,
  kRecentSearchesKey,
  kWebDavSettingsKey,
};

/// 主模型能力探测的缓存（存在 `llm` 设置里的 `capabilities` 字段）。
final class CapabilityCache {
  const CapabilityCache({
    required this.vision,
    required this.visionDetail,
    required this.probedAt,
    required this.probedModel,
    this.text,
    this.textDetail,
    this.visionStatus,
    this.structuredOutput,
    this.structuredOutputDetail,
  });

  /// 纯文本连通性：跑通就说明「地址 / Key / 模型名」这几样没配错，
  /// 图片与音频失败就只剩「能力缺失」一种解释。旧缓存里可能没有这一项。
  final bool? text;
  final String? textDetail;

  final bool vision;
  final String visionDetail;

  /// 图片能力的完整结论，用来在 UI 上区分「不支持」与「没测出来」。
  final CapabilityStatus? visionStatus;

  /// 协议级结构化输出支持档位（`json_schema` / `json_object` / `none`）；旧缓存为 null。
  final StructuredOutputMode? structuredOutput;
  final String? structuredOutputDetail;

  /// ⚠️ **写它的人必须用 `util/iso.dart` 的 `isoUtc()`** ——
  /// 与库里其余时间列同口径。
  final String probedAt;

  /// 探测时的模型名；与当前模型不一致即视为过期，需要重探。
  final String probedModel;

  Map<String, Object?> toJson() => {
    if (text != null) 'text': text,
    if (textDetail != null) 'textDetail': textDetail,
    'vision': vision,
    'visionDetail': visionDetail,
    if (visionStatus != null) 'visionStatus': visionStatus!.wire,
    if (structuredOutput != null) 'structuredOutput': structuredOutput!.wire,
    if (structuredOutputDetail != null) 'structuredOutputDetail': structuredOutputDetail,
    'probedAt': probedAt,
    'probedModel': probedModel,
  };

  static CapabilityCache? fromJson(Object? raw) {
    final map = asMap(raw);
    if (map == null) return null;
    final vision = map['vision'];
    final visionDetail = map['visionDetail'];
    final probedAt = map['probedAt'];
    final probedModel = map['probedModel'];
    if (vision is! bool || visionDetail is! String || probedAt is! String || probedModel is! String) {
      // 缓存的形状不对就整条丢掉 —— 调用方会把它当成「没探过」，重探一次而已
      return null;
    }
    return CapabilityCache(
      vision: vision,
      visionDetail: visionDetail,
      probedAt: probedAt,
      probedModel: probedModel,
      text: map['text'] is bool ? map['text'] as bool : null,
      textDetail: map['textDetail'] is String ? map['textDetail'] as String : null,
      visionStatus: CapabilityStatus.fromWire(map['visionStatus']),
      structuredOutput: StructuredOutputMode.fromWire(map['structuredOutput']),
      structuredOutputDetail: map['structuredOutputDetail'] is String
          ? map['structuredOutputDetail'] as String
          : null,
    );
  }
}

/// 主 LLM 的配置。
final class LlmSettings {
  const LlmSettings({
    required this.providerType,
    required this.model,
    this.baseUrl,
    this.userAgent,
    this.reasoningEffort,
    this.capabilities,
  });

  /// 取值支持 `Anthropic` / `OpenAI Chat` / `OpenAI Response`（`ProviderType.wire`）。
  final ProviderType providerType;

  final String? baseUrl;
  final String model;
  final String? userAgent;

  /// 思考等级；null 表示不传，由服务商按默认处理。
  final ReasoningEffort? reasoningEffort;

  final CapabilityCache? capabilities;

  Map<String, Object?> toJson() => {
    'providerType': providerType.wire,
    if (baseUrl != null) 'baseUrl': baseUrl,
    'model': model,
    if (userAgent != null) 'userAgent': userAgent,
    if (reasoningEffort != null) 'reasoningEffort': reasoningEffort!.wire,
    if (capabilities != null) 'capabilities': capabilities!.toJson(),
  };

  static LlmSettings? fromJson(Object? raw) {
    final map = asMap(raw);
    if (map == null) return null;
    return LlmSettings(
      // 值不合规时退回 OpenAI Chat：它是「用户自填 baseUrl 的兼容端点」这条主路径的协议，
      // 也是设置页的默认项。**别改成「未知值就报错」** —— 那会让读坏值的用户直接崩；
      // 退化成可用配置更安全，最多是协议选错（用户在设置页看得见）。
      providerType: ProviderType.fromWireOr(map['providerType'], ProviderType.openaiCompat),
      model: map['model'] is String ? map['model'] as String : '',
      baseUrl: map['baseUrl'] is String ? map['baseUrl'] as String : null,
      userAgent: map['userAgent'] is String ? map['userAgent'] as String : null,
      reasoningEffort: ReasoningEffort.fromWire(map['reasoningEffort']),
      capabilities: CapabilityCache.fromJson(map['capabilities']),
    );
  }
}

/// 语音转写在哪台机器上跑。
///
/// [cloud] 走 OpenAI 兼容的 `/audio/transcriptions`，要地址、要 Key；
/// [local] 用本机模型，不联网、不要 Key。
enum AsrEngine {
  cloud('cloud'),
  local('local');

  const AsrEngine(this.wire);

  /// 落设置的字面值 —— **这就是格式，改不得**。
  final String wire;

  /// 认不出来就当云端：老数据里没有这个键，语义正好是「以前只有云端」。
  static AsrEngine fromWireOr(Object? value, AsrEngine fallback) {
    for (final engine in values) {
      if (engine.wire == value) return engine;
    }
    return fallback;
  }
}

/// 语音转写的配置。
///
/// 云端那条路的协议**只有** OpenAI Chat 一个（Anthropic 协议没有音频输入）；
/// [engine] 决定这组设置是「发给云端」还是「本机跑」。
/// **两套参数同时留着**：本机切回云端时不必让人把地址和模型名再填一遍。
final class AsrSettings {
  const AsrSettings({required this.model, this.baseUrl, this.engine = AsrEngine.cloud});

  final String? baseUrl;
  final String model;
  final AsrEngine engine;

  /// 只有云端那条路需要地址与 Key；缺任何一项都算没配好。
  bool get ready =>
      engine == AsrEngine.local || (model.isNotEmpty && baseUrl != null && baseUrl!.isNotEmpty);

  Map<String, Object?> toJson() => {
    'engine': engine.wire,
    if (baseUrl != null) 'baseUrl': baseUrl,
    'model': model,
  };

  static AsrSettings? fromJson(Object? raw) {
    final map = asMap(raw);
    if (map == null) return null;
    return AsrSettings(
      model: map['model'] is String ? map['model'] as String : '',
      baseUrl: map['baseUrl'] is String ? map['baseUrl'] as String : null,
      engine: AsrEngine.fromWireOr(map['engine'], AsrEngine.cloud),
    );
  }
}

final class CaptureSettings {
  const CaptureSettings({
    required this.visionDefault,
    required this.maxAnalyzeImages,
  });

  /// 图片分析开关的默认值（需求 5.1：默认开）。
  ///
  /// 每次录入都从这里取值；弹窗里的临时切换只作用于当次，不写回设置。
  final bool visionDefault;

  /// 单卡送模型分析的图片张数上限。需求把「可配 N 张」列为非 MVP，这里是固定护栏。
  final int maxAnalyzeImages;

  Map<String, Object?> toJson() => {
    'visionDefault': visionDefault,
    'maxAnalyzeImages': maxAnalyzeImages,
  };
}

const CaptureSettings defaultCaptureSettings = CaptureSettings(
  visionDefault: true,
  maxAnalyzeImages: 6,
);

/// 检索行为开关。
///
/// [autoAnswer] 是把 L2 从「手动点」改成「自动补」的开关，默认**关**。
/// 关的理由不是省钱（单次多花的 token 换算下来约 0.17 分，可忽略），而是两条：
/// 1. **隐私**：L2 会把最多 8 条命中片段发给模型。关着的时候，用户不点按钮就
///    **不外发任何记忆内容**；开着等于每次搜索都外发。
///    对一个「本地记忆库」来说这是性质变化，必须由用户自己选。
/// 2. **冗余**：有结果时 L1 的卡片列表往往已经够用，一段总结常常只是把可扫的列表
///    复述成要读的文字。
///
/// 开启后答案**追加在列表下方**（不是置顶）—— 渐进式返回时置顶会把列表推下去，形成跳动。
final class SearchSettings {
  const SearchSettings({required this.autoAnswer});

  final bool autoAnswer;

  Map<String, Object?> toJson() => {'autoAnswer': autoAnswer};
}

const SearchSettings defaultSearchSettings = SearchSettings(autoAnswer: false);

/// 主题模式。wire 值是**存在库里的字面值**，改不得；新值只能追加。
enum ThemeModePreference {
  dark('dark', '暗色'),
  light('light', '亮色'),
  system('system', '跟随系统');

  const ThemeModePreference(this.wire, this.label);

  final String wire;

  /// 给界面直接显示的中文名。
  final String label;

  /// 坏值/缺省一律跟随系统 —— 这和加这个设置之前的行为一致。
  static ThemeModePreference fromWire(Object? raw) => switch (raw) {
    'dark' => dark,
    'light' => light,
    _ => system,
  };
}

final class AppearanceSettings {
  const AppearanceSettings({required this.themeMode});

  final ThemeModePreference themeMode;

  Map<String, Object?> toJson() => {'themeMode': themeMode.wire};
}

const AppearanceSettings defaultAppearanceSettings = AppearanceSettings(
  themeMode: ThemeModePreference.system,
);

AppearanceSettings readAppearanceSettings(SqliteDriver db) {
  final stored = asMap(db_settings.getSetting<Object?>(db, SettingsKeys.appearance));
  return AppearanceSettings(
    themeMode: ThemeModePreference.fromWire(stored?['themeMode']),
  );
}

void writeAppearanceSettings(SqliteDriver db, AppearanceSettings value) {
  db_settings.setSetting(db, SettingsKeys.appearance, value.toJson());
}

/// 浅合并：**键在就用它的值（哪怕值是 null）**，键不在才用默认值。
bool _mergeBool(Map<String, Object?>? stored, String key, bool fallback) {
  if (stored == null || !stored.containsKey(key)) return fallback;
  final value = stored[key];
  return value is bool ? value : fallback;
}

int _mergeInt(Map<String, Object?>? stored, String key, int fallback) {
  if (stored == null || !stored.containsKey(key)) return fallback;
  final value = asInt(stored[key]);
  return value ?? fallback;
}

SearchSettings readSearchSettings(SqliteDriver db) {
  final stored = asMap(db_settings.getSetting<Object?>(db, SettingsKeys.search));
  return SearchSettings(
    autoAnswer: _mergeBool(stored, 'autoAnswer', defaultSearchSettings.autoAnswer),
  );
}

void writeSearchSettings(SqliteDriver db, SearchSettings value) {
  db_settings.setSetting(db, SettingsKeys.search, value.toJson());
}

LlmSettings? readLlmSettings(SqliteDriver db) =>
    LlmSettings.fromJson(db_settings.getSetting<Object?>(db, SettingsKeys.llm));

void writeLlmSettings(SqliteDriver db, LlmSettings value) {
  db_settings.setSetting(db, SettingsKeys.llm, value.toJson());
}

AsrSettings? readAsrSettings(SqliteDriver db) =>
    AsrSettings.fromJson(db_settings.getSetting<Object?>(db, SettingsKeys.asr));

void writeAsrSettings(SqliteDriver db, AsrSettings value) {
  db_settings.setSetting(db, SettingsKeys.asr, value.toJson());
}

CaptureSettings readCaptureSettings(SqliteDriver db) {
  final stored = asMap(db_settings.getSetting<Object?>(db, SettingsKeys.capture));
  return CaptureSettings(
    visionDefault: _mergeBool(stored, 'visionDefault', defaultCaptureSettings.visionDefault),
    maxAnalyzeImages: _mergeInt(stored, 'maxAnalyzeImages', defaultCaptureSettings.maxAnalyzeImages),
  );
}

void writeCaptureSettings(SqliteDriver db, CaptureSettings value) {
  db_settings.setSetting(db, SettingsKeys.capture, value.toJson());
}

/// WebDAV 云备份配置（非机密字段；密码只存安全存储）。
final class WebDavSettings {
  const WebDavSettings({
    required this.url,
    required this.username,
    this.remoteDir = defaultRemoteDir,
    this.keepCount = defaultKeepCount,
    this.lastBackupAt,
  });

  static const String defaultRemoteDir = 'findR';
  static const int defaultKeepCount = 5;

  final String url;
  final String username;

  /// 远端相对目录（如 `findR` 或 `backups/findR`）；空串表示直接放在根地址下。
  final String remoteDir;

  /// 云端保留的自动命名备份份数（`0` 表示不自动清理）。
  final int keepCount;

  /// 最近一次成功上传的 UTC ISO 时间戳（`isoUtc()` 口径）。
  final String? lastBackupAt;

  bool get configured => url.trim().isNotEmpty;

  WebDavSettings copyWith({
    String? url,
    String? username,
    String? remoteDir,
    int? keepCount,
    String? lastBackupAt,
    bool clearLastBackupAt = false,
  }) => WebDavSettings(
    url: url ?? this.url,
    username: username ?? this.username,
    remoteDir: remoteDir ?? this.remoteDir,
    keepCount: keepCount ?? this.keepCount,
    lastBackupAt: clearLastBackupAt ? null : (lastBackupAt ?? this.lastBackupAt),
  );

  Map<String, Object?> toJson() => <String, Object?>{
    'url': url,
    'username': username,
    'remoteDir': remoteDir,
    'keepCount': keepCount,
    if (lastBackupAt != null) 'lastBackupAt': lastBackupAt,
  };

  static WebDavSettings? fromJson(Object? raw) {
    final map = asMap(raw);
    if (map == null) return null;
    final url = map['url'] is String ? (map['url'] as String).trim() : '';
    if (url.isEmpty) return null;
    final username = map['username'] is String ? (map['username'] as String).trim() : '';
    final remoteDir = map['remoteDir'] is String
        ? (map['remoteDir'] as String).trim()
        : defaultRemoteDir;
    final rawKeep = asInt(map['keepCount']);
    final keepCount = rawKeep != null && rawKeep >= 0 ? rawKeep : defaultKeepCount;
    final lastBackupAt = map['lastBackupAt'] is String && (map['lastBackupAt'] as String).isNotEmpty
        ? map['lastBackupAt'] as String
        : null;
    return WebDavSettings(
      url: url,
      username: username,
      remoteDir: remoteDir,
      keepCount: keepCount,
      lastBackupAt: lastBackupAt,
    );
  }
}

WebDavSettings? readWebDavSettings(SqliteDriver db) =>
    WebDavSettings.fromJson(db_settings.getSetting<Object?>(db, kWebDavSettingsKey));

void writeWebDavSettings(SqliteDriver db, WebDavSettings value) {
  db_settings.setSetting(db, kWebDavSettingsKey, value.toJson());
}

void deleteWebDavSettings(SqliteDriver db) {
  db_settings.deleteSetting(db, kWebDavSettingsKey);
}

/// 本次录入实际使用的图片分析开关：恒定取设置里的默认值。
/// 模型不支持图片时恒定关（需求 3.3 置灰锁定）。
bool effectiveVision(CaptureSettings capture, bool visionSupported) =>
    visionSupported && capture.visionDefault;

/// 探测结果是否已过期（换了模型就要重探）。
bool capabilitiesStale(LlmSettings llm) {
  final caps = llm.capabilities;
  if (caps == null) return true;
  return caps.probedModel != llm.model;
}
