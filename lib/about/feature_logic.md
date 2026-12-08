# about 模块说明

> 最后核对：`lib/about/about_dialog.dart`、`app_share.dart`。

## 职责

- 「關於」对话框。入口：`showAbout(context)`（首页设定选单调用）。
- 「分享 App」：入口 `shareAppFromSettings(context)`（设定面板「分享 App」列）。

## about_dialog.dart 内容结构

- `AboutSection`：分区标题 + 内容；
- 分区依次为「專案介紹／功能特色／已知限制／隱私與授權／下載與聯絡」；
  「已知限制」与 README 同步（API 限速、离线档标记较粗、计数口径差异、
  生僻字检索、偈颂字体），改任一侧记得另一侧跟上；
  （離線插圖已可顯示——CBETA 下載檔內嵌 base64，不再列為限制）
- 三段介绍文字（App 简介、CBETA 来源、更新说明），可一键复制全文
  （`_aboutIntroductionText` 拼接）；
- `AboutLink`：外部链接（Gitee 仓库、CBETA 官网），走 `url_launcher`；
- `AboutLabelText`：开发者 / 微信聯絡等键值行。

## app_share.dart

- `appShareTextSource` / `appShareText()`：分享文案（推荐语 + arm64/v7a 两条
  latest 直链，常量取自 `app_update.dart`）。源字串固定繁体，显示/复制时才经
  `displayText` 转换——弹窗正文用 `DisplaySelectableText(appShareTextSource)`
  直接吃源字串，避免繁→简→繁二次转换对多义字漂移；
- `shareAppFromSettings(context)`：设定列入口——`Clipboard.setData` **不 await**
  （测试 binding 下平台通道不回复，await 会挂死后续弹窗），随后直接
  `showAppShareDialog`；提示语写进弹窗正文而非 SnackBar（设定面板是 modal
  bottom sheet，SnackBar 会被盖住）；
- `showAppShareDialog`：二維碼是**靜態圖** `assets/download_qr.png`
  （`Image.asset`，缺檔 errorBuilder 留白不崩潰），只编码 arm64 直链——
  latest 别名固定不变可长期使用，不引 qr_flutter 运行时生成；真图由
  `tool/image_tools/generate_download_qr.py` 生成（H 级纠错 + 中心大象，
  几何安全上限在校准过），与 docs/发行页同一张。二维码图下方直接展示完整
  分享文案（`DisplaySelectableText`，可长按复制）。
  弹窗三个按钮均为 `TextButton`（不做强弱对比）：
  - 「分享文字及連結」：`_shareToApp(withImage: false)`，纯 `text/plain`，
    不碰文件 URI，**分身里也能正常送达**；
  - 「分享二維碼」：`_shareToApp(withImage: true)`，只發圖片不帶 text
    （text+file 同發時微信常只收圖丟字，文案歸文字按鈕），
    XFile 附件 + `fileNameOverrides: ['download_qr.png']`（Android 端不读
    XFile.name；MIME 显式 image/png），图片先用 `rootBundle`
    解到 `getTemporaryDirectory()`。
  - 「分享安裝包」（`_ShareApkButton`，StatefulWidget）：把**自身已安裝的 APK**
    直接分享出去（零下載、零網路，版本＝當前執行版本）。
    - 路徑取自原生通道 `app_update.dart` 的 `installedApkPath()`（→ MainActivity
      新增 `installedApkPath` 方法，回 `applicationInfo.sourceDir`，即
      `/data/app/…/base.apk`，world-readable）。`package_info_plus` 不公開此路徑，
      只能走自有通道；非 Android／通道缺失回 null → 按鈕 disable「安裝包暫不可用」。
    - **必須先複製帶名副本** `_stageApkCopy()`：share_plus Android 端沿用**來源檔名**
      （`fileNameOverrides` 僅 web 生效），直接分享 sourceDir 對方只看到 `base.apk`。
      複製到 `getTemporaryDirectory()`/`大象佛典-v<version>.apk`
      （檔名由 `appShareBrandName` 常量決定；`source.copy` 非同步、
      不卡 UI），分享後 `finally` 刪除這份副本（share_plus 自己會再複製進它的 cache）。
      **峰值暫存＝2×APK（約 110 MB）**：帶名副本在 cache 根、share_plus 副本在
      `cache/share_plus/`（後者會在下一次分享時 `clearShareCacheFolder()` 清掉，
      系統也可能隨時回收 cache）。
    - initState 探測路徑與大小，按鈕標籤顯示「分享安裝包（約 N MB）」；點擊期間
      loading + 防重複按（複製 50+ MB 需一時）。
    - 分身（`_runningInClonedSpace()`）同樣先提示——副本仍在 `/data/user/<N>/`，
      跨 user 的微信/QQ 讀不到。
    - **微信攔截 .apk 附件**（非 App 問題），彈窗正文底部寫明低對比提示：
      對方用微信改用二維碼/連結，QQ/TG/郵件/網盤可直接收檔。
  打开弹窗时已顺手复制过一次文案，失败提示统一写「文案已複製，可手動粘貼」。
- **应用分身（Android user≠0）里图片必然分享失败**：`_runningInClonedSpace()`
  用 `getExternalStorageDirectory()` 路径里的 emulated/<user> 判断——分身私有
  目录 `/data/user/<N>/` 的 FileProvider URI 主空间微信/QQ 读不到（按 user
  隔离，grantUriPermission 跨不了用户），而 share_plus 仍回 `success`（只代表
  面板被拉起，不代表送达）。命中时先弹提示条说明限制，仍照常拉起面板（文字链接
  接收端可用，分身内自装的微信/QQ 能收到图）。
- 原生通道：`installedApkPath` 加在 `MainActivity.kt` 的 `xuefo/app_updater`
  通道（與 `supportedAbis` 同側）；封裝在 `app_update.dart`，PlatformException /
  MissingPluginException 一律回 null，不拋。
- **來源 `base.apk` 只讀、絕不刪除**：`/data/app/…` 屬系統所有（app 對該目錄無
  寫入權限，物理上也刪不掉），程式只做 `source.copy(target)`；`finally` 刪的是
  我方那一份帶名副本（`staged`），不是來源。來源的生命週期由系統管：
  解除安裝或升級換檔時才由 PackageManager 移除。

## 注意

- 所有文案经 `displayText` 跟随简繁设定；新增文案请沿用本模块的
  `Text`（`widgets/display_text.dart`），不要直接用 material 的 `Text`。
