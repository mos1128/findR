/// WebDAV 手动云备份与恢复面板（内嵌于 [BackupScreen] 的 WebDAV 标签页）。
///
/// 复用本地 `.findrpack` 流式打包与流式导入引擎，通过 WebDAV 上传到用户自选的云盘或 NAS，
/// 或从云端拉取指定备份恢复。
///
/// 两条边界：
/// 1. WebDAV 连接配置属于设备本地设置（`deviceLocalSettingKeys`），密码独立存在
///    系统密钥库（`WebDavPasswordStore`），均不进 `.findrpack`，导入旧备份不会被覆盖或清空；
/// 2. 备份内容与本地导出一致（含媒体与模型 API Key），恢复时支持增量合并与全量覆盖。
library;

import 'dart:async';

import 'package:findr_core/findr_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../platform/backup.dart';
import '../../platform/runtime.dart';
import '../../platform/webdav_backup.dart';
import '../../theme/tokens.dart';
import '../../ui/kit.dart';

const List<int> _keepOptions = <int>[3, 5, 10, 0];

class WebDavBackupSection extends ConsumerStatefulWidget {
  const WebDavBackupSection({super.key, this.onBusyChanged});

  /// 通知外层 [BackupScreen] 当前是否有进行中的网络/导入任务，用于锁定返回与切换。
  final ValueChanged<bool>? onBusyChanged;

  @override
  ConsumerState<WebDavBackupSection> createState() => _WebDavBackupSectionState();
}

class _WebDavBackupSectionState extends ConsumerState<WebDavBackupSection> {
  final _url = TextEditingController();
  final _username = TextEditingController();
  final _password = TextEditingController();
  final _remoteDir = TextEditingController();

  bool _loaded = false;
  bool _obscurePassword = true;
  bool _configExpanded = true;
  int _keepCount = WebDavSettings.defaultKeepCount;

  bool _testing = false;
  String? _testError;
  bool _canForceSave = false;
  bool _testPassed = false;

  bool _uploading = false;
  WebDavUploadPhase? _uploadPhase;
  int _uploadPercent = 0;
  WebDavUploadOutcome? _uploadOutcome;

  bool _loadingList = false;
  bool _listLoaded = false;
  String? _listError;
  List<WebDavRemoteFile> _remoteFiles = const <WebDavRemoteFile>[];

  bool _restoring = false;
  String? _restoringFile;
  WebDavRestorePhase? _restorePhase;
  int? _restorePercent;
  bool _fullImport = false;
  bool _lastFullImport = false;
  ImportResult? _imported;
  ({int restored, int cleared})? _keyRestore;

  bool _lastNotifiedBusy = false;
  bool get _busy => _testing || _uploading || _loadingList || _restoring;

  RuntimeState get _rt {
    final v = ref.read(runtimeProvider).value;
    if (v == null) throw StateError('运行时尚未就绪');
    return v;
  }

  void _syncBusy() {
    final now = _busy;
    if (now != _lastNotifiedBusy) {
      _lastNotifiedBusy = now;
      widget.onBusyChanged?.call(now);
    }
  }

  void _setStateAndSync(VoidCallback fn) {
    setState(fn);
    _syncBusy();
  }

  @override
  void dispose() {
    if (_lastNotifiedBusy) {
      widget.onBusyChanged?.call(false);
    }
    _url.dispose();
    _username.dispose();
    _password.dispose();
    _remoteDir.dispose();
    super.dispose();
  }

  Future<void> _loadOnce(RuntimeState rt) async {
    if (_loaded) return;
    _loaded = true;
    final saved = rt.webdav;
    if (saved != null && saved.configured) {
      _url.text = saved.url;
      _username.text = saved.username;
      _remoteDir.text = saved.remoteDir;
      _keepCount = saved.keepCount;
      _configExpanded = false;
    } else {
      _remoteDir.text = WebDavSettings.defaultRemoteDir;
      _keepCount = WebDavSettings.defaultKeepCount;
      _configExpanded = true;
    }
    final pwd = await ref.read(webDavPasswordStoreProvider).read();
    if (!mounted) return;
    if (pwd != null && pwd.isNotEmpty) {
      _password.text = pwd;
    }
    setState(() {});
  }

