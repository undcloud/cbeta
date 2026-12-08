import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart' hide Text;
import 'package:flutter/services.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import '../app_update/app_update.dart';
import '../common/app_log.dart';
import '../widgets/display_text.dart';

/// 設置頁「分享 App」：複製推薦文案、彈出下載二維碼、分享到微信等應用。
///
/// 二維碼是**靜態圖** `assets/download_qr.png`（只編碼 arm64 直鏈，
/// latest 別名固定不變可長期使用；生成見
/// `tool/image_tools/generate_download_qr.py`，中心大象圖標與 H 級纠错的
/// 安全幾何在那個腳本裡校準）。v7a 舊機連結放在文案與提示文字裡，
/// 一張碼只放一個 URL，模組才夠大。

/// 對外品牌名（分享安裝包的檔名、文案都用它）；launcher label 仍是 `Fodian`。
const appShareBrandName = '大象佛典';

/// 分享文案源字串（繁體）；顯示與複製時才經 `displayText` 轉換，
/// 避免「繁→簡→繁」對多義字（乾/幹→干 之类）產生二次轉換漂移。
const appShareTextSource =
    '推薦大象佛典閱讀 APP，可本地搜尋佛典、詞典，'
    '永久開源、免費、無廣告、不募捐、無商業、不申請隱私權限，基於 CBETA。\n'
    '請用瀏覽器打開連結或掃描二維碼。\n'
    '99%安卓手機：$latestApkDownloadUrl\n'
    '舊版安卓手機：$giteeLatestDownloadBase/app-armeabi-v7a-release.apk';

/// 複製／分享用文案：按當前簡繁設定轉換。
String appShareText() => displayText(appShareTextSource);

/// 設置列「分享 App」的點擊入口：先複製推薦文案（方便直接粘貼），
/// 再彈出二維碼 + 文案彈窗。不用 Snackbar 提示——設定面板是 modal
/// bottom sheet，SnackBar 會被蓋住。
Future<void> shareAppFromSettings(BuildContext context) async {
  // 剪貼簿寫入不 await：平台通道在測試環境不回覆，不該擋住彈窗。
  unawaited(_copyShareText());
  if (!context.mounted) return;
  await showAppShareDialog(context);
}

Future<void> _copyShareText() =>
    Clipboard.setData(ClipboardData(text: appShareText()));

/// 把二維碼圖片從 assets 解出寫到暫存目錄，供系統分享面板當附件。
/// 檔名保持 `.png` 副檔名：微信等接收端靠副檔名與 MIME 判斷圖片類型。
Future<String> _qrImagePath() async {
  final bytes = await rootBundle.load('assets/download_qr.png');
  final dir = await getTemporaryDirectory();
  final file = File('${dir.path}${Platform.pathSeparator}download_qr.png')
    ..writeAsBytesSync(bytes.buffer.asUint8List(), flush: true);
  // 除錯用：分享接收端報「獲取資源失敗」時，先確認這裡的路徑與位元組數。
  debugPrint(
    'SHARE_QR path=${file.path} bytes=${file.lengthSync()} '
    'exists=${file.existsSync()}',
  );
  AppLog.info('[share] qr path=${file.path} bytes=${file.lengthSync()}');
  return file.path;
}

/// 是否運行在應用分身（Android user != 0）。
///
/// 分身 App 的私有目錄在 `/data/user/<N>/`，主空間的微信/QQ 讀不到它的
/// FileProvider URI（Android 按 user 隔離，grantUriPermission 無法跨用戶），
/// 接收端會報「獲取資源失敗／圖片不存在」。用 App 專屬外部目錄的用戶號判斷。
Future<bool> _runningInClonedSpace() async {
  try {
    final dir = await getExternalStorageDirectory();
    if (dir == null) return false;
    final user = RegExp(
      r'^/storage/emulated/(\d+)',
    ).firstMatch(dir.path)?.group(1);
    return user != null && user != '0';
  } catch (_) {
    return false;
  }
}

