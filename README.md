# 学佛 - CBETA 佛典阅读

基于 CBETA API 开发的免费开源佛典阅读与检索 Android 应用。经卷与 41 部佛学字典可下载到本地，离线单机运行；无需注册，不搜集任何隐私信息。

## 功能

- 全文搜索：支持 CBETA 全文检索，简体输入自动转繁体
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

CBETA 的悉曇（梵書）与兰札字符并非独立 Unicode 编码，而是「形似汉字码位 +
专用字体替换字形」的方案；App 随包内置 CBETA 官方提供的三种字体（悉曇、兰札、
补充字体），因此能显示《梵語千字文》等经典的悉曇／兰札字符与生僻汉字。

## 已知限制

- **网速**：全文搜索、经文与字典下载都走 CBETA 官方 API，为不打压公共服务，
  App 端做了限流（同一时间仅一个请求、每秒最多 4 次、每分钟最多 30 次）；
  实际快慢取决于网络与 CBETA 服务器负载。全量经文（约 4,900 部）建议用
  「一键下载全部」镜像，通常远快于逐部 CBETA 下载。
- **标记不完整**：离线下载用的是 CBETA 的下载档，其标注比线上网页**粗**：
  - 只有**段落级**行锚点，没有线上那样逐行的锚点——按精确行号跳转时会退到
    最近的一个段落锚点；
  - **星号校勘 `[＊]`** 在离线档里被 CBETA 管线整段移除，因此离线阅读／离线
    搜索看不到 `[＊]`（这是数据源差异，不是解析漏字）；
  - 图（`【圖：…】`）与表格在离线档里也不含线上网页的细粒度标记。
- **离线与线上结果数略有差异**：本地全文索引会删除空白与固定标点、拼接跨行
  文字，统计口径与线上不完全相同（详见 `lib/search/count_alignment.md`）。
- **特殊字符搜索**：个别以 fallback 码位显示的生僻字（如𡨋），全文搜索可能
  搜不到（显示正常，但检索命中不稳定）。
- **图片需联网**：经文里的插图指向 CBETA 站点，离线阅读时不显示。
- **偈颂字体**：以表格格子呈现的偈颂走独立渲染路径，暂不套用悉曇／兰札专用
  字体；复制悉曇字得到的是其 fallback 汉字码位（与 CBETA 网页版一致）。
- 平台：以 Android 为主（仓库另含可构建的 web／linux 工程，但正式版只发布
  Android APK）；iOS 未提供。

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
