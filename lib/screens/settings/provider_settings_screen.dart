/// 模型配置页。
///
/// 一个页面管两个槽位（主 LLM / ASR），用顶部的 Chip 切换。
/// 两者的字段几乎重合（地址 / 模型名 / Key），分成两页只会让「我到底该配哪个」更绕。
///
/// 三条口径：
///
/// 1. **Key 只写进系统密钥库**，不入 DB；支持明文/密文切换查看与修改。
///    （备份是整表快照，Key 恒随包带走 —— 这里不管。）
/// 2. **换了模型名，旧的探测结果就不再可信** —— 保存时要把 `capabilities` 丢掉。
///    否则界面会拿一个旧模型的结论去锁「图片分析」开关（需求 3.3 的反向误伤）。
/// 3. **「不支持」与「没测出来」必须分开说**。后者不是否定的证据，
///    用户不需要为它改配置，更不该因此被锁掉功能。
library;

import 'dart:async';
import 'dart:typed_data';

import 'package:findr_core/findr_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../../platform/asr_model.dart';
import '../../platform/local_asr.dart';
import '../../platform/media.dart';
import '../../platform/pcm.dart';
import '../../platform/runtime.dart';
import '../../platform/secure.dart';
import '../../platform/update.dart';
import '../../theme/tokens.dart';
import '../../ui/kit.dart';
import '../../ui/runtime_fallback.dart';

enum ProviderSlot { llm, asr }

/// 常用服务商预设：只填「协议 + 地址 + 模型名」，Key 与自定义项照旧手填。
///
/// 模型名会随各家下线而失效 —— 这里只是省掉查文档，下面三个字段仍然可改。
/// 智谱没有列进来：它的兼容地址是 `/api/paas/v4`，而 `resolveEndpoint` 只会补 `/v1`。
class _Preset {
  const _Preset(this.label, this.type, this.baseUrl, this.model);

  final String label;
  final ProviderType type;
  final String baseUrl;
  final String model;
}

const List<_Preset> _llmPresets = <_Preset>[
  _Preset('DeepSeek', ProviderType.openaiCompat, 'https://api.deepseek.com', 'deepseek-flash'),
  _Preset(
    '通义千问',
    ProviderType.openaiCompat,
    'https://dashscope.aliyuncs.com/compatible-mode/v1',
    'qwen-plus',
  ),
  _Preset('Kimi', ProviderType.openaiCompat, 'https://api.moonshot.cn/v1', 'kimi-k3.1-pro'),
  _Preset('OpenAI', ProviderType.openaiCompat, 'https://api.openai.com/v1', 'gpt-6.1-sol'),
  _Preset('Anthropic', ProviderType.anthropic, 'https://api.anthropic.com', 'claude-sonnet-5-5'),
];

const List<_Preset> _asrPresets = <_Preset>[
  _Preset('OpenAI', ProviderType.openaiCompat, 'https://api.openai.com/v1', 'gpt-transcribe'),
  _Preset(
    '硅基流动',
    ProviderType.openaiCompat,
    'https://api.siliconflow.cn/v1',
    'FunAudioLLM/SenseVoiceSmall',
  ),
];

class ProviderSettingsScreen extends ConsumerStatefulWidget {
  const ProviderSettingsScreen({
    super.key,
    this.initialSlot = ProviderSlot.llm,
    this.httpClient,
  });

  final ProviderSlot initialSlot;

  /// 测试注入用；生产为 null，走默认网络。
  final http.Client? httpClient;

  @override
  ConsumerState<ProviderSettingsScreen> createState() => _ProviderSettingsScreenState();
}

class _ProviderSettingsScreenState extends ConsumerState<ProviderSettingsScreen> {
  late ProviderSlot _slot;
  ProviderType _providerType = ProviderType.anthropic;
  ReasoningEffort? _reasoningEffort;

  final _baseUrl = TextEditingController();
  final _model = TextEditingController();
  final _userAgent = TextEditingController();
  final _apiKey = TextEditingController();

  bool _busy = false;
  String? _probeText;
  bool _probeFailed = false;
  bool _loaded = false;
  bool _obscureKey = true;
  bool _presetsExpanded = false;

  /// 语音识别走云端还是本机。两套参数同时留着，切回云端不必重打一遍。
  AsrEngine _engine = AsrEngine.cloud;

  /// 本机模型下载的进行态。
  bool _downloading = false;
  int _received = 0;
  int? _total;
  String? _source;
  String? _downloadError;
  DownloadCancelToken? _cancel;

