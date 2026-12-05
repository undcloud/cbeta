# 学佛 - CBETA 佛典阅读

基于 CBETA API 开发的免费开源佛典阅读与检索 Android 应用。经卷与 41 部佛学字典可下载到本地，离线单机运行；无需注册，不搜集任何隐私信息。

## 功能

- 全文搜索与 AI 语义搜索：支持 CBETA 全文检索，简体输入自动转繁体
- 经目浏览：部类、册别、作译者、年代、经目查询多种浏览方式
- Goto 查询：支持 CBETA 行号和引文格式直接定位
- 离线使用：经卷与 41 部佛学字典一键下载到本地，断网单机可用
- 阅读体验：书签、上次阅读位置、字体、行高、背景、简繁切换
- 特殊文字：内置 CBETA 悉曇、兰札与补充字体，可显示《梵語千字文》等经典中的悉曇／兰札字符与生僻汉字

## 下载

**arm64-v8a（多数 Android 手机）**  
https://gitee.com/undclouds/cbeta/releases/download/latest/app-arm64-v8a-release.apk

所有版本：https://gitee.com/undclouds/cbeta/releases

## 隐私

无需注册、无广告、不搜集任何个人信息。网络请求仅用于搜索、经文更新与字典下载；已下载内容断网后完全可用。

## 数据来源

经文与检索数据来自中华电子佛典协会（CBETA）  
数据服务：https://cbdata.dila.edu.tw

## 字体

CBETA 的悉曇（梵書）与兰札字符并非独立 Unicode 编码，而是「形似汉字码位 + 专用字体替换字形」的方案。App 随包内置三种 CBETA 字体：

- Siddam.ttf（悉曇体，约 3.9MB）
- Ranjana.ttf（兰札体，约 0.4MB）
- CBETASupplement.ttf（补充字体，约 10MB，兼作生僻汉字兜底）

以上字体由 CBETA 官方提供下载（CBETA 经文里的异体字/生僻字、悉曇/兰札字）：
https://cbeta.org/downloads

已知限制：

- 偈颂（经文中以表格格子里呈现的 verse 块）走独立渲染路径，若悉曇／兰札字符出现在偈颂格子内，暂不换用专用字体，只显示 fallback 汉字；
- 复制/引用悉曇字时，剪贴板中的是其 fallback 汉字码位（与 CBETA 网页版行为一致），粘贴到未安装悉曇字体的环境中会显示为汉字；
- 简繁切换会对显示文字做逐码转换，极少数悉曇 fallback 字符若存在简繁对应关系，切到简体时可能脱离悉曇字体的码位而显示为汉字。

## 开发信息

- 开发者：undcloud
- 开源项目：https://gitee.com/undclouds/cbeta
- 微信联系：undcloud

品牌图标（大象 logo）不随仓库分发。新克隆后先运行：

```bash
python3 tool/image_tools/generate_placeholder_icons.py
```

生成占位图标（白底灰块）后即可正常 `flutter build` / `flutter test`。
发布前用本地源图运行 `tool/image_tools/generate_app_icons.py` 覆盖为品牌图标，
并用 `generate_placeholder_icons.py --check` 确认没有占位图残留；
下载二维码用 `generate_download_qr.py` 生成。

## 授权

本项目采用 GNU General Public License v3.0（GPL-3.0）

Copyright (C) 2026 undcloud

**品牌图形素材不在 GPL 授权范围内**，保留所有权利，未经书面许可不得复制、
分发或另作他用，包括：大象 App 图标及其全部衍生（`assets/app_icon.png`、
`android/.../mipmap-*/ic_launcher*.png`、`web/` 下的图标）与生成的下载二维码
（`docs/download_qr.*`）。仓库仅保留生成脚本
（`tool/image_tools/generate_app_icons.py`、`generate_download_qr.py`、
`generate_placeholder_icons.py`），源图、品牌图标成品与二维码成品不随仓库分发；
仓库内可构建性由占位图标脚本保证。

第三方数据（CBETA 经文、字体等）遵循各自原有的授权条款。
