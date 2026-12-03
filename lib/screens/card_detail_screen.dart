/// 卡片详情。
///
/// 顶部两栏 Tab：
/// - `卡片信息`：直接进入分类、位置、详细记录（含语音/照片/附件）与步骤清单；
///   所有修改自动防抖落库，并把本次编辑会话的字段变更合并记为对话流里的一条系统提示（不主动调模型）。
/// - `补充对话`：多轮 Agent 追问与补充入口，保留完整问答历史与每轮字段更新摘要，
///   发送后就地展示思考气泡，不牵连其他按钮转圈。
library;

import 'dart:async';
import 'dart:io';

import 'package:findr_core/findr_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';

import '../platform/app_paths.dart';
import '../platform/runtime.dart';
import '../theme/tokens.dart';
import '../ui/audio_player.dart';
import '../ui/card_row.dart';
import '../ui/kit.dart';
import '../ui/media_view.dart';
import 'settings/categories_screen.dart';

enum _BusyTask { reorganize, reanalyze, retry, chat }

class CardDetailScreen extends ConsumerStatefulWidget {
  const CardDetailScreen({
    super.key,
    required this.cardId,
    this.changed,
    this.initialTab = 0,
  });

  final String cardId;

  /// 用户真的改过东西（文本、分类、位置、步骤、归档、AI 操作、删除）时置 true。
  /// 调用方据此决定要不要重跑检索；只是打开看一眼不算改。
  final ValueNotifier<bool>? changed;

  /// 默认落点：0 = 卡片信息，1 = 补充对话。
  final int initialTab;

  @override
  ConsumerState<CardDetailScreen> createState() => _CardDetailScreenState();
}