  /// 刚点过的预设：芯片据此亮起，用户一动字段就灭 —— 亮着就等于「现在就是这个」。
  _Preset? _applied;

  /// 预设下面那行回声（`已填入 qwen-plus`）。文字和显隐分开：隐去时留着字，
  /// 收起动画才不会先变成一句空话。
  String _filled = '';
  bool _filledOn = false;
  Timer? _filledTimer;

  @override
  void initState() {
    super.initState();
    _slot = widget.initialSlot;
  }

  @override
  void dispose() {
    _filledTimer?.cancel();
    _cancel?.cancel();
    _baseUrl.dispose();
    _model.dispose();
    _userAgent.dispose();
    _apiKey.dispose();
    super.dispose();
  }

  /// 首次拿到运行时后把已存的值填进输入框。
  ///
  /// **只在第一次填**（`_loaded`）：否则用户改到一半、运行时因别处 refresh 而更新时，
  /// 输入框会被重新盖回旧值，看起来像「我打的字被吃了」。
  void _fillOnce(RuntimeState rt) {
    if (_loaded) return;
    _loaded = true;
    if (_slot == ProviderSlot.asr) {
      _baseUrl.text = rt.asr?.baseUrl ?? '';
      _model.text = rt.asr?.model ?? '';
      _apiKey.text = rt.asrKey ?? '';
      _engine = rt.asr?.engine ?? AsrEngine.cloud;
      _probeText = null;
    } else {
      final llm = rt.llm;
      _providerType = llm?.providerType ?? ProviderType.anthropic;
      _reasoningEffort = llm?.reasoningEffort;
      _baseUrl.text = llm?.baseUrl ?? '';
      _model.text = llm?.model ?? '';
      _userAgent.text = llm?.userAgent ?? '';
      _apiKey.text = rt.llmKey ?? '';
      final caps = llm?.capabilities;
      _probeText = (caps != null && caps.probedModel == (llm?.model ?? ''))
          ? _cachedProbeSummary(caps)
          : null;
    }
    _probeFailed = false;
  }

  RuntimeState get _rt {
    final v = ref.read(runtimeProvider).value;
    if (v == null) throw StateError('运行时尚未就绪');
    return v;
  }

  void _switchSlot(ProviderSlot next) {
    if (next == _slot) return;
    final rt = _rt;
    _slot = next;
    // 切槽位时把字段换成那个槽位的当前值 —— 两个槽位的地址/模型名通常完全不同，
    // 留着上一个框里的内容会让人误以为「没保存上」
    if (next == ProviderSlot.llm) {
      final llm = rt.llm;
      _baseUrl.text = llm?.baseUrl ?? '';
      _model.text = llm?.model ?? '';
      _providerType = llm?.providerType ?? ProviderType.anthropic;
      _reasoningEffort = llm?.reasoningEffort;
      _userAgent.text = llm?.userAgent ?? '';
      _apiKey.text = rt.llmKey ?? '';
      final caps = llm?.capabilities;
      _probeText = (caps != null && caps.probedModel == (llm?.model ?? ''))
          ? _cachedProbeSummary(caps)
          : null;
    } else {
      _baseUrl.text = rt.asr?.baseUrl ?? '';
      _model.text = rt.asr?.model ?? '';
      _apiKey.text = rt.asrKey ?? '';
      _engine = rt.asr?.engine ?? AsrEngine.cloud;
      _probeText = null;
    }
    _probeFailed = false;
    _presetsExpanded = false;
    _dropPreset(clearProbe: false);
    setState(() {});
  }

  /// 用户手改了配置字段：预设选中态与上次检测失败标记都作废。
  void _dropPreset({bool clearProbe = true}) {
    _filledTimer?.cancel();
    final needUpdate =
        _applied != null || _filledOn || _probeFailed || (clearProbe && _probeText != null);
    if (!needUpdate) return;
    setState(() {
      _applied = null;
      _filledOn = false;
      _probeFailed = false;
      if (clearProbe) _probeText = null;
    });
  }