  WebDavSettings _buildDraftSettings(WebDavSettings? existing) => WebDavSettings(
    url: _url.text.trim(),
    username: _username.text.trim(),
    remoteDir: _remoteDir.text.trim(),
    keepCount: _keepCount,
    lastBackupAt: existing?.lastBackupAt,
  );

  WebDavConfig _buildConfig(WebDavSettings settings, String password) => WebDavConfig(
    url: settings.url,
    username: settings.username,
    password: password,
    remoteDir: settings.remoteDir,
  );

  void _onFieldChanged() {
    if (_testError != null || _canForceSave || _testPassed) {
      setState(() {
        _testError = null;
        _canForceSave = false;
        _testPassed = false;
      });
    }
  }

  Future<void> _saveConfig({required bool testFirst}) async {
    final rt = _rt;
    final draft = _buildDraftSettings(rt.webdav);
    final password = _password.text;

    try {
      normalizeWebDavBaseUri(draft.url);
      normalizeWebDavDirSegments(draft.remoteDir);
    } on WebDavException catch (e) {
      setState(() {
        _testError = null;
        _canForceSave = false;
        _testPassed = false;
      });
      _toast(e.message, error: true);
      return;
    }

    _setStateAndSync(() {
      _testing = true;
      _testError = null;
      _canForceSave = false;
      _testPassed = false;
    });

    try {
      if (testFirst) {
        await ref.read(webDavClientProvider).testConnection(_buildConfig(draft, password));
      }
      writeWebDavSettings(rt.driver, draft);
      await ref.read(webDavPasswordStoreProvider).write(password);
      await ref.read(runtimeProvider.notifier).refresh();
      if (!mounted) return;
      _setStateAndSync(() {
        _testPassed = testFirst;
        _testError = null;
        _canForceSave = false;
        _configExpanded = false;
        // 服务器或目录可能变了，旧列表作废
        _listLoaded = false;
        _remoteFiles = const <WebDavRemoteFile>[];
        _listError = null;
      });
      _toast(testFirst ? '连接通过，WebDAV 配置已保存' : 'WebDAV 配置已保存');
    } catch (e) {
      if (!mounted) return;
      final msg = plainError(e);
      setState(() {
        _testError = msg;
        _canForceSave = true;
        _testPassed = false;
      });
      if (!testFirst) {
        _toast('保存失败：$msg', error: true);
      }
    } finally {
      if (mounted) _setStateAndSync(() => _testing = false);
    }
  }

  Future<void> _clearConfig() async {
    final yes = await _confirmDialog(
      title: '清除 WebDAV 配置',
      body: '将移除本机保存的服务器地址、账号与密码，不会删除云端已有的备份文件。',
      confirmLabel: '清除',
      danger: true,
    );
    if (!yes || !mounted) return;

    final rt = _rt;
    deleteWebDavSettings(rt.driver);
    await ref.read(webDavPasswordStoreProvider).write(null);
    await ref.read(runtimeProvider.notifier).refresh();
    if (!mounted) return;
    setState(() {
      _url.clear();
      _username.clear();
      _password.clear();
      _remoteDir.text = WebDavSettings.defaultRemoteDir;
      _keepCount = WebDavSettings.defaultKeepCount;
      _configExpanded = true;
      _testError = null;
      _canForceSave = false;
      _testPassed = false;
      _uploadOutcome = null;
      _listLoaded = false;
      _listError = null;
      _remoteFiles = const <WebDavRemoteFile>[];
    });
    _toast('已清除 WebDAV 配置');
  }

