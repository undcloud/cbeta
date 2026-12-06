import 'dart:collection';
import 'dart:typed_data';

import 'package:flutter/material.dart' hide Text;

import '../reader/reader_layout.dart' show scriptureTextStyle;
import '../scripture/models.dart';
import '../settings/display_settings.dart';
import 'display_text.dart';

/// 經卷插圖（`<img class="graphic">`）的載入元件。
///
/// CBETA 的圖有兩種形態，缺一步就整張不見：
/// - 線上 `/stable/juans`：`src` 指向 `raw.githubusercontent.com/cbeta-git/
///   CBR2X-figures/...`。`Image.network` 在 Android 走 dart:io HttpClient，
///   **不走系統代理**，直連 GitHub raw 多數環境失敗；先試 jsDelivr 鏡像，
///   失敗再退回原址（鏡像與原址任一可達即可顯示）。
/// - 離線 ZIP：`src` 是 `data:image/...;base64,...` 內嵌圖。dart:io 的
///   HttpClient 不認得 `data` scheme，`Image.network` 必掛，必須解 base64
///   後走 `Image.memory`。
///
/// 兩種路徑都帶 `cacheWidth`（顯示寬 × dpr）讓引擎按目標寬度縮小解碼：
/// B0198 一類經卷整卷幾十張 673×896 掃描圖，全尺寸點陣單張 ~2.4MB，
/// 不縮小會把 `ImageCache` 撐爆（閱讀器 debug 的 `imgMB` 即盯這個）。
class ScriptureFigureImage extends StatefulWidget {
  const ScriptureFigureImage({
    super.key,
    required this.image,
    required this.width,
  });

  final ScriptureImage image;
  final double width;

  /// 把 CBETA 放在 GitHub raw 的圖檔位址改寫成 jsDelivr 鏡像，並保留原址
  /// 作為退回選項。非 GitHub raw 的 URL 原樣回傳（單元素清單）。
  static List<String> candidatesFor(String source) {
    final uri = Uri.tryParse(source);
    if (uri == null || !uri.hasScheme || uri.scheme == 'data') {
      return const [];
    }
    if (uri.host.toLowerCase() == 'raw.githubusercontent.com') {
      final segments = uri.pathSegments;
      if (segments.length >= 4) {
        final owner = segments[0];
        final repo = segments[1];
        final ref = segments[2];
        final path = segments.sublist(3).join('/');
        return ['https://cdn.jsdelivr.net/gh/$owner/$repo@$ref/$path', source];
      }
    }
    return [source];
  }

  // data URI 解出來的位元組按來源字串做 LRU：`MemoryImage` 以位元組清單
  // 實例作快取鍵，同一份 Uint8List 才能在捲動往返時命中 Flutter 的
  // ImageCache，不必反覆 base64 解碼。上限 24MB（約 200 張掃描圖）。
  static final LinkedHashMap<String, Uint8List> _dataUriBytes =
      LinkedHashMap<String, Uint8List>();
  static int _dataUriBytesTotal = 0;
  static const int _maxDataUriBytes = 24 * 1024 * 1024;

  static Uint8List? decodeDataUri(String source) {
    final cached = _dataUriBytes.remove(source);
    if (cached != null) {
      _dataUriBytes[source] = cached;
      return cached;
    }
    final data = Uri.tryParse(source)?.data;
    if (data == null) return null;
    final Uint8List bytes;
    try {
      bytes = data.contentAsBytes();
    } catch (_) {
      // 折行已於解析階段清掉；仍解不動的視為壞資料。
      return null;
    }
    if (bytes.isEmpty) return null;
    _dataUriBytes[source] = bytes;
    _dataUriBytesTotal += bytes.length;
    while (_dataUriBytesTotal > _maxDataUriBytes && _dataUriBytes.length > 1) {
      final oldest = _dataUriBytes.entries.first;
      _dataUriBytes.remove(oldest.key);
      _dataUriBytesTotal -= oldest.value.length;
    }
    return bytes;
  }

  /// 測試用：清掉 data URI 位元組快取。
  @visibleForTesting
  static void clearDataUriCacheForTest() {
    _dataUriBytes.clear();
    _dataUriBytesTotal = 0;
  }

  @override
  State<ScriptureFigureImage> createState() => _ScriptureFigureImageState();
}

class _ScriptureFigureImageState extends State<ScriptureFigureImage> {
  List<String> _candidates = const [];
  int _attempt = 0;
  bool _retryScheduled = false;

  @override
  void initState() {
    super.initState();
    _resetSource();
  }

  @override
  void didUpdateWidget(ScriptureFigureImage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.image.source != widget.image.source) _resetSource();
  }

  void _resetSource() {
    _candidates = ScriptureFigureImage.candidatesFor(widget.image.source);
    _attempt = 0;
    _retryScheduled = false;
  }

  Widget _failure(ScriptureDisplaySettings settings, String alt) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 12),
    child: Text(
      '圖片載入失敗${alt.isEmpty ? '' : '：$alt'}',
      style: scriptureTextStyle(settings),
      textAlign: TextAlign.center,
    ),
  );

  Widget _pending({bool indeterminate = true, double? fraction}) => SizedBox(
    height: 180,
    child: Center(
      child: CircularProgressIndicator(value: indeterminate ? null : fraction),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final settings = scriptureDisplaySettings;
    final alt = widget.image.alt;
    final label = alt.isEmpty ? null : alt;
    final cacheWidth = (widget.width * MediaQuery.devicePixelRatioOf(context))
        .round()
        .clamp(1, 4096);
    final source = widget.image.source;
    if (source.startsWith('data:')) {
      final bytes = ScriptureFigureImage.decodeDataUri(source);
      if (bytes == null) return _failure(settings, alt);
      return Image.memory(
        bytes,
        width: widget.width,
        fit: BoxFit.contain,
        cacheWidth: cacheWidth,
        semanticLabel: label,
        errorBuilder: (context, error, stackTrace) => _failure(settings, alt),
      );
    }
    if (_candidates.isEmpty) return _failure(settings, alt);
    return Image.network(
      _candidates[_attempt],
      width: widget.width,
      fit: BoxFit.contain,
      cacheWidth: cacheWidth,
      semanticLabel: label,
      loadingBuilder: (context, child, progress) => progress == null
          ? child
          : _pending(
              indeterminate: progress.expectedTotalBytes == null,
              fraction: progress.expectedTotalBytes == null
                  ? null
                  : progress.cumulativeBytesLoaded /
                        progress.expectedTotalBytes!,
            ),
      errorBuilder: (context, error, stackTrace) {
        if (_attempt + 1 < _candidates.length) {
          // 鏡像失敗：換下一候選位址重試，期間維持載入動畫。
          if (!_retryScheduled) {
            _retryScheduled = true;
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted) return;
              setState(() {
                _attempt += 1;
                _retryScheduled = false;
              });
            });
          }
          return _pending();
        }
        return _failure(settings, alt);
      },
    );
  }
}
