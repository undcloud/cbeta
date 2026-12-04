import 'dart:async';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart' hide Text;
import 'package:flutter/services.dart'
    show Clipboard, ClipboardData, PlatformException;
import 'package:share_plus/share_plus.dart';
import '../common/app_log.dart';
import '../common/perf_diagnostics.dart';
import '../common/perf_log.dart';
import '../dictionary/fodict_download_manager.dart';
import '../download/download_manager.dart';
import '../download/download_models.dart';
import '../download/update_manager.dart';
import '../mirror/mirror_importer.dart';
import '../mirror/mirror_models.dart';
import '../mirror/mirror_storage.dart';
import '../common/app_nav.dart';
import '../scripture/index_maintenance.dart';
import '../scripture/index_update_service.dart';
import '../scripture/index_update_status.dart';
import '../widgets/display_text.dart';

/// 搜尋索引（`.sidx`）的除錯入口：清除與重建，不需要重新下載經文。
///
/// 索引是經文的派生物，這顆按鈕只驗得出「索引到底省下多少時間」這件事。
/// 只在診斷模式（debug 或 `--dart-define=BENCHMARK_LOGS=true` 的 release）
/// 顯示，正式 release 包一律隱藏；開關直接沿用 `PerfDiagnostics.enabled`。
const bool searchIndexDebugEntriesVisible = PerfDiagnostics.enabled;

Future<void> showOfflineDataManager(BuildContext context) {
  Navigator.of(context).pop();
  final rootContext = navigatorKey.currentContext ?? context;
  return showDownloadStatusPanel(rootContext);
}

bool _downloadStatusPanelOpen = false;

Future<void> showDownloadStatusPanel(BuildContext context) async {
  if (_downloadStatusPanelOpen) return;
  AppLog.op('panel.open');
  _downloadStatusPanelOpen = true;
  try {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (context) =>
          _DownloadStatusPanel(onDisposed: _markDownloadStatusPanelClosed),
    );
  } finally {
    _downloadStatusPanelOpen = false;
    AppLog.op('panel.close');
  }
}

void _markDownloadStatusPanelClosed() => _downloadStatusPanelOpen = false;

class DownloadInfoButton extends StatefulWidget {
  const DownloadInfoButton({super.key, required this.onPressed});
  final VoidCallback onPressed;

  @override
  State<DownloadInfoButton> createState() => _DownloadInfoButtonState();
}

class _DownloadInfoButtonState extends State<DownloadInfoButton> {
  @override
  void initState() {
    super.initState();
    downloadManager.addListener(_onManagerChanged);
    fodictDownloadManager.addListener(_onManagerChanged);
    updateManager.addListener(_onManagerChanged);
    indexUpdateService.addListener(_onManagerChanged);
    mirrorImporter.addListener(_onManagerChanged);
  }

  void _onManagerChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    downloadManager.removeListener(_onManagerChanged);
    fodictDownloadManager.removeListener(_onManagerChanged);
    updateManager.removeListener(_onManagerChanged);
    indexUpdateService.removeListener(_onManagerChanged);
    mirrorImporter.removeListener(_onManagerChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final active =
        downloadManager.isDownloading ||
        fodictDownloadManager.isDownloading ||
        updateManager.isUpdating ||
        indexUpdateService.isActive ||
        mirrorImporter.isImporting;
    return IconButton(
      tooltip: displayText('下載管理', context),
      onPressed: widget.onPressed,
      // 工作中固定亮綠、不閃爍：閃爍要 60fps 持續重繪，匯入時會持續
      // 推高 native 記憶體，也會讓「是否還在跑」更難一眼判斷。
      icon: Icon(
        Icons.info_outline_rounded,
        color: active ? Colors.green.shade600 : null,
      ),
    );
  }
}

class _DownloadStatusPanel extends StatefulWidget {
  const _DownloadStatusPanel({this.onDisposed});

  final VoidCallback? onDisposed;

  @override
  State<_DownloadStatusPanel> createState() => _DownloadStatusPanelState();
}

class _DownloadStatusPanelState extends State<_DownloadStatusPanel> {
  /// 除錯入口的回報文字；null 時顯示固定說明。
  String? _indexStatus;
  bool _indexRebuilding = false;
  bool _copyingLocalZip = false;
  bool _exportingLog = false;
  bool _savingLog = false;
  bool _clearingLog = false;