class _CardDetailScreenState extends ConsumerState<CardDetailScreen>
    with SingleTickerProviderStateMixin {
  /// 写库之后 `++` 一下强制重读。
  int _tick = 0;

  /// 「步骤」按内容出现：有步骤时自动展开，没有则收起 —— 多数记忆本来就没有步骤。
  bool _stepsOpen = false;
  bool _categoriesExpanded = false;

  _BusyTask? _busyTask;
  bool get _busy => _busyTask != null;

  bool _editorsReady = false;
  bool _dirtyText = false;
  _ActionResult? _actionResult;

  /// 「卡片信息」页有未确认的手动修改时为 true，控制右上角 ✓ 按钮显隐。
  bool _hasPendingEdits = false;

  /// 点击右上角 ✓ 保存后，在卡片信息页底部短暂展示「重新整理」操作条。
  bool _showSyncBanner = false;
  Timer? _bannerTimer;

  /// 正在发送中的用户消息（模型返回前立即上屏展示，避免等待期看不到自己刚发的话）。
  String? _pendingUserMessage;

  /// 本次编辑会话合并后的系统提示行 id（发一次对话或 AI 操作后重置，避免连续改字段刷屏）。
  String? _sessionSystemMsgId;
  final Map<String, String> _sessionEdits = <String, String>{};

  void _markChanged() => widget.changed?.value = true;

  /// 输入防抖：停止打字 400ms 后落库一次。
  /// 逐键写库会把「敲 100 个字」变成「100 次 UPDATE + 100 次整屏重建」。
  Timer? _saveTimer;

  late final TabController _tabs;
  final ScrollController _chatScroll = ScrollController();

  final _transcript = TextEditingController();
  final _desc = TextEditingController();
  final _entity = TextEditingController();
  final _tags = TextEditingController();

  /// 补充对话输入框。
  final _chatInput = TextEditingController();
  final _chatFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    final start = widget.initialTab.clamp(0, 1);
    _tabs = TabController(length: 2, vsync: this, initialIndex: start)
      ..addListener(_onTabChanged);
    if (start == 1) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _scrollChatToBottom(animate: false));
    }
  }

  void _onTabChanged() {
    if (_tabs.indexIsChanging) return;
    // 切到「补充对话」前立刻把防抖中的文本框落库，确保对话页立即看到最新变更记录
    if (_tabs.index == 1) {
      _flushEditors();
      _scrollChatToBottom(animate: false);
    }
  }

  @override
  void dispose() {
    _saveTimer?.cancel();
    _bannerTimer?.cancel();
    _tabs.removeListener(_onTabChanged);
    _tabs.dispose();
    _chatScroll.dispose();
    _transcript.dispose();
    _desc.dispose();
    _entity.dispose();
    _tags.dispose();
    _chatInput.dispose();
    _chatFocus.dispose();
    super.dispose();
  }

  void _scrollChatToBottom({bool animate = true}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_chatScroll.hasClients) return;
      final target = _chatScroll.position.maxScrollExtent;
      if (animate) {
        _chatScroll.animateTo(
          target,
          duration: const Duration(milliseconds: 220),
          curve: Curves.easeOutCubic,
        );
      } else {
        _chatScroll.jumpTo(target);
      }
    });
  }

  void _openChatTab({bool focusInput = true}) {
    _flushEditors();
    _tabs.animateTo(1);
    if (focusInput) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _chatFocus.requestFocus();
      });
    }
    _scrollChatToBottom();
  }

  /// 把库里当前的值填进输入框。**只在第一次填** ——
  /// 若每次 build 都覆写，用户打字打到一半会被库里那份盖回去（看起来像「我打的字被吃了」）。
  void _fillEditors(MemoryCard card) {
    if (_editorsReady) return;
    _editorsReady = true;
    _transcript.text = card.transcript ?? '';
    _desc.text = card.desc ?? '';
    _entity.text = card.entity ?? '';
    _tags.text = (card.tags ?? const <String>[]).join('、');
  }

  String? _formatEditSummary(Map<String, String> edits) {
    if (edits.isEmpty) return null;
    final entries = edits.entries.toList();
    if (entries.length == 1) {
      final e = entries.single;
      return e.value.isEmpty ? e.key : '${e.key}（${e.value}）';
    }
    return entries
        .map((e) => e.value.isEmpty ? e.key : '${e.key}（${e.value}）')
        .join('、');
  }

  /// 把手动修改记入对话流系统提示（同一次编辑会话内合并更新，不主动调 AI）。
  void _recordManualEdits(SqliteDriver db, Map<String, String> delta, DateTime now) {
    if (delta.isEmpty) return;
    _sessionEdits.addAll(delta);
    final entries = _sessionEdits.entries.toList();
    final String message;
    if (entries.length == 1) {
      final e = entries.single;
      message = e.value.isEmpty ? '手动修改了${e.key}' : '手动修改了${e.key}：${e.value}';
    } else {
      final joined = _formatEditSummary(_sessionEdits)!;
      message = '手动修改了：$joined';
    }
    if (_sessionSystemMsgId == null) {
      final created = appendCardMessage(
        db,
        cardId: widget.cardId,
        role: CardMessageRole.system,
        content: message,
        now: now,
      );
      _sessionSystemMsgId = created.id;
    } else {
      updateCardMessageContent(db, _sessionSystemMsgId!, message, now);
    }
  }

  void _resetEditSession() {
    _sessionSystemMsgId = null;
    _sessionEdits.clear();
  }

  void _confirmManualEdits() {
    _flushEditors();
    FocusScope.of(context).unfocus();
    _bannerTimer?.cancel();
    setState(() {
      _hasPendingEdits = false;
      _showSyncBanner = true;
    });
    _bannerTimer = Timer(const Duration(seconds: 8), () {
      if (mounted) setState(() => _showSyncBanner = false);
    });
  }

  Future<void> _triggerAiSyncFromEdits() async {
    _bannerTimer?.cancel();
    final summary = _formatEditSummary(_sessionEdits);
    final prompt = summary != null
        ? '我刚在卡片信息里修改了：$summary，请按最新内容重新整理这张卡片。'
        : '我刚修改了卡片信息，请按最新内容重新整理这张卡片。';
    setState(() {
      _showSyncBanner = false;
      _hasPendingEdits = false;
    });
    _tabs.animateTo(1);
    await _sendChat(overrideText: prompt);
  }

  void _patch(CardPatch patch, {Map<String, String>? manualLog}) {
    final rt = ref.read(runtimeProvider).value;
    if (rt == null) return;
    final now = DateTime.now();
    updateCardFields(rt.driver, widget.cardId, patch, now);
    if (manualLog != null && manualLog.isNotEmpty) {
      _recordManualEdits(rt.driver, manualLog, now);
    }
    _markChanged();
    _bannerTimer?.cancel();
    setState(() {
      _hasPendingEdits = true;
      _showSyncBanner = false;
      _tick++;
    });
  }

  /// 打字期间只排一次延迟保存，不逐键写库。
  void _scheduleSave() {
    if (!_editorsReady) return;
    _dirtyText = true;
    _markChanged();
    if (!_hasPendingEdits || _showSyncBanner) {
      _bannerTimer?.cancel();
      setState(() {
        _hasPendingEdits = true;
        _showSyncBanner = false;
      });
    }
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 400), _flushEditors);
  }

  /// 立即把四个文本框写回库。离开页面、切到对话 Tab、跑 AI 动作前都会调它。
  ///
  /// **只有真的改过文本才写**：打开卡片看一眼再返回，不应该触发一次 UPDATE。
  void _flushEditors() {
    _saveTimer?.cancel();
    _saveTimer = null;
    if (!_editorsReady || !_dirtyText) return;
    final rt = ref.read(runtimeProvider).value;
    if (rt == null) return;
    try {
      final before = getCard(rt.driver, widget.cardId);
      final nextEntity = _entity.text;
      final nextDesc = _desc.text;
      final nextTranscript = _transcript.text;
      final nextTags = _tags.text
          .split(RegExp(r'[、,，\s]+'))
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList();
      final now = DateTime.now();
      updateCardFields(
        rt.driver,
        widget.cardId,
        CardPatch(
          entity: nextEntity,
          desc: nextDesc,
          transcript: nextTranscript,
          tags: nextTags,
        ),
        now,
      );
      _dirtyText = false;

      if (before != null) {
        final delta = <String, String>{};
        if ((before.entity ?? '') != nextEntity) {
          delta['实体名称'] = nextEntity.trim().isEmpty ? '已清空' : nextEntity.trim();
        }
        if ((before.desc ?? '') != nextDesc) {
          delta['内容描述'] = '';
        }
        if ((before.transcript ?? '') != nextTranscript) {
          delta['原始记录'] = '';
        }
        if ((before.tags ?? const <String>[]).join(',') != nextTags.join(',')) {
          delta['分类标签'] = nextTags.isEmpty ? '已清空' : nextTags.join('、');
        }
        if (delta.isNotEmpty) {
          _recordManualEdits(rt.driver, delta, now);
          if (mounted) setState(() => _tick++);
        }
      }
    } catch (_) {
      // 写失败不打扰用户；下一次编辑或离开时会再写一遍
    }
  }

  void _reload() => setState(() => _tick++);

  void _toast(String message, {bool isError = false}) =>
      showFindrToast(context, message, error: isError);

  void _syncEditorsFromCard(MemoryCard card) {
    if (card.desc != null) _desc.text = card.desc!;
    if (card.entity != null) _entity.text = card.entity!;
    if (card.transcript != null) _transcript.text = card.transcript!;
    if (card.tags != null) _tags.text = card.tags!.join('、');
    _dirtyText = false;
  }

  Future<void> _run(
    _BusyTask task,
    Future<Object?> Function(AdvanceDeps deps) body,
    String label,
  ) async {
    if (!mounted || _busy) return;
    // 先把用户刚改的文本落库：下面的 core 调用读的是库里的那份
    _flushEditors();
    _resetEditSession();
    _bannerTimer?.cancel();
    setState(() {
      _busyTask = task;
      _hasPendingEdits = false;
      _showSyncBanner = false;
    });
    try {
      final rt = ref.read(runtimeProvider).value;
      if (rt == null) return;
      final res = await body(requireDeps(rt));
      // 模型调用期间用户可能已经按返回；结果已写库，界面不能再碰已销毁的对象。
      if (!mounted) return;
      _markChanged();
      _reload();
      final outcome = res is AdvanceResult ? res.outcome : null;
      if (res is AdvanceResult) {
        _syncEditorsFromCard(res.card);
      }
      if (outcome == AdvanceOutcome.retry) {
        final msg = '$label 失败，稍后可以再试一次。';
        setState(() => _actionResult = _ActionResult(message: msg, isError: true));
        _toast(msg, isError: true);
      } else if (res is AdvanceResult) {
        if (res.outcome == AdvanceOutcome.activated) {
          final msg = '$label 完成';
          setState(() => _actionResult = _ActionResult(message: msg, isError: false));
          _toast(msg, isError: false);
        } else {
          final msg = '$label 失败：${res.error ?? "未能成功推进"}';
          setState(() => _actionResult = _ActionResult(message: msg, isError: true));
          _toast(msg, isError: true);
        }
      } else {
        final msg = '$label 完成';
        setState(() => _actionResult = _ActionResult(message: msg, isError: false));
        _toast(msg, isError: false);
      }
    } catch (e) {
      if (!mounted) return;
      final msg = '$label 失败：${plainError(e)}';
      setState(() => _actionResult = _ActionResult(message: msg, isError: true));
      _toast(msg, isError: true);
    } finally {
      if (mounted) setState(() => _busyTask = null);
    }
  }

  /// 在「补充对话」Tab 发送一条消息，让 AI 结合历史与当前卡片字段更新卡片。
  Future<void> _sendChat({String? overrideText}) async {
    if (!mounted || _busy) return;
    final text = (overrideText ?? _chatInput.text).trim();
    if (text.isEmpty) return;
    _flushEditors();
    _resetEditSession();
    _bannerTimer?.cancel();
    if (overrideText == null) _chatInput.clear();
    setState(() {
      _busyTask = _BusyTask.chat;
      _pendingUserMessage = text;
      _hasPendingEdits = false;
      _showSyncBanner = false;
    });
    _scrollChatToBottom();
    try {
      final rt = ref.read(runtimeProvider).value;
      if (rt == null) return;
      final res = await chatWithCard(requireDeps(rt), widget.cardId, text);
      if (!mounted) return;
      _markChanged();
      _syncEditorsFromCard(res.card);
      _reload();
      _scrollChatToBottom();
      if (res.outcome == AdvanceOutcome.retry) {
        _toast('补充失败：${res.error ?? "模型调用异常"}', isError: true);
      } else if (res.outcome == AdvanceOutcome.needsOrganize) {
        _toast('模型返回格式异常，补充内容已保留在对话记录中。', isError: true);
      }
    } catch (e) {
      if (!mounted) return;
      _toast('补充失败：${plainError(e)}', isError: true);
    } finally {
      if (mounted) {
        setState(() {
          _busyTask = null;
          _pendingUserMessage = null;
        });
        _scrollChatToBottom();
      }
    }
  }

  Future<void> _pickLocation(List<LocationNode> all) async {
    final c = FindrColors.of(context);
    final byId = <String, LocationNode>{for (final l in all) l.id: l};
    final chosen = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: c.surface,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(Radii.xl)),
      ),
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(ctx).height * 0.7),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Padding(
                padding: const EdgeInsets.all(Spacing.four),
                child: Text(
                  '选一个位置',
                  style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: c.text),
                ),
              ),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: <Widget>[
                    for (final node in _flatten(all))
                      ListRow(
                        title: node.name,
                        subtitle: _chainOf(byId, node).names.join(' / '),
                        onTap: () => Navigator.of(ctx).pop(node.id),
                      ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(Spacing.three),
                child: Text(
                  '层级在「设置 → 空间位置树」里改。',
                  style: TextStyle(fontSize: 11.5, color: c.textMuted),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    if (chosen == null) return;
    final chain = _chainOf(byId, byId[chosen]!);
    final pathStr = chain.names.join('/');
    _patch(
      CardPatch(pathIds: chain.ids, pathNames: pathStr, pathSuggestion: null),
      manualLog: <String, String>{'位置': pathStr},
    );
  }

  /// 深度优先展开成「父在前、子在后」的一维表（详情页不需要真的画树）。
  List<LocationNode> _flatten(List<LocationNode> all) {
    final out = <LocationNode>[];
    void walk(String? pid) {
      final kids = all.where((l) => l.parentId == pid).toList()
        ..sort((a, b) => a.sort.compareTo(b.sort));
      for (final k in kids) {
        out.add(k);
        walk(k.id);
      }
    }

    walk(null);
    return out;
  }

  /// 从根到该节点的 id 链与名字链。
  ({List<String> ids, List<String> names}) _chainOf(
    Map<String, LocationNode> byId,
    LocationNode node,
  ) {
    final ids = <String>[];
    final names = <String>[];
    LocationNode? cursor = node;
    while (cursor != null) {
      ids.insert(0, cursor.id);
      names.insert(0, cursor.name);
      final pid = cursor.parentId;
      cursor = pid == null ? null : byId[pid];
    }
    return (ids: ids, names: names);
  }

  @override
  Widget build(BuildContext context) {
    // 读一次 _tick 让它参与重建
    final _ = _tick;
    final c = FindrColors.of(context);
    final rt = ref.watch(runtimeProvider).value;
    if (rt == null) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    final card = getCard(rt.driver, widget.cardId);
    if (card == null) {
      return const Scaffold(
        appBar: FindrTopBar(title: '卡片'),
        body: Center(child: Text('卡片不存在，可能已被删除。')),
      );
    }
    _fillEditors(card);

    final categories = listCategories(rt.driver);
    final locations = listLocations(rt.driver);
    final messages = listCardMessages(rt.driver, widget.cardId);
    final hasAsk = card.ask != null && card.ask!.trim().isNotEmpty;
    final ctx = BadgeContext(
      visionSupported: visionSupported(rt.llm),
      asrConfigured: asrReady(rt.asr),
      modelConfigured: llmConfigured(rt.llm),
    );
    final badges = cardBadges(card);
    final images = card.images ?? const <String>[];
    final steps = card.steps ?? const <StepItem>[];
    final showSteps = _stepsOpen || steps.isNotEmpty;
    final hasStaleError = card.status == CardStatus.active && !card.needsOrganize;
    final showError = card.lastError != null && !hasStaleError;
    final showProcessingPanel =
        card.status == CardStatus.pending ||
        card.status == CardStatus.pendingTranscript ||
        card.needsOrganize ||
        canReanalyze(card, ctx) ||
        showError ||
        _actionResult != null;

    List<File> attachmentFiles = const <File>[];
    if (AppPaths.ready && card.createdAt.isNotEmpty) {
      try {
        final date = DateTime.tryParse(card.createdAt) ?? DateTime.now();
        final attachDirRel = 'files/cards/${monthDir(date)}/${card.id}/attachments';
        final attachDir = Directory(AppPaths.abs(attachDirRel));
        if (attachDir.existsSync()) {
          attachmentFiles = attachDir.listSync().whereType<File>().toList();
        }
      } catch (_) {}
    }

    // 任何形式的离开（返回键 / 系统手势）都先把文本框落库。
    return PopScope(
      onPopInvokedWithResult: (didPop, _) => _flushEditors(),
      child: Scaffold(
        appBar: FindrTopBar(
          title: cardTitleOf(card),
          actions: _hasPendingEdits
              ? <Widget>[
                  IconButton(
                    onPressed: _busy ? null : _confirmManualEdits,
                    icon: const Icon(Icons.check_rounded, size: 22),
                    color: c.record,
                    tooltip: '保存修改',
                  ),
                ]
              : null,
        ),
        body: Column(
          children: <Widget>[
            // ── 顶栏下方 Tab 切换条 ─────────────────────────────
            Container(
              color: c.searchSurface,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  TabBar(
                    controller: _tabs,
                    labelColor: c.text,
                    unselectedLabelColor: c.textMuted,
                    labelStyle: const TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                    ),
                    unselectedLabelStyle: const TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w500,
                    ),
                    indicatorColor: c.record,
                    indicatorWeight: 2.5,
                    dividerColor: c.border,
                    tabs: <Widget>[
                      const Tab(height: 40, text: '卡片信息'),
                      Tab(
                        height: 40,
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: <Widget>[
                            const Text('补充对话'),
                            if (hasAsk) ...<Widget>[
                              const SizedBox(width: 6),
                              Container(
                                width: 7,
                                height: 7,
                                decoration: BoxDecoration(
                                  color: c.badgeConfirm,
                                  shape: BoxShape.circle,
                                ),
                              ),
                            ] else if (messages.length > 2) ...<Widget>[
                              const SizedBox(width: 5),
                              Text(
                                '${messages.length}',
                                style: TextStyle(
                                  fontSize: 11.5,
                                  fontWeight: FontWeight.w500,
                                  color: c.textMuted,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ],
                  ),
                  if (_busyTask != null && _busyTask != _BusyTask.chat)
                    SizedBox(
                      height: 2,
                      child: LinearProgressIndicator(
                        color: c.record,
                        backgroundColor: Colors.transparent,
                      ),
                    ),
                ],
              ),
            ),
            Expanded(
              child: TabBarView(
                controller: _tabs,
                children: <Widget>[
                  _buildInfoTab(
                    context: context,
                    c: c,
                    rt: rt,
                    card: card,
                    categories: categories,
                    locations: locations,
                    ctx: ctx,
                    badges: badges,
                    images: images,
                    attachmentFiles: attachmentFiles,
                    steps: steps,
                    showSteps: showSteps,
                    showError: showError,
                    showProcessingPanel: showProcessingPanel,
                    hasAsk: hasAsk,
                  ),
                  _buildChatTab(
                    context: context,
                    c: c,
                    card: card,
                    messages: messages,
                    hasAsk: hasAsk,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildInfoTab({
    required BuildContext context,
    required FindrColors c,
    required RuntimeState rt,
    required MemoryCard card,
    required List<Category> categories,
    required List<LocationNode> locations,
    required BadgeContext ctx,
    required List<CardBadge> badges,
    required List<String> images,
    required List<File> attachmentFiles,
    required List<StepItem> steps,
    required bool showSteps,
    required bool showError,
    required bool showProcessingPanel,
    required bool hasAsk,
  }) {
    return Column(
      children: <Widget>[
        Expanded(
          child: ScreenBody.column(
            padding: const EdgeInsets.fromLTRB(
              Spacing.four,
              Spacing.four,
              Spacing.four,
              Spacing.six,
            ),
            children: <Widget>[
        // ── 待追问跳转提示条 ─────────────────────────────────
        if (hasAsk)
          Material(
            color: c.badgeConfirmBg,
            borderRadius: BorderRadius.circular(Radii.md),
            child: InkWell(
              onTap: () => _openChatTab(),
              borderRadius: BorderRadius.circular(Radii.md),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: Spacing.three,
                  vertical: Spacing.three,
                ),
                child: Row(
                  children: <Widget>[
                    Icon(
                      Icons.lightbulb_outline_rounded,
                      size: 16,
                      color: c.badgeConfirm,
                    ),
                    const SizedBox(width: Spacing.two),
                    Expanded(
                      child: Text(
                        '待确认：${card.ask}',
                        style: TextStyle(
                          fontSize: 13,
                          height: 1.4,
                          color: c.badgeConfirm,
                        ),
                      ),
                    ),
                    const SizedBox(width: Spacing.two),
                    Text(
                      '去补充',
                      style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: c.badgeConfirm,
                      ),
                    ),
                    Icon(
                      Icons.chevron_right_rounded,
                      size: 16,
                      color: c.badgeConfirm,
                    ),
                  ],
                ),
              ),
            ),
          ),

        // ── 轻量状态徽章行（仅在有状态角标或归档时展示） ──────────
        if (badges.isNotEmpty || card.status == CardStatus.archived)
          Wrap(
            spacing: Spacing.two,
            runSpacing: Spacing.two,
            children: <Widget>[
              for (final b in badges)
                FindrBadge(label: badgeLabel(b, ctx), tone: BadgeTone.confirm),
              if (card.status == CardStatus.archived) const FindrBadge(label: '已归档'),
              FindrBadge(
                label: switch (card.source) {
                  SourceKind.photo => '拍照',
                  SourceKind.voice => '语音',
                  SourceKind.text => '文字',
                },
              ),
            ],
          ),

        // ── 智能处理（有待办、或刚操作完、或可补分析、或有真实异常时展示） ──
        if (showProcessingPanel)
          Panel(
            title: '状态与处理',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                if (_actionResult != null) ...<Widget>[
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Spacing.three,
                      vertical: Spacing.two,
                    ),
                    decoration: BoxDecoration(
                      color: _actionResult!.isError
                          ? c.danger.withValues(alpha: 0.1)
                          : c.record.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(Radii.md),
                    ),
                    child: Row(
                      children: <Widget>[
                        Icon(
                          _actionResult!.isError
                              ? Icons.error_outline_rounded
                              : Icons.check_circle_outline_rounded,
                          size: 18,
                          color: _actionResult!.isError ? c.danger : c.record,
                        ),
                        const SizedBox(width: Spacing.two),
                        Expanded(
                          child: Text(
                            _actionResult!.message,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                              color: _actionResult!.isError ? c.danger : c.record,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: Spacing.two),
                ],
                if (card.needsOrganize)
                  FindrButton(
                    title: '重新整理卡片',
                    loading: _busyTask == _BusyTask.reorganize,
                    onPressed: _busy
                        ? null
                        : () => _run(
                              _BusyTask.reorganize,
                              (d) => reorganizeCard(d, card.id),
                              '重新整理',
                            ),
                  ),
                if (canReanalyze(card, ctx)) ...<Widget>[
                  if (card.needsOrganize) const SizedBox(height: Spacing.two),
                  FindrButton(
                    title: '分析图片内容',
                    variant: FindrButtonVariant.secondary,
                    loading: _busyTask == _BusyTask.reanalyze,
                    onPressed: _busy ? null : () => _confirmReanalyze(card),
                  ),
                ],
                if (card.status == CardStatus.pending ||
                    card.status == CardStatus.pendingTranscript) ...<Widget>[
                  const SizedBox(height: Spacing.two),
                  FindrButton(
                    title: '重试当前解析任务',
                    variant: FindrButtonVariant.secondary,
                    loading: _busyTask == _BusyTask.retry,
                    onPressed: _busy
                        ? null
                        : () => _run(
                              _BusyTask.retry,
                              (d) => advanceCard(d, card.id, vision: currentVision(rt)),
                              '重试',
                            ),
                  ),
                ],
                if (showError) ...<Widget>[
                  const SizedBox(height: Spacing.two),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Spacing.three,
                      vertical: Spacing.two,
                    ),
                    decoration: BoxDecoration(
                      color: c.danger.withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(Radii.md),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Icon(Icons.error_outline_rounded, size: 16, color: c.danger),
                        const SizedBox(width: Spacing.two),
                        Expanded(
                          child: Text(
                            '处理异常：${card.lastError}',
                            style: TextStyle(fontSize: 12, height: 1.4, color: c.danger),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ],
            ),
          ),

        // ── 分类与位置 ───────────────────────────────────
        Panel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              const SectionTitle('分类'),
              const SizedBox(height: Spacing.two),
              if (categories.isEmpty)
                Text(
                  '暂无分类。请到「设置 → 分类标签」中添加。',
                  style: TextStyle(fontSize: 12, color: c.textMuted),
                )
              else
                AnimatedSize(
                  duration: const Duration(milliseconds: 200),
                  curve: Curves.easeInOutCubic,
                  alignment: Alignment.topCenter,
                  child: !_categoriesExpanded
                      ? Row(
                          children: <Widget>[
                            Expanded(
                              child: SizedBox(
                                height: 32,
                                child: ShaderMask(
                                  shaderCallback: (Rect bounds) {
                                    return const LinearGradient(
                                      begin: Alignment.centerLeft,
                                      end: Alignment.centerRight,
                                      colors: <Color>[
                                        Colors.white,
                                        Colors.white,
                                        Colors.transparent,
                                      ],
                                      stops: <double>[0.0, 0.88, 1.0],
                                    ).createShader(bounds);
                                  },
                                  blendMode: BlendMode.dstIn,
                                  child: ListView.separated(
                                    scrollDirection: Axis.horizontal,
                                    padding: const EdgeInsets.only(right: Spacing.two),
                                    itemCount: categories.length + 1,
                                    separatorBuilder: (_, _) =>
                                        const SizedBox(width: Spacing.two),
                                    itemBuilder: (_, i) {
                                      if (i == categories.length) {
                                        return FindrChip(
                                          label: '＋ 新建分类',
                                          dense: true,
                                          onPressed: () => Navigator.of(context).push(
                                            MaterialPageRoute<void>(
                                              builder: (_) => const CategoriesScreen(),
                                            ),
                                          ),
                                        );
                                      }
                                      final cat = categories[i];
                                      final togglingOff = card.categoryId == cat.id;
                                      return FindrChip(
                                        label: cat.name,
                                        dense: true,
                                        active: togglingOff,
                                        onPressed: () => _patch(
                                          CardPatch(categoryId: togglingOff ? null : cat.id),
                                          manualLog: <String, String>{
                                            '分类': togglingOff ? '已清除' : cat.name,
                                          },
                                        ),
                                      );
                                    },
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: Spacing.two),
                            Material(
                              color: c.surfaceAlt,
                              borderRadius: BorderRadius.circular(Radii.pill),
                              child: InkWell(
                                onTap: () => setState(() => _categoriesExpanded = true),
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
                        )
                      : Container(
                          decoration: BoxDecoration(
                            color: c.surfaceAlt,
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
                                    '全部分类（${categories.length}）',
                                    style: TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w600,
                                      color: c.textSecondary,
                                    ),
                                  ),
                                  GestureDetector(
                                    onTap: () => setState(() => _categoriesExpanded = false),
                                    child: Row(
                                      mainAxisSize: MainAxisSize.min,
                                      children: <Widget>[
                                        Text(
                                          '收起',
                                          style: TextStyle(fontSize: 12, color: c.textMuted),
                                        ),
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
                                  for (final cat in categories)
                                    FindrChip(
                                      dense: true,
                                      label: cat.name,
                                      active: card.categoryId == cat.id,
                                      onPressed: () {
                                        final togglingOff = card.categoryId == cat.id;
                                        _patch(
                                          CardPatch(categoryId: togglingOff ? null : cat.id),
                                          manualLog: <String, String>{
                                            '分类': togglingOff ? '已清除' : cat.name,
                                          },
                                        );
                                      },
                                    ),
                                  FindrChip(
                                    label: '＋ 新建分类',
                                    dense: true,
                                    onPressed: () => Navigator.of(context).push(
                                      MaterialPageRoute<void>(
                                        builder: (_) => const CategoriesScreen(),
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                ),
              const SizedBox(height: Spacing.four),
              SectionTitle(
                '位置',
                trailing: card.pathNames != null
                    ? GestureDetector(
                        onTap: () => _patch(
                          const CardPatch(pathIds: null, pathNames: null),
                          manualLog: const <String, String>{'位置': '已清除'},
                        ),
                        behavior: HitTestBehavior.opaque,
                        child: Padding(
                          padding: const EdgeInsets.only(left: Spacing.two),
                          child: Text(
                            '清除位置',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w500,
                              color: c.textMuted,
                            ),
                          ),
                        ),
                      )
                    : null,
              ),
              const SizedBox(height: Spacing.two),
              if (card.pathNames != null)
                Container(
                  padding: const EdgeInsets.all(Spacing.three),
                  decoration: BoxDecoration(
                    color: c.record.withValues(alpha: 0.08),
                    borderRadius: BorderRadius.circular(Radii.md),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: <Widget>[
                      Icon(Icons.place_outlined, size: 18, color: c.record),
                      const SizedBox(width: Spacing.two),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: <Widget>[
                            Text(
                              card.pathNames!,
                              style: TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w600,
                                color: c.record,
                              ),
                            ),
                            if (card.pathMatched == false) ...<Widget>[
                              const SizedBox(height: 2),
                              Text(
                                '解析时自动识别的新位置',
                                style: TextStyle(fontSize: 11.5, color: c.textMuted),
                              ),
                            ],
                          ],
                        ),
                      ),
                      FindrButton(
                        title: '修改',
                        variant: FindrButtonVariant.ghost,
                        compact: true,
                        expand: false,
                        onPressed: () => _pickLocation(locations),
                      ),
                    ],
                  ),
                )
              else ...<Widget>[
                ListRow(
                  title: '暂未指定位置',
                  onTap: () => _pickLocation(locations),
                  right: Text(
                    '选择',
                    style: TextStyle(fontSize: 13, color: c.record),
                  ),
                ),
                if (card.pathSuggestion != null && card.pathSuggestion!.isNotEmpty) ...<Widget>[
                  const SizedBox(height: Spacing.two),
                  Text(
                    '推测位置：${card.pathSuggestion}',
                    style: TextStyle(fontSize: 12, color: c.textSecondary),
                  ),
                ],
              ],
            ],
          ),
        ),

        // ── 详细记录（含原始口述、语音、照片、附件） ───────────────
        Panel(
          title: '详细记录',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              FindrField(
                label: '实体名称',
                controller: _entity,
                placeholder: '名称，如「备用钥匙」',
                onChanged: (_) => _scheduleSave(),
              ),
              const SizedBox(height: Spacing.four),
              FindrField(
                label: '内容描述',
                controller: _desc,
                multiline: true,
                placeholder: '物品的外观特征、存放细节或备忘内容',
                onChanged: (_) => _scheduleSave(),
              ),
              const SizedBox(height: Spacing.four),
              FindrField(
                label: '分类标签',
                controller: _tags,
                placeholder: '多个标签用逗号或顿号隔开',
                onChanged: (_) => _scheduleSave(),
              ),
              const SizedBox(height: Spacing.four),
              FindrField(
                label: '原始口述 / 转写记录',
                controller: _transcript,
                multiline: true,
                placeholder: '录音识别的原始文本或手录原句',
                onChanged: (_) => _scheduleSave(),
              ),
              if (card.audioPath != null) ...<Widget>[
                const SizedBox(height: Spacing.four),
                AudioPlayBar(relPath: card.audioPath!, label: '语音记录'),
              ],
              if (images.isNotEmpty) ...<Widget>[
                const SizedBox(height: Spacing.four),
                SectionTitle('照片', hint: '${images.length} 张'),
                const SizedBox(height: Spacing.two),
                SizedBox(
                  height: 96,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    itemCount: images.length,
                    separatorBuilder: (_, _) => const SizedBox(width: Spacing.two),
                    itemBuilder: (_, i) => GestureDetector(
                      // 整组一起交出去 + 从点的那张开始，才能左右滑着看下一张。
                      onTap: () => openImageViewer(context, images, initialIndex: i),
                      child: MediaThumb(relPath: images[i], size: 96),
                    ),
                  ),
                ),
              ],
              if (attachmentFiles.isNotEmpty) ...<Widget>[
                const SizedBox(height: Spacing.four),
                SectionTitle('附件', hint: '${attachmentFiles.length} 个文件'),
                const SizedBox(height: Spacing.two),
                for (final file in attachmentFiles) ...<Widget>[
                  ListRow(
                    leading: Icon(Icons.attach_file_rounded, size: 20, color: c.record),
                    title: file.path.split(Platform.isWindows ? r'\' : '/').last,
                    subtitle: '${(file.lengthSync() / 1024).toStringAsFixed(1)} KB',
                    right: Icon(Icons.share_outlined, size: 18, color: c.textMuted),
                    onTap: () {
                      unawaited(
                        SharePlus.instance.share(
                          ShareParams(
                            files: <XFile>[XFile(file.path)],
                            title: file.path.split(Platform.isWindows ? r'\' : '/').last,
                          ),
                        ),
                      );
                    },
                  ),
                  const SizedBox(height: Spacing.one),
                ],
              ],
            ],
          ),
        ),

        // ── 步骤清单（按需展示） ───────────────────────────
        Panel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              GestureDetector(
                onTap: () => setState(() => _stepsOpen = !_stepsOpen),
                behavior: HitTestBehavior.opaque,
                child: Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        steps.isEmpty ? '步骤清单（未添加）' : '步骤清单（${steps.length}）',
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: c.textSecondary,
                        ),
                      ),
                    ),
                    Text(
                      showSteps ? '收起' : '展开',
                      style: TextStyle(fontSize: 13, color: c.record),
                    ),
                  ],
                ),
              ),
              if (showSteps) ...<Widget>[
                const SizedBox(height: Spacing.three),
                for (int i = 0; i < steps.length; i++)
                  _StepRow(
                    step: steps[i],
                    onEdit: () => unawaited(_editStep(index: i)),
                    onToggle: () => _patch(
                      CardPatch(
                        steps: <StepItem>[
                          for (int j = 0; j < steps.length; j++)
                            j == i
                                ? StepItem(text: steps[i].text, done: !steps[i].done)
                                : steps[j],
                        ],
                      ),
                      manualLog: const <String, String>{'步骤清单': ''},
                    ),
                    onUp: i == 0 ? null : () => _moveStep(steps, i, -1),
                    onDown: i == steps.length - 1 ? null : () => _moveStep(steps, i, 1),
                    onDelete: () {
                      final next = <StepItem>[...steps]..removeAt(i);
                      _patch(
                        CardPatch(steps: next.isEmpty ? null : next),
                        manualLog: const <String, String>{'步骤清单': ''},
                      );
                    },
                  ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: FindrButton(
                    title: '＋ 添加一步',
                    variant: FindrButtonVariant.ghost,
                    compact: true,
                    expand: false,
                    onPressed: () => unawaited(_editStep()),
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
          ),
        ),
        if (_showSyncBanner)
          Container(
            decoration: BoxDecoration(
              color: c.surface,
              border: Border(top: BorderSide(color: c.border)),
            ),
            child: SafeArea(
              top: false,
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: maxContentWidth),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Spacing.four,
                      vertical: Spacing.two,
                    ),
                    child: Row(
                      children: <Widget>[
                        Icon(
                          Icons.check_circle_outline_rounded,
                          size: 18,
                          color: c.record,
                        ),
                        const SizedBox(width: Spacing.two),
                        Expanded(
                          child: Text(
                            '已保存修改，可按新内容重新整理',
                            style: TextStyle(fontSize: 13, color: c.text),
                          ),
                        ),
                        const SizedBox(width: Spacing.two),
                        FindrButton(
                          title: '重新整理',
                          compact: true,
                          expand: false,
                          onPressed: _busy
                              ? null
                              : () => unawaited(_triggerAiSyncFromEdits()),
                        ),
                        const SizedBox(width: Spacing.one),
                        IconButton(
                          onPressed: () {
                            _bannerTimer?.cancel();
                            setState(() => _showSyncBanner = false);
                          },
                          icon: const Icon(Icons.close_rounded, size: 18),
                          color: c.textMuted,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                          tooltip: '关闭',
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildChatTab({
    required BuildContext context,
    required FindrColors c,
    required MemoryCard card,
    required List<CardMessage> messages,
    required bool hasAsk,
  }) {
    final displayMessages = List<CardMessage>.of(messages);

    final isThinking = _busyTask == _BusyTask.chat;
    if (isThinking && _pendingUserMessage != null) {
      final lastIsSameUser =
          displayMessages.isNotEmpty &&
          displayMessages.last.role == CardMessageRole.user &&
          displayMessages.last.content == _pendingUserMessage;
      if (!lastIsSameUser) {
        displayMessages.add(
          CardMessage(
            id: '_sending_user',
            cardId: card.id,
            role: CardMessageRole.user,
            content: _pendingUserMessage!,
            createdAt: isoUtc(DateTime.now()),
          ),
        );
      }
    }

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: maxContentWidth),
        child: Column(
          children: <Widget>[
            Expanded(
              child: ListView(
                controller: _chatScroll,
                keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
                padding: const EdgeInsets.fromLTRB(
                  Spacing.four,
                  Spacing.four,
                  Spacing.four,
                  Spacing.four,
                ),
                children: <Widget>[
                  if (displayMessages.isEmpty && !isThinking)
                    Padding(
                      padding: const EdgeInsets.only(top: Spacing.six),
                      child: Center(
                        child: Text(
                          '还没有对话记录，在下方输入补充内容',
                          style: TextStyle(fontSize: 13, color: c.textMuted),
                        ),
                      ),
                    ),
                  for (final msg in displayMessages) ...<Widget>[
                    _ChatMessageTile(
                      message: msg,
                      onInspectCard: () => _tabs.animateTo(0),
                    ),
                    const SizedBox(height: Spacing.three),
                  ],
                  if (isThinking) const _ThinkingBubble(),
                ],
              ),
            ),
            // ── 底部固定输入栏 ─────────────────────────────
            Container(
              decoration: BoxDecoration(
                color: c.surface,
                border: Border(top: BorderSide(color: c.border)),
              ),
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(
                    Spacing.three,
                    Spacing.two,
                    Spacing.three,
                    Spacing.two,
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: <Widget>[
                      Expanded(
                        child: TextField(
                          controller: _chatInput,
                          focusNode: _chatFocus,
                          minLines: 1,
                          maxLines: 4,
                          textInputAction: TextInputAction.send,
                          onSubmitted: (_) => unawaited(_sendChat()),
                          style: TextStyle(fontSize: 14, height: 1.4, color: c.text),
                          decoration: InputDecoration(
                            isDense: true,
                            filled: true,
                            fillColor: c.surfaceSunken,
                            hintText: hasAsk
                                ? '回复上面的问题…'
                                : '补充细节或变动，如「搬到玄关抽屉了」',
                            hintStyle: TextStyle(fontSize: 13, color: c.textMuted),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(Radii.lg),
                              borderSide: BorderSide.none,
                            ),
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: Spacing.three,
                              vertical: 10,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(width: Spacing.two),
                      FindrButton(
                        title: '发送',
                        compact: true,
                        expand: false,
                        loading: isThinking,
                        onPressed: _busy ? null : () => unawaited(_sendChat()),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _moveStep(List<StepItem> steps, int i, int delta) {
    final j = i + delta;
    if (j < 0 || j >= steps.length) return;
    final next = <StepItem>[...steps];
    final tmp = next[i];
    next[i] = next[j];
    next[j] = tmp;
    _patch(
      CardPatch(steps: next),
      manualLog: const <String, String>{'步骤清单': ''},
    );
  }

  /// 添加/编辑步骤文字。空输入、越界都直接不写库（见 [stepsWithEditedText]）。
  Future<void> _editStep({int? index}) async {
    final rt = ref.read(runtimeProvider).value;
    if (rt == null) return;
    final steps = getCard(rt.driver, widget.cardId)?.steps ?? const <StepItem>[];
    final initial = index != null && index >= 0 && index < steps.length
        ? steps[index].text
        : '';
    final c = FindrColors.of(context);
    var draft = initial;
    final raw = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          index == null ? '添加步骤' : '编辑步骤',
          style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600, color: c.text),
        ),
        content: TextFormField(
          initialValue: initial,
          autofocus: true,
          minLines: 1,
          maxLines: 4,
          textInputAction: TextInputAction.done,
          onChanged: (value) => draft = value,
          onFieldSubmitted: (value) => Navigator.of(ctx).pop(value),
          style: TextStyle(fontSize: 14.5, color: c.text),
          decoration: InputDecoration(
            hintText: '例如：把护照放进随身包',
            hintStyle: TextStyle(fontSize: 13, color: c.textMuted),
            filled: true,
            fillColor: c.surfaceSunken,
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(Radii.md),
              borderSide: BorderSide.none,
            ),
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text('取消', style: TextStyle(color: c.textSecondary)),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(draft),
            child: Text(
              '保存',
              style: TextStyle(color: c.record, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
    if (!mounted || raw == null) return;
    final latest = getCard(rt.driver, widget.cardId)?.steps ?? const <StepItem>[];
    final next = stepsWithEditedText(latest, index, raw);
    if (next == null) return;
    _patch(
      CardPatch(steps: next),
      manualLog: const <String, String>{'步骤清单': ''},
    );
  }

  Future<void> _confirmReanalyze(MemoryCard card) async {
    final c = FindrColors.of(context);
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('补分析会覆盖结构化字段', style: TextStyle(fontSize: 16, color: c.text)),
        content: Text(
          '重跑后，实体、位置、标签都按图片重写。',
          style: TextStyle(fontSize: 13, height: 1.5, color: c.textSecondary),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text('取消', style: TextStyle(color: c.textSecondary)),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('继续', style: TextStyle(color: c.danger)),
          ),
        ],
      ),
    );
    if (yes != true) return;
    await _run(_BusyTask.reanalyze, (d) => reanalyzeCard(d, card.id), '补分析');
  }
}

class _ChatMessageTile extends StatelessWidget {
  const _ChatMessageTile({
    required this.message,
    required this.onInspectCard,
  });

  final CardMessage message;
  final VoidCallback onInspectCard;

  @override
  Widget build(BuildContext context) {
    final c = FindrColors.of(context);
    switch (message.role) {
      case CardMessageRole.system:
        return Center(
          child: Container(
            padding: const EdgeInsets.symmetric(
              horizontal: Spacing.three,
              vertical: 4,
            ),
            decoration: BoxDecoration(
              color: c.surfaceAlt,
              borderRadius: BorderRadius.circular(Radii.pill),
            ),
            child: Text(
              message.content,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 11.5, height: 1.4, color: c.textMuted),
            ),
          ),
        );
      case CardMessageRole.user:
        return Align(
          alignment: Alignment.centerRight,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: MediaQuery.sizeOf(context).width * 0.78,
            ),
            child: Container(
              padding: const EdgeInsets.symmetric(
                horizontal: Spacing.three,
                vertical: 10,
              ),
              decoration: BoxDecoration(
                color: c.record,
                borderRadius: const BorderRadius.only(
                  topLeft: Radius.circular(Radii.lg),
                  topRight: Radius.circular(Radii.lg),
                  bottomLeft: Radius.circular(Radii.lg),
                  bottomRight: Radius.circular(Radii.sm),
                ),
              ),
              child: Text(
                message.content,
                style: TextStyle(fontSize: 14, height: 1.45, color: c.recordText),
              ),
            ),
          ),
        );
      case CardMessageRole.assistant:
        final summary = message.summary;
        final reasoning = message.reasoning;
        final usage = message.usage;
        final hasUsage = usage != null &&
            (usage.inputTokens != null || usage.outputTokens != null);
        return Align(
          alignment: Alignment.centerLeft,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: MediaQuery.sizeOf(context).width * 0.84,
            ),
            child: Container(
              padding: const EdgeInsets.symmetric(
                horizontal: Spacing.three,
                vertical: 10,
              ),
              decoration: BoxDecoration(
                color: c.surface,
                borderRadius: const BorderRadius.only(
                  topLeft: Radius.circular(Radii.lg),
                  topRight: Radius.circular(Radii.lg),
                  bottomLeft: Radius.circular(Radii.sm),
                  bottomRight: Radius.circular(Radii.lg),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  if (reasoning != null && reasoning.trim().isNotEmpty) ...<Widget>[
                    _ReasoningAccordion(reasoning: reasoning.trim()),
                    const SizedBox(height: Spacing.two),
                  ],
                  Text(
                    message.content,
                    style: TextStyle(fontSize: 14, height: 1.45, color: c.text),
                  ),
                  if (summary != null && summary.isNotEmpty) ...<Widget>[
                    const SizedBox(height: Spacing.two),
                    Divider(height: 1, color: c.border),
                    const SizedBox(height: Spacing.two),
                    GestureDetector(
                      onTap: onInspectCard,
                      behavior: HitTestBehavior.opaque,
                      child: Row(
                        children: <Widget>[
                          Icon(
                            Icons.check_circle_outline_rounded,
                            size: 14,
                            color: c.record,
                          ),
                          const SizedBox(width: 4),
                          Expanded(
                            child: Text(
                              summary,
                              style: TextStyle(
                                fontSize: 12,
                                height: 1.35,
                                color: c.record,
                              ),
                            ),
                          ),
                          const SizedBox(width: 4),
                          Text(
                            '查看',
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: FontWeight.w600,
                              color: c.record,
                            ),
                          ),
                          Icon(
                            Icons.chevron_right_rounded,
                            size: 15,
                            color: c.record,
                          ),
                        ],
                      ),
                    ),
                  ],
                  if (hasUsage) ...<Widget>[
                    const SizedBox(height: Spacing.two),
                    _UsageFooter(usage: usage),
                  ],
                ],
              ),
            ),
          ),
        );
    }
  }
}

/// 助手气泡底部的 token 与缓存命中率小字（仅在有统计数据时展示）。
class _UsageFooter extends StatelessWidget {
  const _UsageFooter({required this.usage});

  final ChatUsage usage;

  @override
  Widget build(BuildContext context) {
    final c = FindrColors.of(context);
    final hitRate = usage.cacheHitRate;
    final style = TextStyle(
      fontSize: 11,
      height: 1.2,
      color: c.textMuted,
      fontFeatures: const <FontFeature>[FontFeature.tabularFigures()],
    );

    Widget metric(IconData icon, String label) => Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Icon(icon, size: 12, color: c.textMuted),
        const SizedBox(width: 2),
        Text(label, style: style),
      ],
    );

    return Wrap(
      spacing: 10,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: <Widget>[
        if (usage.inputTokens != null)
          metric(Icons.arrow_upward_rounded, '${usage.inputTokens}'),
        if (usage.outputTokens != null)
          metric(Icons.arrow_downward_rounded, '${usage.outputTokens}'),
        if (hitRate != null)
          metric(Icons.bolt_rounded, '${(hitRate * 100).round()}%'),
      ],
    );
  }
}

/// 助手气泡顶部的思考过程折叠块（默认收起，点一下才展开）。
class _ReasoningAccordion extends StatefulWidget {
  const _ReasoningAccordion({required this.reasoning});

  final String reasoning;

  @override
  State<_ReasoningAccordion> createState() => _ReasoningAccordionState();
}

class _ReasoningAccordionState extends State<_ReasoningAccordion> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final c = FindrColors.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        GestureDetector(
          onTap: () => setState(() => _open = !_open),
          behavior: HitTestBehavior.opaque,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Icon(Icons.psychology_outlined, size: 14, color: c.textMuted),
              const SizedBox(width: 4),
              Text(
                '思考过程',
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                  color: c.textMuted,
                ),
              ),
              Icon(
                _open ? Icons.keyboard_arrow_up_rounded : Icons.keyboard_arrow_down_rounded,
                size: 16,
                color: c.textMuted,
              ),
            ],
          ),
        ),
        if (_open) ...<Widget>[
          const SizedBox(height: Spacing.one),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(Spacing.two),
            decoration: BoxDecoration(
              color: c.surfaceAlt,
              borderRadius: BorderRadius.circular(Radii.sm),
            ),
            child: Text(
              widget.reasoning,
              style: TextStyle(
                fontSize: 12,
                height: 1.5,
                color: c.textSecondary,
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _ThinkingBubble extends StatelessWidget {
  const _ThinkingBubble();

  @override
  Widget build(BuildContext context) {
    final c = FindrColors.of(context);
    return Align(
      alignment: Alignment.centerLeft,
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: Spacing.three,
          vertical: 10,
        ),
        decoration: BoxDecoration(
          color: c.surface,
          borderRadius: const BorderRadius.only(
            topLeft: Radius.circular(Radii.lg),
            topRight: Radius.circular(Radii.lg),
            bottomLeft: Radius.circular(Radii.sm),
            bottomRight: Radius.circular(Radii.lg),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(strokeWidth: 2, color: c.record),
            ),
            const SizedBox(width: Spacing.two),
            Text(
              '正在整理并更新卡片…',
              style: TextStyle(fontSize: 13, color: c.textSecondary),
            ),
          ],
        ),
      ),
    );
  }
}

/// 用户输入 → 新的步骤列表。空输入或越界返回 null，调用方据此不写库。
List<StepItem>? stepsWithEditedText(
  List<StepItem> steps,
  int? index,
  String raw,
) {
  final text = raw.trim();
  if (text.isEmpty) return null;
  if (index == null) {
    return <StepItem>[...steps, StepItem(text: text, done: false)];
  }
  if (index < 0 || index >= steps.length) return null;
  final next = <StepItem>[...steps];
  next[index] = StepItem(text: text, done: next[index].done);
  return next;
}

class _StepRow extends StatelessWidget {
  const _StepRow({
    required this.step,
    required this.onToggle,
    required this.onEdit,
    required this.onDelete,
    this.onUp,
    this.onDown,
  });

  final StepItem step;
  final VoidCallback onToggle;
  final VoidCallback onEdit;
  final VoidCallback onDelete;
  final VoidCallback? onUp;
  final VoidCallback? onDown;

  @override
  Widget build(BuildContext context) {
    final c = FindrColors.of(context);
    return Container(
      margin: const EdgeInsets.only(bottom: Spacing.two),
      padding: const EdgeInsets.symmetric(horizontal: Spacing.two, vertical: Spacing.one),
      decoration: BoxDecoration(
        color: step.done ? c.surfaceAlt.withValues(alpha: 0.4) : c.surfaceAlt,
        borderRadius: BorderRadius.circular(Radii.md),
      ),
      child: Row(
        children: <Widget>[
          InkWell(
            onTap: onToggle,
            borderRadius: BorderRadius.circular(Radii.sm),
            child: Padding(
              padding: const EdgeInsets.all(Spacing.one),
              child: Icon(
                step.done ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                size: 20,
                color: step.done ? c.success : c.textMuted,
              ),
            ),
          ),
          const SizedBox(width: Spacing.two),
          Expanded(
            child: InkWell(
              onTap: onEdit,
              borderRadius: BorderRadius.circular(Radii.sm),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: Spacing.one),
                child: Text(
                  step.text,
                  style: TextStyle(
                    fontSize: 14,
                    height: 1.4,
                    color: step.done ? c.textMuted : c.text,
                    decoration: step.done ? TextDecoration.lineThrough : null,
                    decorationColor: c.textMuted,
                  ),
                ),
              ),
            ),
          ),
          _StepIcon(icon: Icons.keyboard_arrow_up_rounded, onTap: onUp),
          _StepIcon(icon: Icons.keyboard_arrow_down_rounded, onTap: onDown),
          _StepIcon(icon: Icons.close_rounded, onTap: onDelete),
        ],
      ),
    );
  }
}

class _StepIcon extends StatelessWidget {
  const _StepIcon({required this.icon, this.onTap});

  final IconData icon;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = FindrColors.of(context);
    if (onTap == null) return const SizedBox(width: 30);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(Radii.sm),
      child: SizedBox(width: 30, height: 30, child: Icon(icon, size: 18, color: c.textMuted)),
    );
  }
}

class _ActionResult {
  const _ActionResult({
    required this.message,
    required this.isError,
  });

  final String message;
  final bool isError;
}