/// 分享到其他應用。
///
/// 拆成兩個入口：`withImage` 決定帶不帶二維碼圖。
/// - 純文字（`withImage: false`）：走 `text/plain`，不碰檔案 URI，
///   **應用分身裡也能正常送達**；
/// - 文字 + 圖片（`withImage: true`）：接收端常只收圖、丟文字，且分身
///   （user≠0）的私有目錄 FileProvider URI 主空間微信/QQ 讀不到，會報
///   「獲取資源失敗／圖片不存在」，故先提示再拉面板。
///
/// 圖片兩個坑：MIME 要顯式給 image/png（否則按 `*/*` 當未知附件）；
/// 必須給 `fileNameOverrides`（Android 端不讀 XFile.name，拿不到檔名時
/// 微信匯入圖片會失敗）。
Future<void> _shareToApp(
  BuildContext context, {
  required bool withImage,
}) async {
  final messenger = ScaffoldMessenger.of(context);
  final box = context.findRenderObject() as RenderBox?;
  final origin = box == null ? null : box.localToGlobal(Offset.zero) & box.size;
  try {
    final params = withImage
        ? ShareParams(
            // 只發圖不發文字：text+file 同發時微信常只收圖丟字，
            // 文案已由「分享文字及連結」按鈕負責，職責分開。
            files: [XFile(await _qrImagePath(), mimeType: 'image/png')],
            fileNameOverrides: const ['download_qr.png'],
            sharePositionOrigin: origin,
          )
        : ShareParams(text: appShareText(), sharePositionOrigin: origin);
    if (withImage && await _runningInClonedSpace()) {
      messenger.showSnackBar(
        const SnackBar(
          content: Text(
            '應用分身內無法把圖片分享給主空間的微信/QQ（系統限制），'
            '可改用「分享文字及連結」',
          ),
          duration: Duration(seconds: 5),
        ),
      );
    }
    final result = await SharePlus.instance.share(params);
    if (result.status == ShareResultStatus.unavailable) {
      messenger.showSnackBar(
        const SnackBar(content: Text('此平台不支援分享，文案已複製，可直接粘貼')),
      );
    }
    debugPrint('SHARE_RESULT withImage=$withImage status=${result.status}');
    AppLog.info('[share] withImage=$withImage result=${result.status}');
  } catch (error) {
    debugPrint('SHARE_ERROR $error');
    AppLog.error('[share] failed', error);
    messenger.showSnackBar(SnackBar(content: Text('分享失敗：$error，文案已複製，可手動粘貼')));
  }
}

Future<void> showAppShareDialog(BuildContext context) {
  return showDialog<void>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text(displayText('分享 App', dialogContext)),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const _DownloadQrImage(),
              const SizedBox(height: 8),
              // 二維碼下方直接放分享文案：掃碼或長按複製都齊活。
              Align(
                alignment: Alignment.centerLeft,
                child: DisplaySelectableText(
                  appShareTextSource,
                  style: Theme.of(dialogContext).textTheme.bodySmall,
                ),
              ),
              // 微信不收 .apk 附件，先講清楚免得被當成 App 壞了。
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    displayText(
                      '提示：微信會攔截 .apk 附件，對方用微信時請改用'
                      '二維碼或下載連結；QQ、Telegram、郵件、網盤可直接收檔。',
                      dialogContext,
                    ),
                    style: Theme.of(dialogContext).textTheme.bodySmall
                        ?.copyWith(
                          color: Theme.of(
                            dialogContext,
                          ).colorScheme.onSurface.withValues(alpha: 0.65),
                        ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton.icon(
          onPressed: () =>
              unawaited(_shareToApp(dialogContext, withImage: false)),
          icon: const Icon(Icons.short_text_rounded, size: 18),
          label: Text(displayText('分享文字及連結', dialogContext)),
        ),
        TextButton.icon(
          onPressed: () =>
              unawaited(_shareToApp(dialogContext, withImage: true)),
          icon: const Icon(Icons.qr_code_2_rounded, size: 18),
          label: Text(displayText('分享二維碼', dialogContext)),
        ),
        const _ShareApkButton(),
        TextButton(
          onPressed: () => Navigator.of(dialogContext).pop(),
          child: Text(displayText('關閉', dialogContext)),
        ),
      ],
    ),
  );
}

/// 「分享安裝包」：把自身已安裝的 APK 直接分享出去（零下載、零網路）。
/// 用 StatefulWidget 是因為要先探測 APK 路徑與大小才能決定可用性，
/// 點擊期間還要顯示 loading（複製 50+ MB 需要一時）並防重複點擊。
class _ShareApkButton extends StatefulWidget {
  const _ShareApkButton();

  @override
  State<_ShareApkButton> createState() => _ShareApkButtonState();
}

class _ShareApkButtonState extends State<_ShareApkButton> {
  /// null = 尚未查完；false = 本平台拿不到安裝包。
  bool? _apkAvailable;
  int _apkBytes = 0;
  bool _sharingApk = false;

  @override
  void initState() {
    super.initState();
    unawaited(_probeApk());
  }

  Future<void> _probeApk() async {
    final path = await installedApkPath();
    if (!mounted) return;
    if (path == null || path.isEmpty) {
      setState(() => _apkAvailable = false);
      return;
    }
    final file = File(path);
    if (!file.existsSync()) {
      setState(() => _apkAvailable = false);
      return;
    }
    setState(() {
      _apkAvailable = true;
      _apkBytes = file.lengthSync();
    });
  }

