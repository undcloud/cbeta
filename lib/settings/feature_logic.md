# settings UI 模块说明

> 最后核对：`lib/settings/display_settings_ui.dart`（数据层在 `display_settings.dart`）。

## 职责

显示设定的界面层：底部弹层、开关/滑杆/选择 chip，以及两个入口按钮。

## 关键成员

- `showDisplaySettings(context)`：打开设定弹层（`DisplaySettingsPanel`），
  内含字号、經文字型（楷體/宋體/黑體/Siddam 开关联动）、背景颜色、
  簡繁顯示、夜間模式、自動更新等；「分享 App」与「關於」也从这里进入；
- `updateDisplaySetting(update)`：包一层 SharedPreferences 写失败 SnackBar；
- `ScriptDisplayScope`：`InheritedNotifier<ScriptureDisplaySettings>`，
  `dependOn(context)` 让自定义 `Text` 等组件订阅设定变化；
- `ScriptDisplayButton`：首页/阅读器工具栏的「繁/简」快速切换按钮；
- `SettingsButton`：首页设定按钮，透传 `availableUpdate` / `onUpdate` /
  `onCheckUpdate`；设置弹层底部的更新按钮常显（首页入口）——有新版为绿色并显示
  版本号，无新版为灰色「檢查更新」；点击灰色按钮会重新检查并弹窗提示
  「目前已是最新版本」或「检查更新失败」。自动提示被取消后，这里仍可手动检查/更新，
  手动更新成功一次会恢复启动自动提示；
- `AppVersionLabel`：弹层底部当前版本（`package_info_plus`）。
- 「分享 App」列（在「離線資料管理」与「關於我們」之间）：点击调
  `about/app_share.dart` 的 `shareAppFromSettings(context)`，复制推荐文案并弹出
  下载二维码弹窗（静态图 `assets/download_qr.png`，可再一键分享到微信等；
  另有「分享安裝包」按钮直接把自身 APK 分享给 QQ/TG 等，微信会拦 .apk）。

## 注意

- 设定值本体、SharedPreferences key 都在 `lib/settings/display_settings.dart`，
  本文件只做 UI；
- 字号与行高滑杆拖动时只更新本地预览，`onChangeEnd` 才调用 `update()`：每帧
  `update()` 会让首页与阅读器跟着重建并重排版整卷经文，连续拖动可把引擎侧
  排版缓存堆到 GB 级；
- 悉曇/蘭札字体的显示由字型 chip 控制，解析侧逻辑见 `lib/scripture/`。
