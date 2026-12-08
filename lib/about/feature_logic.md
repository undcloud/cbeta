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
  打开弹窗时已顺手复制过一次文案，失败提示统一写「文案已複製，可手動粘貼」。
- **应用分身（Android user≠0）里图片必然分享失败**：`_runningInClonedSpace()`
  用 `getExternalStorageDirectory()` 路径里的 emulated/<user> 判断——分身私有
  目录 `/data/user/<N>/` 的 FileProvider URI 主空间微信/QQ 读不到（按 user
  隔离，grantUriPermission 跨不了用户），而 share_plus 仍回 `success`（只代表
  面板被拉起，不代表送达）。命中时先弹提示条说明限制，仍照常拉起面板（文字链接
  接收端可用，分身内自装的微信/QQ 能收到图）。

## 注意

- 所有文案经 `displayText` 跟随简繁设定；新增文案请沿用本模块的
  `Text`（`widgets/display_text.dart`），不要直接用 material 的 `Text`。