  Future<void> _uploadNow() async {
    final rt = _rt;
    final saved = rt.webdav;
    if (saved == null || !saved.configured) {
      _toast('尚未配置 WebDAV', error: true);
      return;
    }

    _setStateAndSync(() {
      _uploading = true;
      _uploadPhase = WebDavUploadPhase.packing;
      _uploadPercent = 0;
      _uploadOutcome = null;
    });

    try {
      final password = (await ref.read(webDavPasswordStoreProvider).read()) ?? '';
      final secrets = await collectApiSecrets(ref.read(apiKeyStoreProvider));
      final outcome = await uploadBackupToWebDav(
        db: rt.driver,
        client: ref.read(webDavClientProvider),
        settings: saved,
        password: password,
        version: rt.version,
        secrets: secrets,
        onPhase: (phase) {
          if (!mounted) return;
          setState(() => _uploadPhase = phase);
        },
        onProgress: (sent, total) {
          if (!mounted || total <= 0) return;
          final pct = ((sent * 100) ~/ total).clamp(0, 100);
          if (pct != _uploadPercent) {
            setState(() => _uploadPercent = pct);
          }
        },
      );
      await ref.read(runtimeProvider.notifier).refresh();
      if (!mounted) return;
      setState(() => _uploadOutcome = outcome);
      _toast(
        outcome.prunedCount > 0
            ? '备份已上传（清理 ${outcome.prunedCount} 份旧备份）'
            : '备份已上传',
      );
      // 上传后顺手同步云端列表，不用再手动点刷新就能看到新存档
      unawaited(_refreshRemoteList(silent: true));
    } catch (e) {
      if (mounted) _dialog('上传失败', plainError(e));
    } finally {
      if (mounted) {
        _setStateAndSync(() {
          _uploading = false;
          _uploadPhase = null;
        });
      }
    }
  }