  String get _apkLabel {
    if (_apkAvailable == null) return displayText('分享安裝包', context);
    if (_apkAvailable == false) return displayText('安裝包暫不可用', context);
    final mb = (_apkBytes / (1024 * 1024)).ceil();
    return displayText('分享安裝包（約 $mb MB）', context);
  }

  Future<void> _shareApk() async {
    if (_sharingApk) return;
    final messenger = ScaffoldMessenger.of(context);
    final box = context.findRenderObject() as RenderBox?;
    final origin = box == null
        ? null
        : box.localToGlobal(Offset.zero) & box.size;
    setState(() => _sharingApk = true);
    File? staged;
    try {
      final path = await _stageApkCopy();
      if (path == null) {
        if (mounted) setState(() => _apkAvailable = false);
        messenger.showSnackBar(
          const SnackBar(content: Text('找不到自身安裝包，請改用二維碼或下載連結。')),
        );
        return;
      }
      staged = File(path);
      if (await _runningInClonedSpace()) {
        messenger.showSnackBar(
          const SnackBar(
            content: Text(
              '應用分身內無法把檔案分享給主空間的微信/QQ（系統限制），'
              '可改用「分享文字及連結」',
            ),
            duration: Duration(seconds: 5),
          ),
        );
      }
      final result = await SharePlus.instance.share(
        ShareParams(
          files: [
            XFile(path, mimeType: 'application/vnd.android.package-archive'),
          ],
          // fileNameOverrides 只在 web 生效；Android 沿用來源檔名，
          // 而來源已是 _stageApkCopy() 產生的 大象佛典-v<version>.apk。
          fileNameOverrides: [path.split(Platform.pathSeparator).last],
          sharePositionOrigin: origin,
        ),
      );
      if (result.status == ShareResultStatus.unavailable) {
        messenger.showSnackBar(const SnackBar(content: Text('此平台不支援分享安裝包')));
      }
      debugPrint('SHARE_APK status=${result.status}');
      AppLog.info('[share] apk result=${result.status}');
    } catch (error) {
      debugPrint('SHARE_APK_ERROR $error');
      AppLog.error('[share] apk failed', error);
      messenger.showSnackBar(SnackBar(content: Text('分享安裝包失敗：$error')));
    } finally {
      // 分享面板已拿到自己的副本（share_plus 會再複製進它的 cache），
      // 這份帶名副本就可以刪，不留在暫存目錄佔空間。
      try {
        await staged?.delete();
      } catch (_) {
        // 刪除失敗不影響分享結果。
      }
      if (mounted) setState(() => _sharingApk = false);
    }
  }

  /// 把自身 base.apk 複製成帶版本號的檔名。share_plus Android 端會沿用
  /// **來源檔名**（`fileNameOverrides` 只在 web 生效），直接分享 sourceDir
  /// 對方只會看到 `base.apk`，所以先自己複製一份帶名字的。
  Future<String?> _stageApkCopy() async {
    final sourcePath = await installedApkPath();
    if (sourcePath == null || sourcePath.isEmpty) return null;
    final source = File(sourcePath);
    if (!source.existsSync()) return null;
    final version = (await PackageInfo.fromPlatform()).version;
    final dir = await getTemporaryDirectory();
    // 接收端看到的檔名＝品牌＋版本（Android 沿用來源檔名，故檔名在此決定）。
    final name = '$appShareBrandName-v$version.apk';
    final target = File('${dir.path}${Platform.pathSeparator}$name');
    // 異步複製跑在 Dart IO 執行緒，不卡 UI；55 MB 約幾百毫秒到兩秒。
    await source.copy(target.path);
    AppLog.info(
      '[share] apk staged=${target.path} '
      'bytes=${target.lengthSync()}',
    );
    return target.path;
  }

  @override
  Widget build(BuildContext context) => TextButton.icon(
    onPressed: _apkAvailable == false || _sharingApk
        ? null
        : () => unawaited(_shareApk()),
    icon: _sharingApk
        ? const SizedBox(
            width: 18,
            height: 18,
            child: CircularProgressIndicator(strokeWidth: 2),
          )
        : const Icon(Icons.android_rounded, size: 18),
    label: Text(_apkLabel),
  );
}

class _DownloadQrImage extends StatelessWidget {
  const _DownloadQrImage();

  @override
  Widget build(BuildContext context) {
    return Container(
      color: Colors.white,
      padding: const EdgeInsets.all(12),
      child: Image.asset(
        'assets/download_qr.png',
        width: 240,
        height: 240,
        // 新克隆沒跑 generate_download_qr.py 時缺檔：留白而不崩潰，
        // 下方文案仍有下載連結可用。
        errorBuilder: (context, _, _) =>
            const SizedBox(width: 240, height: 240),
      ),
    );
  }
}