  /// 点预设只改「协议 / 地址 / 模型名」三件事：Key 不动，填好的值也仍可手改。
  ///
  /// 不弹浮层 —— 两个字段就在下面，改没改一眼看得见。只把「填成了哪个模型」
  /// 在预设下面停两秒：服务商名芯片上已经有了，会变的只有模型名。
  void _applyPreset(_Preset preset) {
    _filledTimer?.cancel();
    setState(() {
      _providerType = preset.type;
      _baseUrl.text = preset.baseUrl;
      _model.text = preset.model;
      _probeText = null;
      _probeFailed = false;
      _applied = preset;
      _filled = '已填入 ${preset.model}';
      _filledOn = true;
    });
    _filledTimer = Timer(const Duration(milliseconds: 2400), () {
      if (mounted) setState(() => _filledOn = false);
    });
  }

  /// 预设下面的回声。收起后占零高度，不留下一条空行。
  Widget _buildFilledHint(FindrColors c) => AnimatedCrossFade(
    duration: const Duration(milliseconds: 200),
    sizeCurve: Curves.easeOutCubic,
    crossFadeState: _filledOn ? CrossFadeState.showSecond : CrossFadeState.showFirst,
    firstChild: const SizedBox.shrink(),
    secondChild: Padding(
      padding: const EdgeInsets.only(top: Spacing.two),
      child: Row(
        children: <Widget>[
          Icon(Icons.check_rounded, size: 14, color: c.success),
          const SizedBox(width: Spacing.one),
          Expanded(
            child: Text(
              _filled,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: c.textSecondary),
            ),
          ),
        ],
      ),
    ),
  );

  /// 常用服务商：默认单行横向滑动（右侧渐隐提示还有更多），可展开成多行。
  /// 与记忆流顶部的分类栏是同一套交互。
  Widget _buildPresetRail(List<_Preset> presets, FindrColors c) {
    if (_presetsExpanded) {
      return Container(
        decoration: BoxDecoration(
          color: c.surfaceSunken,
          borderRadius: BorderRadius.circular(Radii.md),
        ),
        padding: const EdgeInsets.all(Spacing.three),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: <Widget>[
                Text(
                  '全部服务商（${presets.length}）',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: c.textSecondary,
                  ),
                ),
                GestureDetector(
                  onTap: () => setState(() => _presetsExpanded = false),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text('收起', style: TextStyle(fontSize: 12, color: c.textMuted)),
                      const SizedBox(width: 2),
                      Icon(
                        Icons.keyboard_arrow_up_rounded,
                        size: 18,
                        color: c.textMuted,
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: Spacing.two),
            Wrap(
              spacing: Spacing.two,
              runSpacing: Spacing.two,
              children: <Widget>[
                for (final preset in presets)
                  FindrChip(
                    label: preset.label,
                    dense: true,
                    active: _applied == preset,
                    onPressed: () => _applyPreset(preset),
                  ),
              ],
            ),
          ],
        ),
      );
    }
    return Row(
      children: <Widget>[
        Expanded(
          child: SizedBox(
            height: 32,
            child: ShaderMask(
              shaderCallback: (Rect bounds) {
                return const LinearGradient(
                  begin: Alignment.centerLeft,
                  end: Alignment.centerRight,
                  colors: <Color>[Colors.white, Colors.white, Colors.transparent],
                  stops: <double>[0.0, 0.88, 1.0],
                ).createShader(bounds);
              },
              blendMode: BlendMode.dstIn,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.only(right: Spacing.two),
                itemCount: presets.length,
                separatorBuilder: (_, _) => const SizedBox(width: Spacing.two),
                itemBuilder: (_, i) {
                  final preset = presets[i];
                  return FindrChip(
                    label: preset.label,
                    dense: true,
                    active: _applied == preset,
                    onPressed: () => _applyPreset(preset),
                  );
                },
              ),
            ),
          ),
        ),
        if (presets.length > 3) ...<Widget>[
          const SizedBox(width: Spacing.two),
          Material(
            color: c.surfaceAlt,
            borderRadius: BorderRadius.circular(Radii.pill),
            child: InkWell(
              onTap: () => setState(() => _presetsExpanded = true),
              borderRadius: BorderRadius.circular(Radii.pill),
              child: Container(
                width: 32,
                height: 32,
                alignment: Alignment.center,
                child: Icon(
                  Icons.keyboard_arrow_down_rounded,
                  size: 20,
                  color: c.textSecondary,
                ),
              ),
            ),
          ),
        ],
      ],
    );
  }

  LlmSettings _buildLlm(RuntimeState rt, {bool keepCaps = true}) {
    final model = _model.text.trim();
    CapabilityCache? caps = rt.llm?.capabilities;
    // 换了模型，旧结论作废（见文件头第 2 条）
    if (!keepCaps || (caps != null && caps.probedModel != model)) caps = null;
    return LlmSettings(
      providerType: _providerType,
      baseUrl: _baseUrl.text.trim().isEmpty ? null : _baseUrl.text.trim(),
      model: model,
      userAgent: _userAgent.text.trim().isEmpty ? null : _userAgent.text.trim(),
      reasoningEffort: _reasoningEffort,
      capabilities: caps,
    );
  }

  AsrSettings _buildAsr() => AsrSettings(
    engine: _engine,
    model: _model.text.trim(),
    baseUrl: _baseUrl.text.trim().isEmpty ? null : _baseUrl.text.trim(),
  );

  /// 将当前表单写入安全存储与设置表，并刷新运行时快照。
  Future<void> _persistCurrent(
    RuntimeState rt, {
    CapabilityCache? llmCapabilities,
  }) async {
    final key = _apiKey.text.trim();
    await ref.read(apiKeyStoreProvider).write(
      _slot == ProviderSlot.llm ? ApiKeySlot.llm : ApiKeySlot.asr,
      key,
    );
    if (_slot == ProviderSlot.llm) {
      final base = _buildLlm(rt, keepCaps: false);
      writeLlmSettings(
        rt.driver,
        LlmSettings(
          providerType: base.providerType,
          baseUrl: base.baseUrl,
          model: base.model,
          userAgent: base.userAgent,
          reasoningEffort: base.reasoningEffort,
          capabilities: llmCapabilities,
        ),
      );
    } else {
      writeAsrSettings(rt.driver, _buildAsr());
    }
    await ref.read(runtimeProvider.notifier).refresh();
  }

  /// 主操作：云端配置先检测再保存，确保落库时即拿到准确的视觉与结构化输出能力；
  /// 本机 ASR 与「全部留空以清除配置」则直接保存。
  Future<void> _saveAndProbe() async {
    final rt = _rt;
    final isLlm = _slot == ProviderSlot.llm;
    final isLocalAsr = !isLlm && _engine == AsrEngine.local;

    if (isLocalAsr) {
      setState(() {
        _busy = true;
        _probeFailed = false;
      });
      try {
        await _persistCurrent(rt);
        if (!mounted) return;
        showFindrToast(context, '已保存');
      } catch (e) {
        if (mounted) showFindrToast(context, '保存失败：${plainError(e)}', error: true);
      } finally {
        if (mounted) setState(() => _busy = false);
      }
      return;
    }

    final baseUrl = _baseUrl.text.trim();
    final model = _model.text.trim();
    final key = _apiKey.text.trim();

    // 全部清空视为显式清除当前槽位配置，无需发请求
    if (baseUrl.isEmpty && model.isEmpty && key.isEmpty) {
      setState(() {
        _busy = true;
        _probeText = null;
        _probeFailed = false;
      });
      try {
        await _persistCurrent(rt);
        if (!mounted) return;
        showFindrToast(context, isLlm ? '已清空主模型配置' : '已清空语音识别配置');
      } catch (e) {
        if (mounted) showFindrToast(context, '保存失败：${plainError(e)}', error: true);
      } finally {
        if (mounted) setState(() => _busy = false);
      }
      return;
    }

    if (baseUrl.isEmpty || model.isEmpty) {
      showFindrToast(context, '请填写服务地址与模型名称', error: true);
      return;
    }

    setState(() {
      _busy = true;
      _probeText = null;
      _probeFailed = false;
    });
    final opts = AdapterOptions(client: widget.httpClient);
    try {
      if (isLlm) {
        final cfg = _buildLlm(rt, keepCaps: false);
        final adapter = makeLlmAdapter(cfg, opts);
        final caps = await probeLlm(adapter, toProviderConfig(cfg, key.isEmpty ? null : key));
        if (!caps.text) {
          if (!mounted) return;
          setState(() {
            _probeText = _probeSummary(caps);
            _probeFailed = true;
          });
          showFindrToast(context, '检测失败，配置尚未保存', error: true);
          return;
        }
        final cache = CapabilityCache(
          text: caps.text,
          textDetail: caps.textDetail,
          vision: caps.vision,
          visionDetail: caps.visionDetail,
          visionStatus: caps.visionStatus,
          structuredOutput: caps.structuredOutput,
          structuredOutputDetail: caps.structuredOutputDetail,
          // ⚠️ 必须用 isoUtc()，与库里其余时间列同口径
          probedAt: isoUtc(DateTime.now()),
          probedModel: cfg.model,
        );
        await _persistCurrent(rt, llmCapabilities: cache);
        if (!mounted) return;
        setState(() {
          _probeText = _probeSummary(caps);
          _probeFailed = false;
        });
        showFindrToast(context, '已检测并保存');
      } else {
        final cfg = _buildAsr();
        final adapter = makeAsrAdapter(cfg, const DeviceMediaIo(), opts);
        // 用内嵌的 1 秒 WAV 试转一次，能返回就算通了
        final res = await adapter.transcribe(
          TranscribeRequest(
            audio: AudioBase64Ref(base64: testWavBase64(), mime: 'audio/wav'),
            filename: 'probe.wav',
            timeoutMs: 60000,
          ),
          toAsrProviderConfig(cfg, key.isEmpty ? null : key),
        );
        await _persistCurrent(rt);
        if (!mounted) return;
        setState(() {
          _probeText = '● ASR 语音识别：正常 — 返回：${res.text.isEmpty ? '（空音频正常连通）' : res.text}';
          _probeFailed = false;
        });
        showFindrToast(context, '已检测并保存');
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _probeText = '○ 检测失败：${plainError(e)}';
          _probeFailed = true;
        });
        showFindrToast(context, '检测失败，配置尚未保存', error: true);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 检测失败后的显式逃生口（如离线预配）：跳过检测直接保存，不写入能力缓存。
  Future<void> _saveWithoutProbe() async {
    setState(() => _busy = true);
    try {
      await _persistCurrent(_rt);
      if (!mounted) return;
      setState(() => _probeFailed = false);
      showFindrToast(context, '已保存，尚未通过检测');
    } catch (e) {
      if (mounted) showFindrToast(context, '保存失败：${plainError(e)}', error: true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 本机语音模型自检：静音走一遍完整载入与推理链路。
  Future<void> _probeLocalAsr() async {
    setState(() {
      _busy = true;
      _probeText = null;
      _probeFailed = false;
    });
    try {
      await LocalAsr.instance.transcribe(Float32List(speechSampleRate));
      if (!mounted) return;
      setState(() => _probeText = '● 本机模型：正常 — 已载入');
    } catch (e) {
      if (mounted) setState(() => _probeText = '○ 检测失败：${plainError(e)}');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 本机模型面板：状态 + 一个按钮。228 MB 不塞进安装包，只能应用内下。
  Widget _buildLocalModel(FindrColors c) {
    final installed = asrModelInstalled();
    final total = _total ?? asrModelTotalBytes;
    final pct = total == 0 ? 0.0 : (_received / total).clamp(0.0, 1.0);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        const SectionTitle('本机模型'),
        const SizedBox(height: Spacing.two),
        Row(
          children: <Widget>[
            Icon(
              installed ? Icons.check_circle_outline_rounded : Icons.download_outlined,
              size: 16,
              color: installed ? c.success : c.textMuted,
            ),
            const SizedBox(width: Spacing.one),
            Expanded(
              child: Text(
                installed ? '已下载，占 ${_fmtBytes(total)}' : '尚未下载，${_fmtBytes(total)}',
                style: TextStyle(fontSize: 13, color: c.textSecondary),
              ),
            ),
          ],
        ),
        if (_downloading) ...<Widget>[
          const SizedBox(height: Spacing.three),
          ClipRRect(
            borderRadius: BorderRadius.circular(Radii.xs),
            child: LinearProgressIndicator(
              value: pct,
              minHeight: 6,
              backgroundColor: c.surfaceAlt,
              color: c.record,
            ),
          ),
          const SizedBox(height: Spacing.two),
          Text(
            '${(pct * 100).round()}%  ${_fmtBytes(_received)} / ${_fmtBytes(total)}'
            '${_source == null ? '' : '  ·  $_source'}',
            style: TextStyle(fontSize: 11.5, color: c.textSecondary),
          ),
        ],
        if (_downloadError != null) ...<Widget>[
          const SizedBox(height: Spacing.three),
          Notice(text: _downloadError!, tone: NoticeTone.danger),
        ],
        const SizedBox(height: Spacing.three),
        if (_downloading)
          FindrButton(
            title: '取消下载',
            variant: FindrButtonVariant.secondary,
            onPressed: () => _cancel?.cancel(),
          )
        else if (installed) ...<Widget>[
          FindrButton(
            title: '检测本机模型',
            variant: FindrButtonVariant.secondary,
            loading: _busy,
            onPressed: _probeLocalAsr,
          ),
          const SizedBox(height: Spacing.two),
          FindrButton(
            title: '删除模型',
            variant: FindrButtonVariant.ghost,
            onPressed: _removeModel,
          ),
        ] else
          FindrButton(title: '下载模型', onPressed: _downloadModel),
      ],
    );
  }

  Future<void> _downloadModel() async {
    final cancel = DownloadCancelToken();
    setState(() {
      _downloading = true;
      _received = 0;
      _total = asrModelTotalBytes;
      _source = null;
      _downloadError = null;
      _cancel = cancel;
    });
    // 每 1% 才刷一次界面：228 MB 的回调有几百次，逐次 setState 会明显掉帧
    var lastPct = -1;
    try {
      final outcome = await downloadAsrModel(
        cancel: cancel,
        onSource: (host) {
          if (!mounted || host == _source) return;
          setState(() => _source = host);
        },
        onProgress: (received, total) {
          final pct = total == null || total == 0 ? 0 : received * 100 ~/ total;
          if (!mounted || pct == lastPct) return;
          lastPct = pct;
          setState(() {
            _received = received;
            _total = total ?? asrModelTotalBytes;
          });
        },
      );
      if (!mounted) return;
      if (outcome is DownloadDone) {
        // 快照里带着「模型在不在」，装好了要让它重读一次
        await ref.read(runtimeProvider.notifier).refresh();
        if (mounted) setState(() => _downloading = false);
      } else if (outcome is DownloadFailed) {
        setState(() {
          _downloading = false;
          _downloadError = outcome.reason;
        });
      } else {
        setState(() => _downloading = false);
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _downloading = false;
          _downloadError = '模型下载失败：${plainError(e)}';
        });
      }
    } finally {
      _cancel = null;
    }
  }

  Future<void> _removeModel() async {
    final c = FindrColors.of(context);
    final mb = _fmtBytes(asrModelTotalBytes);
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('删除本机模型？', style: TextStyle(fontSize: 16, color: c.text)),
        content: Text(
          '本机转写随即不可用，重新下载需要 $mb。',
          style: TextStyle(fontSize: 13, height: 1.5, color: c.textSecondary),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text('取消', style: TextStyle(color: c.textSecondary)),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('删除', style: TextStyle(color: c.danger)),
          ),
        ],
      ),
    );
    if (yes != true) return;
    removeAsrModel();
    await ref.read(runtimeProvider.notifier).refresh();
    if (mounted) setState(() => _downloadError = null);
  }

  String _fmtBytes(int n) {
    if (n < 1024) return '$n B';
    if (n < 1024 * 1024) return '${(n / 1024).toStringAsFixed(1)} KB';
    return '${(n / 1024 / 1024).toStringAsFixed(1)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final runtimeState = ref.watch(runtimeProvider);
    final rt = runtimeState.value;
    if (rt == null) {
      return RuntimeFallback(
        title: _slot == ProviderSlot.llm ? '主模型 (LLM)' : '语音识别配置',
        state: runtimeState,
      );
    }
    _fillOnce(rt);
    final c = FindrColors.of(context);
    final isLlm = _slot == ProviderSlot.llm;

    return Scaffold(
      appBar: FindrTopBar(title: isLlm ? '主模型 (LLM)' : '语音识别配置'),
      body: ScreenBody.column(
        padding: const EdgeInsets.fromLTRB(
          Spacing.four,
          Spacing.four,
          Spacing.four,
          Spacing.six,
        ),
        children: <Widget>[
          Panel(
            title: '配置目标服务',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Row(
                  children: <Widget>[
                    FindrChip(
                      label: '主模型 (LLM)',
                      active: isLlm,
                      onPressed: () => _switchSlot(ProviderSlot.llm),
                    ),
                    const SizedBox(width: Spacing.two),
                    FindrChip(
                      label: '语音识别 (ASR)',
                      active: !isLlm,
                      onPressed: () => _switchSlot(ProviderSlot.asr),
                    ),
                  ],
                ),
              ],
            ),
          ),
          Panel(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                if (!isLlm) ...<Widget>[
                  const SectionTitle('识别方式'),
                  const SizedBox(height: Spacing.two),
                  Row(
                    children: <Widget>[
                      FindrChip(
                        label: '云端',
                        active: _engine == AsrEngine.cloud,
                        onPressed: () => setState(() {
                          _engine = AsrEngine.cloud;
                          _probeText = null;
                          _probeFailed = false;
                        }),
                      ),
                      const SizedBox(width: Spacing.two),
                      FindrChip(
                        label: '本机',
                        active: _engine == AsrEngine.local,
                        onPressed: () => setState(() {
                          _engine = AsrEngine.local;
                          _probeText = null;
                          _probeFailed = false;
                        }),
                      ),
                    ],
                  ),
                  const SizedBox(height: Spacing.three),
                ],
                if (isLlm || _engine == AsrEngine.cloud) ...<Widget>[
                  SectionTitle(isLlm ? '常用服务商' : '常用语音识别服务'),
                  const SizedBox(height: Spacing.two),
                  _buildPresetRail(isLlm ? _llmPresets : _asrPresets, c),
                  _buildFilledHint(c),
                  const SizedBox(height: Spacing.three),
                  if (isLlm) ...<Widget>[
                    const SectionTitle('协议格式'),
                    const SizedBox(height: Spacing.two),
                    SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: <Widget>[
                          FindrChip(
                            label: ProviderType.anthropic.wire,
                            active: _providerType == ProviderType.anthropic,
                            onPressed: () => setState(() {
                              _providerType = ProviderType.anthropic;
                              _probeText = null;
                              _probeFailed = false;
                            }),
                          ),
                          const SizedBox(width: Spacing.two),
                          FindrChip(
                            label: ProviderType.openaiCompat.wire,
                            active: _providerType == ProviderType.openaiCompat,
                            onPressed: () => setState(() {
                              _providerType = ProviderType.openaiCompat;
                              _probeText = null;
                              _probeFailed = false;
                            }),
                          ),
                          const SizedBox(width: Spacing.two),
                          FindrChip(
                            label: ProviderType.openaiResponses.wire,
                            active: _providerType == ProviderType.openaiResponses,
                            onPressed: () => setState(() {
                              _providerType = ProviderType.openaiResponses;
                              _probeText = null;
                              _probeFailed = false;
                            }),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: Spacing.three),
                  ],
                  FindrField(
                    label: '服务地址 (Base URL)',
                    controller: _baseUrl,
                    keyboardType: TextInputType.url,
                    placeholder: isLlm
                        ? (_providerType == ProviderType.anthropic
                            ? 'https://api.anthropic.com'
                            : 'https://api.openai.com')
                        : 'https://api.openai.com',
                    hint: '可填局域网地址',
                    onChanged: (_) => _dropPreset(),
                  ),
                  const SizedBox(height: Spacing.four),
                  FindrField(
                    label: '模型名称',
                    controller: _model,
                    placeholder: isLlm
                        ? (_providerType == ProviderType.anthropic
                            ? 'claude-sonnet-5-5'
                            : 'gpt-6.1-sol')
                        : 'gpt-transcribe',
                    onChanged: (_) => _dropPreset(),
                  ),
                  const SizedBox(height: Spacing.four),
                  FindrField(
                    label: 'API Key',
                    controller: _apiKey,
                    obscure: _obscureKey,
                    placeholder: 'sk-...',
                    onChanged: (_) {
                      if (_probeFailed) setState(() => _probeFailed = false);
                    },
                    suffixIcon: IconButton(
                      icon: Icon(
                        _obscureKey ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                        size: 20,
                        color: c.textMuted,
                      ),
                      tooltip: _obscureKey ? '显示明文' : '隐藏明文',
                      onPressed: () => setState(() => _obscureKey = !_obscureKey),
                    ),
                  ),
                  if (isLlm) ...<Widget>[
                    const SizedBox(height: Spacing.four),
                    FindrField(
                      label: 'User-Agent',
                      controller: _userAgent,
                      placeholder: 'Findr/1.0',
                      onChanged: (_) {
                        if (_probeFailed) setState(() => _probeFailed = false);
                      },
                    ),
                    const SizedBox(height: Spacing.four),
                    const SectionTitle('思考等级'),
                    const SizedBox(height: Spacing.two),
                    Wrap(
                      spacing: Spacing.two,
                      runSpacing: Spacing.two,
                      children: <Widget>[
                        FindrChip(
                          label: '默认',
                          dense: true,
                          active: _reasoningEffort == null,
                          onPressed: () => setState(() {
                            _reasoningEffort = null;
                            _probeText = null;
                            _probeFailed = false;
                          }),
                        ),
                        for (final effort in ReasoningEffort.values)
                          FindrChip(
                            label: effort.label,
                            dense: true,
                            active: _reasoningEffort == effort,
                            onPressed: () => setState(() {
                              _reasoningEffort = effort;
                              _probeText = null;
                              _probeFailed = false;
                            }),
                          ),
                      ],
                    ),
                  ],
                ] else
                  _buildLocalModel(c),
              ],
            ),
          ),
          FindrButton(
            title: isLlm || _engine == AsrEngine.cloud ? '检测并保存' : '保存配置',
            loading: _busy,
            onPressed: _saveAndProbe,
          ),
          if (_probeText != null)
            Container(
              decoration: BoxDecoration(
                color: _probeFailed ? c.danger.withValues(alpha: 0.08) : c.surfaceAlt,
                borderRadius: BorderRadius.circular(Radii.sm),
                border: _probeFailed ? Border.all(color: c.danger.withValues(alpha: 0.35)) : null,
              ),
              padding: const EdgeInsets.all(Spacing.three),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Text(
                    _probeText!,
                    style: TextStyle(fontSize: 12.5, height: 1.5, color: c.textSecondary),
                  ),
                  if (_probeFailed) ...<Widget>[
                    const SizedBox(height: Spacing.three),
                    FindrButton(
                      title: '仍然保存',
                      variant: FindrButtonVariant.ghost,
                      loading: _busy,
                      onPressed: _saveWithoutProbe,
                    ),
                  ],
                ],
              ),
            ),
        ],
      ),
    );
  }

  /// 探测结果摘要。顺序刻意如此：**先说「配置本身对不对」**（用户最想知道的），再说图片能力。
  String _probeSummary(ProbedCapabilities caps) {
    final connectivity = caps.text
        ? '● 接口连通：正常 — ${caps.textDetail}'
        : '○ 接口连通：失败 — ${caps.textDetail}';
    final vision = switch (caps.visionStatus) {
      CapabilityStatus.ok => '● 图像分析：支持 — ${caps.visionDetail}',
      CapabilityStatus.unsupported => '○ 图像分析：不支持 — ${caps.visionDetail}',
      CapabilityStatus.unknown => '- 图像分析：未明确响应 — ${caps.visionDetail}',
      _ => caps.vision
          ? '● 图像分析：支持 — ${caps.visionDetail}'
          : '○ 图像分析：不支持 — ${caps.visionDetail}',
    };
    final structured = switch (caps.structuredOutput) {
      StructuredOutputMode.jsonSchema => '● 结构化输出：${caps.structuredOutputDetail}',
      StructuredOutputMode.jsonObject => '● 结构化输出：${caps.structuredOutputDetail}',
      StructuredOutputMode.none => '○ 结构化输出：${caps.structuredOutputDetail}',
    };
    final tail = caps.text ? '' : '\n\n核对 Base URL、API Key 与模型名。';
    return '$connectivity\n$vision\n$structured$tail';
  }

  /// 回显已落库的能力探测摘要（重新进入设置页时一目了然）。
  String _cachedProbeSummary(CapabilityCache caps) {
    final lines = <String>[
      if (caps.text != null)
        caps.text!
            ? '● 接口连通：正常${caps.textDetail == null ? '' : ' — ${caps.textDetail}'}'
            : '○ 接口连通：失败${caps.textDetail == null ? '' : ' — ${caps.textDetail}'}',
      switch (caps.visionStatus) {
        CapabilityStatus.ok => '● 图像分析：支持 — ${caps.visionDetail}',
        CapabilityStatus.unsupported => '○ 图像分析：不支持 — ${caps.visionDetail}',
        CapabilityStatus.unknown => '- 图像分析：未明确响应 — ${caps.visionDetail}',
        _ => caps.vision
            ? '● 图像分析：支持 — ${caps.visionDetail}'
            : '○ 图像分析：不支持 — ${caps.visionDetail}',
      },
      if (caps.structuredOutput != null)
        switch (caps.structuredOutput!) {
          StructuredOutputMode.jsonSchema =>
            '● 结构化输出：${caps.structuredOutputDetail ?? '严格 JSON Schema'}',
          StructuredOutputMode.jsonObject =>
            '● 结构化输出：${caps.structuredOutputDetail ?? 'JSON 模式'}',
          StructuredOutputMode.none =>
            '○ 结构化输出：${caps.structuredOutputDetail ?? '仅提示词约束'}',
        },
    ];
    return lines.join('\n');
  }
}