  Future<void> _refreshRemoteList({bool silent = false}) async {
    final rt = _rt;
    final saved = rt.webdav;
    if (saved == null || !saved.configured) {
      if (!silent) _toast('尚未配置 WebDAV', error: true);
      return;
    }

    _setStateAndSync(() {
      _loadingList = true;
      _listError = null;
    });

    try {
      final password = (await ref.read(webDavPasswordStoreProvider).read()) ?? '';
      final files = await ref
          .read(webDavClientProvider)
          .listBackups(_buildConfig(saved, password));
      if (!mounted) return;
      setState(() {
        _remoteFiles = files;
        _listLoaded = true;
        _listError = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _listError = plainError(e));
    } finally {
      if (mounted) _setStateAndSync(() => _loadingList = false);
    }
  }

  Future<void> _restoreFile(WebDavRemoteFile file) async {
    final rt = _rt;
    final saved = rt.webdav;
    if (saved == null || !saved.configured) return;

    if (_fullImport) {
      final yes = await _confirmDialog(
        title: '全量导入会清空本机数据',
        body:
            '本机现有的卡片、分类、位置、设置（含提示词）、媒体与 API Key 都会被清空，'
            '然后完整使用云端备份「${file.name}」。WebDAV 连接配置会保留。此操作不可撤销。',
        confirmLabel: '清空并导入',
        danger: true,
      );
      if (!yes || !mounted) return;
    }

    _setStateAndSync(() {
      _restoring = true;
      _restoringFile = file.name;
      _restorePhase = WebDavRestorePhase.downloading;
      _restorePercent = null;
      _imported = null;
      _keyRestore = null;
      _lastFullImport = _fullImport;
    });

    try {
      final password = (await ref.read(webDavPasswordStoreProvider).read()) ?? '';
      final res = await downloadAndImportFromWebDav(
        db: rt.driver,
        client: ref.read(webDavClientProvider),
        settings: saved,
        password: password,
        fileName: file.name,
        fullReplace: _lastFullImport,
        onPhase: (phase) {
          if (!mounted) return;
          setState(() => _restorePhase = phase);
        },
        onProgress: (received, total) {
          if (!mounted || total == null || total <= 0) return;
          final pct = ((received * 100) ~/ total).clamp(0, 100);
          if (pct != _restorePercent) {
            setState(() => _restorePercent = pct);
          }
        },
      );
      final keys = await restoreApiSecrets(ref.read(apiKeyStoreProvider), res.apiKeys);
      await ref.read(runtimeProvider.notifier).refresh();
      if (!mounted) return;
      setState(() {
        _imported = res;
        _keyRestore = keys;
      });
      _toast(_lastFullImport ? '全量导入完成，本机数据已按备份替换' : '增量导入完成，本地数据已更新');
    } catch (e) {
      if (mounted) {
        _dialog('导入失败', '${plainError(e)}\n\n常见原因：网络中断、不是 Findr 备份或文件已损坏。');
      }
    } finally {
      if (mounted) {
        _setStateAndSync(() {
          _restoring = false;
          _restoringFile = null;
          _restorePhase = null;
          _restorePercent = null;
        });
      }
    }
  }

  Future<void> _deleteRemoteFile(WebDavRemoteFile file) async {
    final rt = _rt;
    final saved = rt.webdav;
    if (saved == null || !saved.configured) return;

    final yes = await _confirmDialog(
      title: '删除云端备份',
      body: '将从 WebDAV 删除「${file.name}」，本机数据不受影响。此操作不可撤销。',
      confirmLabel: '删除',
      danger: true,
    );
    if (!yes || !mounted) return;

    _setStateAndSync(() => _loadingList = true);
    try {
      final password = (await ref.read(webDavPasswordStoreProvider).read()) ?? '';
      await ref
          .read(webDavClientProvider)
          .deleteFile(_buildConfig(saved, password), file.name);
      if (!mounted) return;
      setState(() {
        _remoteFiles = _remoteFiles.where((f) => f.name != file.name).toList();
      });
      _toast('已删除 ${file.name}');
    } catch (e) {
      if (mounted) _dialog('删除失败', plainError(e));
    } finally {
      if (mounted) _setStateAndSync(() => _loadingList = false);
    }
  }

  Future<bool> _confirmDialog({
    required String title,
    required String body,
    required String confirmLabel,
    bool danger = false,
  }) async {
    final c = FindrColors.of(context);
    final yes = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title, style: TextStyle(fontSize: 16, color: c.text)),
        content: Text(
          body,
          style: TextStyle(fontSize: 13, height: 1.5, color: c.textSecondary),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text('取消', style: TextStyle(color: c.textSecondary)),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(confirmLabel, style: TextStyle(color: danger ? c.danger : c.record)),
          ),
        ],
      ),
    );
    return yes == true;
  }

  void _dialog(String title, String body) {
    final c = FindrColors.of(context);
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title, style: TextStyle(fontSize: 16, color: c.text)),
        content: Text(
          body,
          style: TextStyle(fontSize: 13, height: 1.5, color: c.textSecondary),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text('好', style: TextStyle(color: c.record)),
          ),
        ],
      ),
    );
  }

  void _toast(String message, {bool error = false}) =>
      showFindrToast(context, message, error: error);

  @override
  Widget build(BuildContext context) {
    final rt = ref.watch(runtimeProvider).value;
    if (rt == null) return const SizedBox.shrink();
    if (!_loaded) {
      unawaited(_loadOnce(rt));
    }

    final saved = rt.webdav;
    final configured = saved != null && saved.configured;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (configured) ...<Widget>[
          _buildUploadPanel(saved),
          const SizedBox(height: Spacing.three),
          _buildRestorePanel(),
          const SizedBox(height: Spacing.three),
        ],
        _buildConfigPanel(saved),
      ],
    );
  }

  Widget _buildUploadPanel(WebDavSettings saved) {
    final c = FindrColors.of(context);
    final outcome = _uploadOutcome;
    final hint = saved.lastBackupAt != null ? '上次 ${_fmtWhen(saved.lastBackupAt!)}' : '尚未备份';
    return Panel(
      title: '上传备份',
      hint: hint,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          FindrButton(
            title: _uploading ? _uploadButtonLabel() : '立即上传备份',
            loading: _uploading,
            onPressed: _busy ? null : _uploadNow,
          ),
          if (outcome != null) ...<Widget>[
            const SizedBox(height: Spacing.two),
            Text(
              '已上传 · 卡片 ${outcome.report.cards} · 媒体 ${outcome.report.mediaWritten}/${outcome.report.mediaTotal} · '
              '${_fmtBytes(outcome.report.bytes)}'
              '${outcome.prunedCount > 0 ? ' · 清理 ${outcome.prunedCount} 份旧备份' : ''}',
              style: TextStyle(fontSize: 12, height: 1.4, color: c.textSecondary),
            ),
            if (outcome.report.mediaMissing.isNotEmpty) ...<Widget>[
              const SizedBox(height: Spacing.two),
              Notice(
                tone: NoticeTone.warn,
                text: '有 ${outcome.report.mediaMissing.length} 个媒体文件在磁盘上已不存在，未能进包。',
              ),
            ],
          ],
        ],
      ),
    );
  }

  Widget _buildRestorePanel() {
    final c = FindrColors.of(context);
    final imported = _imported;
    return Panel(
      title: '云端恢复',
      hint: _fullImport ? '先清空本机，再完整恢复' : '保留本机，只合并备份',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              FindrChip(
                label: '增量导入',
                dense: true,
                active: !_fullImport,
                onPressed: _busy ? null : () => setState(() => _fullImport = false),
              ),
              const SizedBox(width: Spacing.two),
              FindrChip(
                label: '全量导入',
                dense: true,
                active: _fullImport,
                onPressed: _busy ? null : () => setState(() => _fullImport = true),
              ),
            ],
          ),
          const SizedBox(height: Spacing.three),
          FindrButton(
            title: _loadingList
                ? '正在读取云端列表…'
                : (_listLoaded ? '刷新云端列表' : '读取云端备份列表'),
            variant: FindrButtonVariant.secondary,
            loading: _loadingList,
            onPressed: _busy ? null : () => _refreshRemoteList(),
          ),
          if (_listError != null) ...<Widget>[
            const SizedBox(height: Spacing.three),
            Notice(title: '获取列表失败', tone: NoticeTone.danger, text: _listError!),
          ],
          if (_listLoaded && _listError == null && _remoteFiles.isEmpty) ...<Widget>[
            const SizedBox(height: Spacing.three),
            const Notice(text: '云端目录下暂无 .findrpack 备份文件。'),
          ],
          if (_remoteFiles.isNotEmpty) ...<Widget>[
            const SizedBox(height: Spacing.three),
            for (var i = 0; i < _remoteFiles.length; i++) ...<Widget>[
              if (i > 0) const FindrDivider(),
              _buildRemoteFileRow(_remoteFiles[i], c),
            ],
          ],
          if (_restoring && _restoringFile != null) ...<Widget>[
            const SizedBox(height: Spacing.three),
            Notice(
              title: _restoreStatusLabel(),
              text: _restoringFile!,
            ),
          ],
          if (imported != null) ...<Widget>[
            const SizedBox(height: Spacing.three),
            Notice(
              title: '导入完成 · 备份来自 ${_fmtWhen(imported.manifestInfo.exportedAt)}',
              tone: NoticeTone.success,
              text: _importSummary(imported),
            ),
          ],
          if (_keyRestore != null &&
              (_keyRestore!.restored > 0 || _keyRestore!.cleared > 0)) ...<Widget>[
            const SizedBox(height: Spacing.two),
            Notice(
              title: 'API Key',
              tone: NoticeTone.info,
              text: _keyRestore!.restored > 0
                  ? '已恢复 ${_keyRestore!.restored} 个 Key'
                        '${_keyRestore!.cleared > 0 ? '，并清空 ${_keyRestore!.cleared} 个备份中不存在的 Key' : ''}。'
                  : '已清空 ${_keyRestore!.cleared} 个备份中不存在的 Key。',
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildRemoteFileRow(WebDavRemoteFile file, FindrColors c) {
    final parsedLabel = _formatBackupFileTitle(file.name);
    final title = parsedLabel ?? _stripBackupExt(file.name);
    final meta = <String>[
      if (parsedLabel == null && file.modifiedAt != null) _fmtDateTime(file.modifiedAt!),
      if (file.size != null) _fmtBytes(file.size!),
    ].join(' · ');
    final isThisRestoring = _restoring && _restoringFile == file.name;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Spacing.two + 2),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w500,
                    color: c.text,
                  ),
                ),
                if (meta.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 2),
                  Text(
                    meta,
                    style: TextStyle(fontSize: 12, color: c.textSecondary),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: Spacing.two),
          FindrButton(
            title: isThisRestoring ? '处理中' : '恢复',
            variant: FindrButtonVariant.secondary,
            compact: true,
            expand: false,
            loading: isThisRestoring,
            onPressed: _busy ? null : () => _restoreFile(file),
          ),
          const SizedBox(width: Spacing.one),
          IconButton(
            tooltip: '删除云端备份',
            constraints: const BoxConstraints(minWidth: 36, minHeight: 36),
            padding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            icon: Icon(Icons.delete_outline_rounded, size: 19, color: c.textMuted),
            onPressed: _busy ? null : () => _deleteRemoteFile(file),
          ),
        ],
      ),
    );
  }

  Widget _buildConfigPanel(WebDavSettings? saved) {
    final c = FindrColors.of(context);
    final configured = saved != null && saved.configured;

    if (configured && !_configExpanded) {
      final host = Uri.tryParse(saved.url)?.host ?? saved.url;
      final dir = saved.remoteDir.isEmpty ? '/' : '/${saved.remoteDir}';
      final keepLabel = saved.keepCount == 0 ? '不限份数' : '保留 ${saved.keepCount} 份';
      return Panel(
        title: '服务器配置',
        child: ListRow(
          title: host,
          subtitle: '目录 $dir · $keepLabel',
          onTap: _busy ? null : () => setState(() => _configExpanded = true),
          right: FindrButton(
            title: '修改',
            variant: FindrButtonVariant.ghost,
            compact: true,
            expand: false,
            onPressed: _busy ? null : () => setState(() => _configExpanded = true),
          ),
        ),
      );
    }

    return Panel(
      title: configured ? '服务器配置' : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          FindrField(
            label: '服务器地址',
            controller: _url,
            placeholder: 'https://dav.example.com',
            keyboardType: TextInputType.url,
            enabled: !_busy,
            onChanged: (_) => _onFieldChanged(),
          ),
          const SizedBox(height: Spacing.three),
          FindrField(
            label: '用户名',
            controller: _username,
            enabled: !_busy,
            onChanged: (_) => _onFieldChanged(),
          ),
          const SizedBox(height: Spacing.three),
          FindrField(
            label: '密码',
            controller: _password,
            obscure: _obscurePassword,
            enabled: !_busy,
            onChanged: (_) => _onFieldChanged(),
            suffixIcon: IconButton(
              tooltip: _obscurePassword ? '显示密码' : '隐藏密码',
              icon: Icon(
                _obscurePassword ? Icons.visibility_outlined : Icons.visibility_off_outlined,
                size: 18,
                color: c.textMuted,
              ),
              onPressed: () => setState(() => _obscurePassword = !_obscurePassword),
            ),
          ),
          const SizedBox(height: Spacing.three),
          FindrField(
            label: '远端目录',
            controller: _remoteDir,
            placeholder: 'findR',
            enabled: !_busy,
            onChanged: (_) => _onFieldChanged(),
          ),
          const SizedBox(height: Spacing.three),
          Text(
            '云端保留份数',
            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: c.textSecondary),
          ),
          const SizedBox(height: Spacing.two),
          Wrap(
            spacing: Spacing.two,
            runSpacing: Spacing.two,
            children: <Widget>[
              for (final count in _keepOptions)
                FindrChip(
                  label: count == 0 ? '不限' : '$count 份',
                  dense: true,
                  active: _keepCount == count,
                  onPressed: _busy ? null : () => setState(() => _keepCount = count),
                ),
            ],
          ),
          const SizedBox(height: Spacing.four),
          FindrButton(
            title: _testing ? '正在检测连接…' : '测试并保存',
            loading: _testing,
            onPressed: _busy ? null : () => _saveConfig(testFirst: true),
          ),
          if (_testError != null) ...<Widget>[
            const SizedBox(height: Spacing.three),
            Notice(title: '连接失败', tone: NoticeTone.danger, text: _testError!),
            if (_canForceSave) ...<Widget>[
              const SizedBox(height: Spacing.two),
              FindrButton(
                title: '仍然保存',
                variant: FindrButtonVariant.secondary,
                onPressed: _busy ? null : () => _saveConfig(testFirst: false),
              ),
            ],
          ],
          if (configured) ...<Widget>[
            const SizedBox(height: Spacing.two),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: <Widget>[
                FindrButton(
                  title: '收起',
                  variant: FindrButtonVariant.ghost,
                  compact: true,
                  expand: false,
                  onPressed: _busy ? null : () => setState(() => _configExpanded = false),
                ),
                FindrButton(
                  title: '清除配置',
                  variant: FindrButtonVariant.ghost,
                  compact: true,
                  expand: false,
                  onPressed: _busy ? null : _clearConfig,
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  String _uploadButtonLabel() => switch (_uploadPhase) {
    WebDavUploadPhase.packing => '正在打包…',
    WebDavUploadPhase.uploading =>
      _uploadPercent > 0 ? '正在上传 $_uploadPercent%…' : '正在上传…',
    WebDavUploadPhase.pruning => '正在清理旧备份…',
    null => '正在处理…',
  };

  String _restoreStatusLabel() => switch (_restorePhase) {
    WebDavRestorePhase.downloading =>
      _restorePercent != null ? '正在下载备份 $_restorePercent%…' : '正在下载备份…',
    WebDavRestorePhase.importing => '正在写入本机…',
    null => '正在处理…',
  };

  String _importSummary(ImportResult r) {
    final rep = r.report;
    final lines = <String>[
      '模式 ${_lastFullImport ? '全量覆盖' : '增量合并'}',
      '卡片 新增 ${rep.cardsInserted} · 更新 ${rep.cardsUpdated} · 保留 ${rep.cardsKeptLocal}',
      '媒体 写入 ${rep.mediaWritten} · 覆盖 ${rep.mediaOverwritten}',
      '分类 新增 ${rep.categoriesInserted} · 保留 ${rep.categoriesKeptLocal}',
      '位置 新增 ${rep.locationsInserted} · 保留 ${rep.locationsKeptLocal}',
      '别名 新增 ${rep.aliasesInserted} · 设置 写入 ${rep.settingsWritten}（全量覆盖）',
    ];
    if (rep.remappedCategoryRefs + rep.remappedLocationRefs > 0) {
      lines.add(
        '按名字重对齐：分类 ${rep.remappedCategoryRefs} · 位置 ${rep.remappedLocationRefs}',
      );
    }
    if (rep.droppedRefs > 0) {
      lines.add('注意：${rep.droppedRefs} 处引用对不上，已置空');
    }
    if (rep.conflicts.isNotEmpty) {
      final names = rep.conflicts
          .take(6)
          .map((c) => '· ${c.kind == 'category' ? '分类' : '位置'}「${c.name}」')
          .join('\n');
      lines.add('同名冲突 ${rep.conflicts.length} 处（保留了本机那份）：\n$names');
    }
    return lines.join('\n');
  }

  String _fmtBytes(int n) {
    if (n < 1024) return '$n B';
    if (n < 1024 * 1024) return '${(n / 1024).toStringAsFixed(1)} KB';
    return '${(n / 1024 / 1024).toStringAsFixed(2)} MB';
  }

  String _fmtWhen(String iso) {
    if (iso.isEmpty) return '未知时间';
    final d = DateTime.tryParse(iso);
    if (d == null) return iso;
    return _fmtDateTime(d);
  }

  static final RegExp _autoNameRe = RegExp(
    r'^findr-(\d{4})(\d{2})(\d{2})-(\d{2})(\d{2})(\d{2})?\.findrpack$',
    caseSensitive: false,
  );

  /// 自动命名的备份文件直接展示可读时间（如 `2026-12-08 22:54:18`），
  /// 避免 `findr-...findrpack` 在窄屏被截断且与副标题时间重复。
  String? _formatBackupFileTitle(String fileName) {
    final m = _autoNameRe.firstMatch(fileName);
    if (m == null) return null;
    final base = '${m.group(1)}-${m.group(2)}-${m.group(3)} ${m.group(4)}:${m.group(5)}';
    final sec = m.group(6);
    return sec == null ? base : '$base:$sec';
  }

  String _stripBackupExt(String fileName) => fileName.toLowerCase().endsWith(backupExt)
      ? fileName.substring(0, fileName.length - backupExt.length)
      : fileName;

  String _fmtDateTime(DateTime d) {
    final l = d.toLocal();
    String p(int n) => n.toString().padLeft(2, '0');
    return '${l.year}-${p(l.month)}-${p(l.day)} ${p(l.hour)}:${p(l.minute)}';
  }
}