  @override
  void dispose() {
    widget.onDisposed?.call();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(
        16,
        16,
        16,
        MediaQuery.of(context).viewInsets.bottom + 16,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              displayText('下載管理', context),
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 4),
            _section([
              downloadManager,
              updateManager,
              mirrorImporter,
            ], _buildHeader),
            const SizedBox(height: 16),
            _section([updateManager], _buildUpdateSection),
            _section([
              downloadManager,
              mirrorImporter,
              updateManager,
            ], _buildDownloadSection),
            _section([indexUpdateService], _buildIndexUpdateSection),
            _section([downloadManager], _buildQueueSection),
            const SizedBox(height: 16),
            const Divider(),
            _section([fodictDownloadManager], _buildFodictDownloadSection),
            if (!kIsWeb && searchIndexDebugEntriesVisible) ...[
              const SizedBox(height: 16),
              const Divider(),
              _section([indexUpdateService], _buildIndexDebugSection),
            ],
            const SizedBox(height: 16),
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(displayText('關閉', context)),
            ),
          ],
        ),
      ),
    );
  }

  /// 各區塊只訂閱自己的 manager：通知時只重建這一塊。
  ///
  /// 以前整張面板共用一個 `Listenable.merge`，任一下載器每秒通知都會
  /// 重繪所有區塊（數十個 Text + 進度條），debug 實測每秒吃掉 2MB 以上
  /// native 高水位，所以按區塊切開。
  Widget _section(
    List<Listenable> listenables,
    List<Widget> Function(BuildContext context) builder,
  ) {
    return AnimatedBuilder(
      animation: listenables.length == 1
          ? listenables.single
          : Listenable.merge(listenables),
      builder: (context, _) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: builder(context),
      ),
    );
  }

  List<Widget> _buildHeader(BuildContext context) {
    final manager = downloadManager;
    return [
      Row(
        children: [
          Expanded(
            child: Text(
              displayText(
                '完整下載 ${manager.completeWorkCount} 部 · '
                '部分下載 ${manager.partialWorkCount} 部 · '
                '共 ${manager.downloadedJuanCount} 卷',
                context,
              ),
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
          const SizedBox(width: 8),
          TextButton.icon(
            onPressed: manager.isDownloading || mirrorImporter.isImporting
                ? null
                : () => _confirmUpdate(context),
            icon: const Icon(Icons.sync_rounded, size: 18),
            label: Text(
              displayText(updateManager.canResume ? '繼續更新' : '更新經目', context),
            ),
          ),
        ],
      ),
    ];
  }

  List<Widget> _buildQueueSection(BuildContext context) {
    final manager = downloadManager;
    final pendingGroups = <({DownloadGroup group, List<DownloadItem> items})>[];
    for (final group in manager.queue) {
      final items = group.items
          .where((item) => !manager.isItemComplete(item))
          .toList();
      if (items.isNotEmpty) {
        pendingGroups.add((group: group, items: items));
      }
    }
    if (pendingGroups.isEmpty) return const [];
    return [
      const SizedBox(height: 16),
      const Divider(),
      Row(
        children: [
          Expanded(
            child: Text(
              displayText('下載隊列（${manager.pendingWorkCount} 部未完成）', context),
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
          IconButton(
            tooltip: displayText('刪除所有下載任務', context),
            icon: const Icon(Icons.delete_sweep_outlined),
            onPressed: () {
              manager.clearQueue();
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(content: Text(displayText('已清除所有下載任務', context))),
              );
            },
          ),
        ],
      ),
      const SizedBox(height: 8),
      ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 200),
        child: ListView.builder(
          shrinkWrap: true,
          itemCount: pendingGroups.length,
          itemBuilder: (context, index) {
            final entry = pendingGroups[index];
            final group = entry.group;
            final juanCount = entry.items.fold<int>(
              0,
              (sum, item) => sum + manager.pendingJuans(item).length,
            );
            return ListTile(
              dense: true,
              title: Text(
                displayText(
                  group.label.replaceFirst(
                    RegExp(r'（\d+ 部）\s*$'),
                    '（${entry.items.length} 部）',
                  ),
                  context,
                ),
              ),
              subtitle: Text(
                displayText(
                  '${entry.items.length} 部經典 · $juanCount 卷',
                  context,
                ),
              ),
              trailing: IconButton(
                tooltip: displayText('移除此下載任務', context),
                icon: const Icon(Icons.delete_outline),
                onPressed: () => manager.removeFromQueue(group.id),
              ),
            );
          },
        ),
      ),
    ];
  }

  Future<void> _confirmUpdate(BuildContext context) async {
    if (mirrorImporter.isImporting) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(displayText('鏡像下載進行中，完成後再更新', context))),
      );
      return;
    }
    if (downloadManager.isDownloading) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(displayText('經文下載中，完成後再更新', context))),
      );
      return;
    }
    if (updateManager.canResume) {
      updateManager.resume();
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(displayText('更新經目', dialogContext)),
        content: Text(
          displayText(
            '檢查部類、冊別、作譯者、朝代清單。\n'
            '新增的佛典會在背景下載，可在面板中暫停；'
            '本機已下載但經目移除的作品只會提示，不會自動刪除。',
            dialogContext,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(displayText('取消', dialogContext)),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(displayText('開始更新', dialogContext)),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    final started = await updateManager.start();
    if (!started && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(displayText('目前無法更新，請等經文下載完成後再試', context))),
      );
    }
  }

  /// CBETA 按部下載與鏡像全量下載互斥，共用同一個進度與暫停/續傳區。
  List<Widget> _buildDownloadSection(BuildContext context) {
    final importer = mirrorImporter;
    final manager = downloadManager;
    final mirrorActive = importer.isImporting;
    final mirrorResumable =
        !mirrorActive &&
        (importer.phase == MirrorImportPhase.cancelled ||
            importer.phase == MirrorImportPhase.failed ||
            importer.hasPendingData ||
            importer.receivedBytes > 0);
    final mirrorMode = mirrorActive || mirrorResumable;
    final cbetaActive = manager.isDownloading;
    final cbetaResumable =
        !mirrorMode &&
        !cbetaActive &&
        manager.canResume &&
        !updateManager.isUpdating;

    return [
      const Divider(),
      Row(
        children: [
          const Icon(Icons.download_rounded, size: 18),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              displayText('經文下載', context),
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
          if (mirrorActive)
            IconButton(
              tooltip: displayText('暫停下載', context),
              onPressed: importer.cancel,
              icon: const Icon(Icons.pause_rounded),
            )
          else if (mirrorResumable)
            IconButton(
              tooltip: displayText(
                importer.phase == MirrorImportPhase.failed ? '重試下載' : '繼續下載',
                context,
              ),
              onPressed: updateManager.isUpdating
                  ? null
                  : () => unawaited(importer.resume()),
              icon: const Icon(Icons.play_arrow_rounded),
            )
          else if (cbetaActive)
            IconButton(
              tooltip: displayText('暫停下載', context),
              onPressed: manager.cancelDownload,
              icon: const Icon(Icons.pause_rounded),
            )
          else if (cbetaResumable)
            IconButton(
              tooltip: displayText('繼續下載', context),
              onPressed: manager.resumeDownload,
              icon: const Icon(Icons.play_arrow_rounded),
            ),
        ],
      ),
      if (mirrorMode)
        ..._buildMirrorProgress(context)
      else
        ..._buildCbetaProgress(context),
      if (PerfDiagnostics.enabled &&
          !kIsWeb &&
          defaultTargetPlatform == TargetPlatform.android)
        ..._buildLocalZipDebug(),
      const SizedBox(height: 12),
    ];
  }

  /// debug 專用：直接挑選本機全量 ZIP 匯入，跳過鏡像探測與下載。
  List<Widget> _buildLocalZipDebug() {
    return [
      Wrap(
        spacing: 4,
        children: [
          TextButton.icon(
            onPressed: _copyingLocalZip || mirrorImporter.isImporting
                ? null
                : () => unawaited(_importLocalZip()),
            icon: const Icon(Icons.folder_zip_outlined, size: 18),
            label: Text(displayText('從本機 ZIP 匯入（debug）', context)),
          ),
          TextButton.icon(
            onPressed: _exportingLog
                ? null
                : () => unawaited(_exportDebugLog()),
            icon: const Icon(Icons.description_outlined, size: 18),
            label: Text(displayText('匯出日誌（debug）', context)),
          ),
          TextButton.icon(
            onPressed: () => unawaited(_showLogDialog()),
            icon: const Icon(Icons.article_outlined, size: 18),
            label: Text(displayText('查看日誌（debug）', context)),
          ),
          TextButton.icon(
            onPressed: _savingLog
                ? null
                : () => unawaited(_saveLogToDownloads()),
            icon: const Icon(Icons.save_alt_outlined, size: 18),
            label: Text(displayText('存到 Download（debug）', context)),
          ),
          TextButton.icon(
            onPressed: _clearingLog ? null : () => unawaited(_clearLogs()),
            icon: const Icon(Icons.delete_outline_rounded, size: 18),
            label: Text(displayText('刪除日誌（debug）', context)),
          ),
        ],
      ),
      if (AppLog.filePath != null)
        Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Text(
            displayText('日誌：${AppLog.filePath}', context),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
      if (_copyingLocalZip)
        Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Row(
            children: [
              const SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
              const SizedBox(width: 8),
              Text(displayText('正在複製 ZIP 到暫存目錄…', context)),
            ],
          ),
        ),
    ];
  }

  Future<void> _exportDebugLog() async {
    AppLog.op('log.share');
    setState(() => _exportingLog = true);
    try {
      AppLog.info('[ui] export log requested');
      AppLog.flush();
      final files = await AppLog.exportFiles();
      if (!mounted) return;
      if (files.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(displayText('目前沒有可匯出的日誌', context))),
        );
        return;
      }
      final box = context.findRenderObject() as RenderBox?;
      await SharePlus.instance.share(
        ShareParams(
          files: [for (final path in files) XFile(path)],
          subject: 'xuefo debug log',
          text: 'xuefo debug 日誌\n${AppLog.filePath ?? ''}',
          sharePositionOrigin: box == null
              ? null
              : box.localToGlobal(Offset.zero) & box.size,
        ),
      );
    } catch (error, stack) {
      AppLog.error('[ui] export log', error, stack);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(displayText('匯出日誌失敗：$error', context))),
        );
      }
    } finally {
      if (mounted) setState(() => _exportingLog = false);
    }
  }

  String _tailLines(String text, int maxLines) {
    final lines = text.split('\n');
    if (lines.length <= maxLines) return text;
    return lines.sublist(lines.length - maxLines).join('\n');
  }

  Future<void> _showLogDialog() async {
    AppLog.op('log.view');
    AppLog.flush();
    final appTail = await AppLog.tail();
    final crashTail = await AppLog.crashTail();
    final memoryTail = await AppLog.memoryTail();
    final perfTail = await PerfLog.tail();
    final sections = <String>[
      if (perfTail.isNotEmpty) '===== perf.log =====\n$perfTail',
      if (memoryTail.isNotEmpty) '===== memory.log =====\n$memoryTail',
      if (appTail.isNotEmpty) appTail,
      if (crashTail.isNotEmpty) '===== native_crash.log =====\n$crashTail',
    ];
    final text = sections.join('\n\n');
    final shortSections = <String>[
      if (perfTail.isNotEmpty)
        '===== perf.log =====\n${_tailLines(perfTail, 60)}',
      if (memoryTail.isNotEmpty)
        '===== memory.log =====\n${_tailLines(memoryTail, 80)}',
      _tailLines(appTail, 60),
      if (crashTail.isNotEmpty)
        '===== native_crash.log =====\n${_tailLines(crashTail, 40)}',
    ];
    final shortText = shortSections.join('\n\n');
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(
          displayText('日誌（perf.log + memory.log + app.log 最後 150 行）', context),
        ),
        content: SizedBox(
          width: double.maxFinite,
          height: 420,
          child: SingleChildScrollView(
            child: SelectableText(
              text,
              style: const TextStyle(fontSize: 11, fontFamily: 'monospace'),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: shortText));
              if (dialogContext.mounted) Navigator.of(dialogContext).pop();
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(displayText('最後 60 行已複製', context))),
                );
              }
            },
            child: Text(displayText('複製最後 60 行', context)),
          ),
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: text));
              if (dialogContext.mounted) Navigator.of(dialogContext).pop();
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(displayText('日誌已複製', context))),
                );
              }
            },
            child: Text(displayText('複製全部', context)),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(displayText('關閉', context)),
          ),
        ],
      ),
    );
  }

  Future<void> _saveLogToDownloads() async {
    AppLog.op('log.save');
    setState(() => _savingLog = true);
    try {
      AppLog.flush();
      final path = await MirrorStorage.exportDebugLogToDownloads();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            displayText(path == null ? '沒有可儲存的日誌' : '已存到 $path', context),
          ),
        ),
      );
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(displayText('儲存日誌失敗：$error', context))),
        );
      }
    } finally {
      if (mounted) setState(() => _savingLog = false);
    }
  }

  /// debug 專用：清空磁碟上的日誌檔，減少事後複製／匯出時的 context 量。
  Future<void> _clearLogs() async {
    AppLog.op('log.clear');
    if (!mounted) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(displayText('刪除日誌（debug）', dialogContext)),
        content: Text(
          displayText(
            '將清空 app.log、perf.log、memory.log 與崩潰記錄（含輪替的舊檔）。'
            '建議先匯出或存檔再刪除。',
            dialogContext,
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(displayText('取消', dialogContext)),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(displayText('刪除', dialogContext)),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _clearingLog = true);
    try {
      final freed = await AppLog.clearLogs();
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(displayText('已刪除日誌（釋放 ${freed ~/ 1024} KB）', context)),
        ),
      );
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(displayText('刪除日誌失敗：$error', context))),
        );
      }
    } finally {
      if (mounted) setState(() => _clearingLog = false);
    }
  }

  Future<void> _importLocalZip() async {
    if (mirrorImporter.isImporting) return;
    AppLog.op('zip.pick');
    if (downloadManager.isDownloading) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(displayText('經文下載中，完成後再匯入本機 ZIP', context))),
      );
      return;
    }
    if (updateManager.isUpdating) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(displayText('經目更新中，完成後再匯入本機 ZIP', context))),
      );
      return;
    }

    final existing = await MirrorStorage.localImportZipPath();
    if (!mounted) return;
    final action = await showDialog<String>(
      context: context,
      builder: (dialogContext) => SimpleDialog(
        title: Text(displayText('從本機 ZIP 匯入（debug）', dialogContext)),
        children: [
          if (existing != null)
            SimpleDialogOption(
              onPressed: () => Navigator.of(dialogContext).pop('existing'),
              child: Text(displayText('重新匯入上次的 ZIP', dialogContext)),
            ),
          SimpleDialogOption(
            onPressed: () => Navigator.of(dialogContext).pop('pick'),
            child: Text(displayText('選擇 ZIP 檔案…', dialogContext)),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(displayText('取消', dialogContext)),
          ),
        ],
      ),
    );
    if (!mounted || action == null) return;

    var path = existing;
    if (action == 'pick') {
      path = await _pickAndCopyZip();
    }
    if (!mounted || path == null) return;

    final started = await mirrorImporter.startLocal(path);
    if (!started && mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            displayText(mirrorImporter.message ?? '本機 ZIP 匯入失敗', context),
          ),
        ),
      );
    }
  }

  Future<String?> _pickAndCopyZip() async {
    final uri = await MirrorStorage.pickZip();
    if (!mounted || uri == null) return null;
    setState(() => _copyingLocalZip = true);
    try {
      final path = await MirrorStorage.copyZipToLocal(uri);
      if (path == null && mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(displayText('複製 ZIP 失敗', context))),
        );
      }
      return path;
    } on PlatformException catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(displayText(error.message ?? '複製 ZIP 失敗', context)),
          ),
        );
      }
      return null;
    } finally {
      if (mounted) setState(() => _copyingLocalZip = false);
    }
  }

  List<Widget> _buildMirrorProgress(BuildContext context) {
    final importer = mirrorImporter;
    final progress = importer.progress;
    final active = importer.isImporting;
    final failed = progress.phase == MirrorImportPhase.failed;
    final pending = importer.hasPendingData && !active && !failed;
    final pausedWithBytes =
        !active &&
        !failed &&
        !pending &&
        progress.receivedBytes > 0 &&
        (progress.totalBytes <= 0 ||
            progress.receivedBytes < progress.totalBytes);
    final statusText = pending && (importer.message ?? '').isEmpty
        ? '鏡像已下載，待匯入（可繼續）'
        : pausedWithBytes
        ? '已暫停下載，繼續時會從這裡續傳'
        : importer.message ?? _mirrorPhaseText(progress.phase);
    final children = <Widget>[
      Text(
        displayText(statusText, context),
        style: failed
            ? TextStyle(color: Theme.of(context).colorScheme.error)
            : null,
      ),
    ];

    LinearProgressIndicator bar(double? value) => LinearProgressIndicator(
      value: value,
      minHeight: 6,
      borderRadius: BorderRadius.circular(4),
    );
    Widget detail(String text, [double? value]) => Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Row(
        children: [
          Expanded(
            child: Text(
              displayText(text, context),
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
          if (value != null)
            Text(
              '${(value * 100).round()}%',
              style: Theme.of(
                context,
              ).textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w600),
            ),
        ],
      ),
    );

    if (active) {
      children.add(const SizedBox(height: 8));
      if (progress.phase == MirrorImportPhase.downloading) {
        final fraction = progress.totalBytes > 0
            ? progress.bytesFraction
            : null;
        children.add(
          progress.totalBytes > 0
              ? bar(fraction)
              : const LinearProgressIndicator(),
        );
        children.add(
          detail(
            progress.totalBytes > 0
                ? '${formatMirrorBytes(progress.receivedBytes)} / '
                      '${formatMirrorBytes(progress.totalBytes)}'
                      ' · 速度 ${formatDownloadSpeed(progress.speedBytesPerSecond)}'
                : '已下載 ${formatMirrorBytes(progress.receivedBytes)}',
            progress.totalBytes > 0 ? fraction : null,
          ),
        );
      } else if (progress.phase == MirrorImportPhase.extracting) {
        final fraction = progress.totalWorks <= 0
            ? null
            : (progress.works / progress.totalWorks).clamp(0.0, 1.0);
        children.add(bar(fraction));
        children.add(
          detail(
            '${progress.works}/${progress.totalWorks} 部 · '
            '${progress.juans} 卷',
            fraction,
          ),
        );
      } else if (progress.phase == MirrorImportPhase.indexing) {
        final fraction = progress.indexTotal <= 0
            ? null
            : (progress.indexDone / progress.indexTotal).clamp(0.0, 1.0);
        children.add(bar(fraction));
        children.add(
          detail(
            progress.indexTotal > 0
                ? '已建索引 ${progress.indexDone}/${progress.indexTotal} 卷'
                : '已解壓 ${progress.works}/${progress.totalWorks} 部 · '
                      '${progress.juans} 卷',
            fraction,
          ),
        );
      } else {
        children.add(const LinearProgressIndicator());
      }
      if (progress.currentWork != null) {
        children.add(const SizedBox(height: 2));
        children.add(
          Text(
            displayText('目前：${progress.currentWork}', context),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        );
      }
      return children;
    }

    if (progress.totalWorks > 0) {
      children.add(const SizedBox(height: 4));
      children.add(
        LinearProgressIndicator(
          value: (progress.works / progress.totalWorks).clamp(0.0, 1.0),
        ),
      );
      children.add(const SizedBox(height: 4));
      children.add(
        Text(
          displayText(
            '${progress.works}/${progress.totalWorks} 部 · '
            '${progress.juans} 卷',
            context,
          ),
          style: Theme.of(context).textTheme.bodySmall,
        ),
      );
    } else if (progress.receivedBytes > 0) {
      if (progress.totalBytes > 0) {
        children.add(const SizedBox(height: 4));
        children.add(LinearProgressIndicator(value: progress.bytesFraction));
        children.add(const SizedBox(height: 4));
        children.add(
          Text(
            displayText(
              '已下載 ${formatMirrorBytes(progress.receivedBytes)} / '
              '${formatMirrorBytes(progress.totalBytes)}，繼續時會從這裡續傳',
              context,
            ),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        );
      } else {
        children.add(const SizedBox(height: 4));
        children.add(
          Text(
            displayText(
              '已下載 ${formatMirrorBytes(progress.receivedBytes)}，'
              '繼續時會從這裡續傳',
              context,
            ),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        );
      }
    }
    return children;
  }

  List<Widget> _buildCbetaProgress(BuildContext context) {
    final manager = downloadManager;
    final progress = manager.progress;
    final children = <Widget>[];
    if (manager.isDownloading && progress != null) {
      children.add(
        Row(
          children: [
            Expanded(
              child: Text(
                displayText(
                  '下載中：${progress.completedItems}/${progress.totalItems} 部'
                  ' · ${progress.completedJuans}/${progress.totalJuans} 卷',
                  context,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              displayText(
                '速度 ${formatDownloadSpeed(manager.downloadSpeedBytesPerSecond)}',
                context,
              ),
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      );
      children.add(const SizedBox(height: 4));
      children.add(LinearProgressIndicator(value: progress.fraction));
      if (progress.currentWork != null) {
        children.add(const SizedBox(height: 4));
        children.add(
          Text(
            displayText(
              progress.currentJuan == null
                  ? '目前：${progress.currentWork}'
                  : '目前：${progress.currentWork} 卷 ${progress.currentJuan}',
              context,
            ),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        );
      }
    } else {
      if (manager.status == DownloadStatus.completed) {
        children.add(
          Text(
            displayText('下載完成', context),
            style: const TextStyle(color: Colors.green),
          ),
        );
      } else if (manager.status == DownloadStatus.cancelled) {
        children.add(Text(displayText('已暫停下載', context)));
      } else if (manager.status == DownloadStatus.failed) {
        children.add(
          Text(
            displayText('下載中斷，尚有未完成的經卷', context),
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        );
      } else if (manager.hasQueuedItems) {
        children.add(Text(displayText('有未完成的下載任務', context)));
      } else {
        children.add(Text(displayText('目前沒有下載任務', context)));
      }
      if (manager.status == DownloadStatus.failed &&
          manager.failedWorkIds.isNotEmpty) {
        children.add(
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              displayText(
                '失敗作品：${manager.failedWorkIds.take(12).join('、')}'
                '${manager.failedWorkIds.length > 12 ? ' 等 ${manager.failedWorkIds.length} 部' : ''}',
                context,
              ),
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                color: Theme.of(context).colorScheme.error,
              ),
            ),
          ),
        );
      }
    }

    final local = mirrorImporter.local;
    if (local.importCompleted) {
      children.add(const SizedBox(height: 6));
      children.add(
        Text(
          displayText(
            '全量鏡像 ${local.release.isEmpty ? '' : local.release}'
            ' · ${local.importedWorks} 部 · ${local.importedJuans} 卷'
            '${local.importedAt == null ? '' : ' · ${_formatDate(local.importedAt!)}'}',
            context,
          ),
          style: Theme.of(context).textTheme.bodySmall,
        ),
      );
      if (local.publicZipPath.isNotEmpty) {
        children.add(
          Text(
            displayText('ZIP：${local.publicZipPath}', context),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        );
      } else if (local.zipPath.isNotEmpty) {
        children.add(
          Text(
            displayText('ZIP 暫存在私有目錄；匯出成功後會移到 Downloads', context),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        );
      }
    }
    return children;
  }

  String _mirrorPhaseText(MirrorImportPhase phase) => switch (phase) {
    MirrorImportPhase.idle => '從鏡像站一次下載全部佛典',
    MirrorImportPhase.probing => '正在檢查鏡像...',
    MirrorImportPhase.downloading => '正在下載鏡像...',
    MirrorImportPhase.extracting => '正在解壓經文...',
    MirrorImportPhase.indexing => '正在建立搜尋索引...',
    MirrorImportPhase.exporting => '正在匯出壓縮檔...',
    MirrorImportPhase.completed => '鏡像匯入完成',
    MirrorImportPhase.failed => '鏡像下載失敗',
    MirrorImportPhase.cancelled => '已暫停鏡像下載',
  };

  String _formatDate(DateTime value) {
    final local = value.toLocal();
    String two(int number) => number.toString().padLeft(2, '0');
    return '${local.year}-${two(local.month)}-${two(local.day)}';
  }

  List<Widget> _buildUpdateSection(BuildContext context) {
    final manager = updateManager;
    final progress = manager.progress;
    if (manager.status == UpdateStatus.idle && manager.orphanedWorks.isEmpty) {
      return const [];
    }
    final counts = progress.totalWorks == 0
        ? ''
        : '（${progress.checkedWorks}/${progress.totalWorks} 部）';
    final statusText = switch (manager.status) {
      UpdateStatus.idle => '新版經目已移除以下作品',
      UpdateStatus.completed => progress.message ?? '更新完成',
      UpdateStatus.failed => progress.message ?? '更新中斷',
      _ => '${progress.message ?? ''}$counts',
    };
    return [
      Row(
        children: [
          const Icon(Icons.sync_rounded, size: 18),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              displayText('經目更新', context),
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
          if (manager.isUpdating)
            IconButton(
              tooltip: displayText('暫停更新', context),
              onPressed: manager.pause,
              icon: const Icon(Icons.pause_rounded),
            )
          else if (manager.canResume)
            IconButton(
              tooltip: displayText('繼續更新', context),
              onPressed: manager.resume,
              icon: const Icon(Icons.play_arrow_rounded),
            ),
          IconButton(
            tooltip: displayText('刪除更新任務', context),
            onPressed: manager.deleteTask,
            icon: const Icon(Icons.delete_outline),
          ),
        ],
      ),
      Text(
        displayText(statusText, context),
        style: manager.status == UpdateStatus.failed
            ? TextStyle(color: Theme.of(context).colorScheme.error)
            : null,
      ),
      const SizedBox(height: 2),
      Text(
        displayText(
          '已新增 ${progress.updatedWorks} 部 · '
          '下架 ${progress.removedWorks} 部'
          '${progress.skippedWorks > 0 ? ' · 無 HTML 版 ${progress.skippedWorks} 部' : ''}'
          '${progress.failedWorks > 0 ? ' · 失敗 ${progress.failedWorks} 部' : ''}',
          context,
        ),
        style: Theme.of(context).textTheme.bodySmall,
      ),
      if (manager.orphanedWorks.isNotEmpty) ...[
        const SizedBox(height: 4),
        Text(
          displayText(
            '已下架但仍在本機：'
            '${manager.orphanedWorks.take(12).join('、')}'
            '${manager.orphanedWorks.length > 12 ? ' 等 ${manager.orphanedWorks.length} 部' : ''}',
            context,
          ),
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.bodySmall?.copyWith(
            color: Theme.of(context).colorScheme.error,
          ),
        ),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton(
            onPressed: manager.clearOrphanedWorks,
            child: Text(displayText('知道了', context)),
          ),
        ),
      ],
      if (manager.isUpdating) ...[
        const SizedBox(height: 6),
        LinearProgressIndicator(value: progress.fraction),
        if (progress.currentWork != null) ...[
          const SizedBox(height: 4),
          Text(
            displayText('目前：${progress.currentWork}', context),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
        if (progress.receivedBytes > 0) ...[
          const SizedBox(height: 2),
          Text(
            displayText(
              '${formatDownloadBytes(progress.receivedBytes)}'
              '${progress.totalBytes > 0 ? ' / ${formatDownloadBytes(progress.totalBytes)}' : ''}'
              ' · 速度 ${formatDownloadSpeed(manager.downloadSpeedBytesPerSecond)}',
              context,
            ),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ],
      if (manager.error != null &&
          (manager.status == UpdateStatus.failed ||
              progress.failedWorks > 0)) ...[
        const SizedBox(height: 4),
        Text(
          manager.error!,
          style: TextStyle(color: Theme.of(context).colorScheme.error),
        ),
      ],
      const SizedBox(height: 12),
      const Divider(),
    ];
  }

  /// 背景索引更新與一般下載分開顯示，完成/失敗狀態也留在面板裡。
  List<Widget> _buildIndexUpdateSection(BuildContext context) {
    final progress = indexUpdateService.progress;
    if (progress.phase == IndexUpdatePhase.idle) return const [];
    return [
      const SizedBox(height: 4),
      IndexUpdateStatusView(progress: progress),
      const SizedBox(height: 12),
      const Divider(),
    ];
  }

  /// 除錯用：把派生的搜尋索引清掉或全量重建，經文本體不受影響。
  List<Widget> _buildIndexDebugSection(BuildContext context) {
    final busy = _indexRebuilding || indexUpdateService.isActive;
    return [
      Text(
        displayText('搜尋索引（除錯）', context),
        style: const TextStyle(fontWeight: FontWeight.bold),
      ),
      const SizedBox(height: 4),
      Text(
        displayText(_indexStatus ?? '索引是經文的派生物，刪掉就能重建；第一次搜尋會逐卷補回。', context),
        style: Theme.of(context).textTheme.bodySmall,
      ),
      const SizedBox(height: 8),
      Row(
        children: [
          Expanded(
            child: OutlinedButton.icon(
              onPressed: busy ? null : _clearSearchIndexes,
              icon: const Icon(Icons.cleaning_services_outlined, size: 18),
              label: Text(displayText('清除索引', context)),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: FilledButton.tonalIcon(
              onPressed: busy ? null : _rebuildSearchIndexes,
              icon: const Icon(Icons.construction_outlined, size: 18),
              label: Text(displayText('重建索引', context)),
            ),
          ),
        ],
      ),
    ];
  }

  Future<void> _clearSearchIndexes() async {
    AppLog.op('index.clear');
    final removed = await scriptureIndexMaintenance.clearAllIndexes();
    if (!mounted) return;
    setState(() => _indexStatus = '已刪除 $removed 卷索引（經文未動），下次搜尋或重建時補回');
  }

  Future<void> _rebuildSearchIndexes() async {
    AppLog.op('index.rebuild');
    setState(() {
      _indexRebuilding = true;
      _indexStatus = '正在重建索引…';
    });
    final removed = await scriptureIndexMaintenance.clearAllIndexes();
    final head = '已清除 $removed 卷舊索引';
    final built = await scriptureIndexMaintenance.rebuildIndexes(
      onProgress: (done, total) {
        if (!mounted) return;
        setState(() => _indexStatus = '$head · 已重建 $done/$total 卷');
      },
      onPostingsProgress: (done, total) {
        if (!mounted) return;
        setState(() => _indexStatus = '$head · 正在建立段倒排 $done/$total 段');
      },
      shouldAbort: () => !mounted,
    );
    if (!mounted) return;
    await indexUpdateService.markCurrentVersion();
    if (!mounted) return;
    setState(() {
      _indexRebuilding = false;
      _indexStatus = '$head · 重建完成，共 $built 卷';
    });
  }

  List<Widget> _buildFodictDownloadSection(BuildContext context) {
    final manager = fodictDownloadManager;
    final tasks = manager.queue;
    final current = manager.currentTask;
    final children = <Widget>[
      Row(
        children: [
          const Icon(Icons.cloud_download_outlined, size: 18),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              displayText('詞典下載', context),
              style: const TextStyle(fontWeight: FontWeight.bold),
            ),
          ),
          if (manager.isDownloading)
            IconButton(
              tooltip: displayText('暫停下載', context),
              onPressed: manager.pauseDownload,
              icon: const Icon(Icons.pause_rounded),
            )
          else if (manager.canResume)
            IconButton(
              tooltip: displayText('繼續下載', context),
              onPressed: manager.resumeDownload,
              icon: const Icon(Icons.play_arrow_rounded),
            ),
          if (tasks.isNotEmpty)
            IconButton(
              tooltip: displayText('清除詞典下載任務', context),
              onPressed: manager.clearQueue,
              icon: const Icon(Icons.delete_sweep_outlined),
            ),
        ],
      ),
      Text(
        displayText('已安裝 ${manager.installedIds.length} 部下載詞典', context),
        style: Theme.of(context).textTheme.bodySmall,
      ),
    ];

    if (tasks.isEmpty) {
      children.add(const SizedBox(height: 8));
      children.add(
        Text(
          displayText(
            manager.status == FodictDownloadStatus.completed
                ? '詞典下載完成'
                : '目前沒有詞典下載任務',
            context,
          ),
          style: manager.status == FodictDownloadStatus.completed
              ? const TextStyle(color: Colors.green)
              : null,
        ),
      );
    } else {
      if (current != null) {
        children.add(const SizedBox(height: 8));
        children.add(
          Text(
            '${displayText('下載中', context)}：'
            '${displayText(current.name, context)}',
          ),
        );
        children.add(const SizedBox(height: 4));
        children.add(LinearProgressIndicator(value: manager.progress));
        children.add(const SizedBox(height: 4));
        children.add(
          Text(
            '${formatDownloadBytes(manager.receivedBytes)} / '
            '${formatDownloadBytes(manager.totalBytes)} · '
            '速度 ${formatDownloadSpeed(manager.downloadSpeedBytesPerSecond)}',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        );
      }
      children.add(const SizedBox(height: 8));
      children.add(
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 160),
          child: ListView.builder(
            shrinkWrap: true,
            itemCount: tasks.length,
            itemBuilder: (context, index) {
              final task = tasks[index];
              final isCurrent = current?.id == task.id;
              return ListTile(
                dense: true,
                title: Text(displayText(task.name, context)),
                subtitle: Text(
                  displayText(
                    isCurrent
                        ? '下載中 ${(manager.progress * 100).toStringAsFixed(0)}%'
                        : '等待下載',
                    context,
                  ),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                trailing: IconButton(
                  tooltip: displayText('移除此下載任務', context),
                  icon: const Icon(Icons.delete_outline),
                  onPressed: () => manager.removeTask(task.id),
                ),
              );
            },
          ),
        ),
      );
      if (manager.error != null) {
        children.add(const SizedBox(height: 8));
        children.add(
          Text(
            manager.error!,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
        );
      }
    }
    return children;
  }
}

String formatDownloadBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}
