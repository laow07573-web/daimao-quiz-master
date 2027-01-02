<div align="center">

<img src="docs/assets/mark.svg" width="76" alt="猫卷 MaoJuan">

# 猫卷 · MaoJuan

**本地优先的开源 AI 备考刷题工具**

题库自己建 · 数据自己管 · 多模态 AI 讲透 · FSRS-5 记住

[![平台](https://img.shields.io/badge/平台-Android%20%7C%20Windows-2563EB?style=flat-square)](#下载安装)
[![版本](https://img.shields.io/github/v/release/laow07573-web/daimao-quiz-master?style=flat-square&label=版本&color=2F7D5B)](https://github.com/laow07573-web/daimao-quiz-master/releases/latest)
[![许可](https://img.shields.io/badge/许可-AGPL--3.0-2DA8A6?style=flat-square)](LICENSE)
[![CI](https://github.com/laow07573-web/daimao-quiz-master/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/laow07573-web/daimao-quiz-master/actions/workflows/ci.yml)

[官方网站（国内推荐）](https://maojuan.pages.dev/) ·
[GitHub Pages 镜像](https://laow07573-web.github.io/daimao-quiz-master/) ·
[Releases 下载](https://github.com/laow07573-web/daimao-quiz-master/releases/latest) ·
[更新日志](CHANGELOG.md) ·
[快速上手](#快速上手)

<br>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/workbench-dark.webp">
  <img src="docs/screenshots/workbench-light.webp" width="760" alt="猫卷桌面与平板双栏工作台（随系统自动切换明暗主题）">
</picture>

<sub>桌面 / 平板自适应工作台 · 瑞士精密（浅色）与精密仪表（深色）随 GitHub 主题自动切换</sub>

</div>

---

## 为什么做猫卷？

受够了市面上按科目收费、题库封闭、广告弹窗、把笔记和错题锁在云端账号里的刷题软件？

**猫卷把学习资产的所有权还给备考的人。**

- **题库自己建** —— 支持 Word / PDF（含插图与扫描件离线 OCR）、Excel / CSV / Word 离线官方模板与猫卷 JSON，把你手头的讲义和真题直接变成可刷题库。
- **数据自己管** —— 题库、错题、笔记、手写批注与复习进度全部保存在本地 SQLite，离线完整可用，随时加密备份或局域网免云端同步。
- **AI 讲透、零抽成** —— 采用 BYOK（自带 API Key）模式直连模型服务商，不经过任何中转抽成，支持本地 Ollama 与独立视觉模型多模态判分。
- **算法记住** —— 内置 **FSRS-5** 间隔重复算法与「近 24 小时错题速刷」，按遗忘曲线科学安排考前复盘。

> **无账号 · 无广告 · 无会员 · 完全免费开源**

---

## 界面预览

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/phone-home-dark.webp">
    <img src="docs/screenshots/phone-home-light.webp" width="185" alt="首页书架与本周节奏">
  </picture>
  &nbsp;
  <img src="docs/screenshots/quiz-answer.webp" width="185" alt="答题界面与解析反馈">
  &nbsp;
  <img src="docs/screenshots/errorbook.webp" width="185" alt="错题本与薄弱知识点诊断">
  &nbsp;
  <img src="docs/screenshots/stats.webp" width="185" alt="统计概览与年度热力图">
</div>

<p align="center"><sub>首页书架 · 答题与解析 · 错题本 · 年度统计热力图</sub></p>

<details>
<summary>查看浅色 / 深色双端主题对照</summary>
<br>
<div align="center">
  <img src="docs/screenshots/phone-home-light.webp" width="190" alt="移动端浅色·瑞士精密">
  &nbsp;&nbsp;
  <img src="docs/screenshots/phone-home-dark.webp" width="190" alt="移动端深色·精密仪表">
</div>
<p align="center"><sub>内置 3×3 视觉系统：瑞士精密 / 温暖纸品 / 精密仪表 × 朱砂纸白 / 松烟蓝墨 / 宣纸纯白，均含浅色、深色与跟随系统</sub></p>
</details>

---

## 核心功能

### 1. 全能建库与零额度离线导入

- **DOCX / PDF 智能建库**：长文档智能切块并发解析；PDF 本地抽取文字与插图并按版面归题，专项修复高数/线代 PDF 特殊数学字体与 PUA 乱码。
- **扫描件 OCR 与框选校对**：无文字层扫描版 PDF 默认走**端上离线 OCR**（ML Kit 中文，不耗 API 额度），也可选用 DeepSeek 在线 OCR；支持可拖拽缩放吸附的框选校对视图，导入前逐题微调。
- **离线官方模板（零 API 消耗）**：内置含 **14 道示例题**的 Excel / CSV / Word 官方模板，覆盖全部 10 种原生题型、LaTeX 二维矩阵多步计算、填空括号别名与阿拉伯语 RTL 示例，支持 Word 多行段落续写。
- **19 题全题型试验库 & 猫卷 JSON 互通**：一键导入 4 章节 19 题「示例题库·全题型试验场」离线体验全部能力；支持猫卷 JSON 完整迁移题库、配图与图片遮挡框。

### 2. 10 大原生题型与理工 / 小语种专项

| 维度 | 能力说明 |
| --- | --- |
| **10 大原生题型** | 单选（含 B 型配伍共用选项）、多选、判断、填空（支持括号别名判分）、挖空（Cloze 闪卡）、图片遮挡（支持就地画框）、复合材料 / 病例串题、计算题、名词解释、简答 / 问答（0ms 采分点拆解与切题状态保留） |
| **四种刷题模式** | 定向爆破（题型多选 + 原序 / 智能排序）、循序渐进（全景进度图 + 断点续刷）、背题模式、练习模式（自由 / 限时 + 答题卡） |
| **高数 / 线代专项** | 内置 3 页滑动可读数学公式键盘与实时真堆叠预览，离线支持分式 / 百分数 / 科学计数法 / 单位 / 定积分 / 代数等价判分；复杂矩阵与多步推导自动切入主观采分核对、多模态判分与无痕「跳过本题」 |
| **RTL 自动排版** | 自动识别阿拉伯语、希伯来语、波斯语等从右向左语言并切换排版方向，修正混排数字与时间（如 `21:00`）语序 |

### 3. 多模态作答判分、独立视觉模型与权威解析

- **单一智能「解析」按钮**：本地解析与 AI 解析合二为一——优先展示题库自带解析（零额度），无本地解析时调用 AI 逐题讲解并支持流式输出与全屏连续追问。
- **高等教育权威教辅体例**：内置重构版默认提示词，按「数学推导 / 主观论述 / 客观选择」切换自然结构并完整纳入共用材料 `material`；支持 5 个占位符（`{{title}}` / `{{options}}` / `{{answer}}` / `{{subject}}` / `{{material}}`）自定义与一键恢复默认。
- **多模态手写 / 拍照判分**：手写草稿按笔迹包围盒自动裁切并反相为白底高对比图；Android 支持调用系统相机拍纸质草稿，双端支持相册 / 本地选图；可切换「即时判分」或「结算统一判分」（支持 4 档幂等改判与未判分退出保护）。
- **独立视觉模型双阶段解耦**：内置 7 组视觉模型预设（Qwen-VL / GLM-4V / Gemini / gpt-4o-mini / 本地 Ollama `qwen2.5vl` 等）+ 10 组主模型预设，支持「视觉纯转写 LaTeX → 主模型步骤判分」，兼容任意 OpenAI 格式接口。

### 4. FSRS-5 复习、Markdown 笔记与 Obsidian 导出

- **FSRS-5 遗忘曲线 + 近 24h 速刷**：精准计算每道错题的下次复习时间并区分「已逾期 / 今日到期」；另设**不受 FSRS 排期限制**的「近 24 小时错题速刷」，考前一键回炉，支持导出 Word 打印稿（题下答案 / 末页答案）与 JSON。
- **Markdown 侧滑笔记**：答题页侧滑打开（桌面按 `N` 键），支持标题、加粗、`==高亮==`、5 色文字、行内 `$公式$`、1~5 星评级与完整原题快照（原题删除后自动标注「原题已归档」），默认预附本作答图与识别摘要。
- **一键导出 Obsidian 仓库**：导出标准 Obsidian Vault（总览索引、重点页、双向链接与 YAML Frontmatter），自动打包 `attachments/` 图片并重写相对路径。
- **数据可视化**：年度 53 周 GitHub 风格坚持热力图、近一年双轴趋势图（题量柱状 + 正确率曲线）、题库 / 知识点薄弱诊断与历史会话改判。

### 5. 手写批注与免云端局域网同步

- **跨设备手写批注**：细笔 / 普通笔 / 荧光笔 + 30 步撤销重做，笔迹按题持久化且多端互不覆盖；Windows 版原生接入 **Wintab**（`wintab32.dll`），安装 Wacom / Huion / XP-Pen 驱动即可获得真实笔压粗细。
- **局域网双向同步**：同 Wi-Fi 下自动发现设备（自动过滤 WSL / VMware / VPN / APIPA 虚拟网卡），支持手动 `IP:端口` 直连、设备长码 / 8 位临时码 / 扫码配对、「只同步题库」分享与同名题库指纹比对（增添 / 覆盖）。
- **标准排障错误码**：内置 `SYNC-E01` ~ `SYNC-E13` 标准错误码，直观定位未配对、超时、防火墙拦截与校验失败。

### 6. 三端原生体验、丝滑动效与新手导览

- **三端自适应与 Windows 原生打磨**：手机底部导航、平板 / 桌面自动切换双栏工作台；Windows 支持 DWM 深浅色标题栏实时同步、居中启动、鼠标侧键返回、桌面右键菜单与全局快捷键（`Ctrl+1~4` / `Ctrl+K` / `Ctrl+,` / `N` / `Esc`）。
- **Mao Motion 4.2 零卡顿动效**：Android 高刷锁定（120Hz）、Tab 懒挂载与独立合成层、公式渲染 LRU 缓存与精简重绘，同时尊重系统「减弱动态效果」。
- **8 模块新手导览 & 习惯工具**：提供交互式 8 模块导览中心、本地时区每日提醒与寒暑假暂缓模式（假期不中断连续打卡）。

---

## 下载安装

推荐优先通过官网获取最新版本（提供国内高速下载通道与在线试刷），或直接前往 [GitHub Releases](https://github.com/laow07573-web/daimao-quiz-master/releases/latest)：

- **官方网站（Cloudflare Pages）**：https://maojuan.pages.dev/
- **官方镜像（GitHub Pages）**：https://laow07573-web.github.io/daimao-quiz-master/
- **GitHub Releases 官方源**：https://github.com/laow07573-web/daimao-quiz-master/releases/latest

| 平台 | 文件名模式 | 说明 | 当前参考体积 |
| --- | --- | --- | --- |
| **Android（推荐）** | `MaoJuan-v<版本>-android-arm64.apk` | 2017 年后绝大多数手机（ARM64） | 约 34.0 MiB |
| **Android（通用）** | `MaoJuan-v<版本>-android-universal.apk` | 含全架构，不确定机型时选择 | 约 49.4 MiB |
| **Windows 安装版** | `MaoJuan-v<版本>-windows-setup.exe` | Windows 10 / 11 64 位安装向导 | 约 23.7 MiB |
| **Windows 便携版** | `MaoJuan-v<版本>-windows-portable.zip` | 绿色免安装，解压即用 | 约 27.9 MiB |

> 每个 Release 均附带 `SHA256SUMS.txt` 校验清单，请务必仅从上述官方渠道下载。

<details>
<summary>首次安装系统提示说明（SmartScreen / 未知来源）与 SHA-256 校验方法</summary>

#### 为什么会出现系统提示？
安装包目前未购买商业代码签名证书，首次安装时系统会给出未签名提示，按以下方式确认即可：
- **Windows**：SmartScreen 提示「Windows 已保护你的电脑」→ 点击「**更多信息**」→「**仍要运行**」。
- **Android**：系统提示「未知来源 / 禁止安装未知应用」→ 为当前浏览器或文件管理器开启「允许安装未知应用」。

#### 核对 SHA-256 完整性
在 Windows PowerShell 中计算已下载文件的哈希（将文件名替换为实际版本）：

```powershell
Get-FileHash .\MaoJuan-v2.0.3-windows-setup.exe -Algorithm SHA256
```

将输出的 `Hash` 与同版本 `SHA256SUMS.txt` 中对应行逐字核对，一致即确认文件完整未被篡改。Android 端可使用任意本地哈希校验工具比对 `-android-arm64.apk` 对应行。

</details>

---

## 快速上手

1. **零门槛体验**：安装打开后，按需浏览内置「8 模块新手导览」，或直接在「导入题库」中点「一键导入示例题库」（19 题全题型试验场，无需联网、无需 API Key）。
2. **导入你的题库**：
   - **纯离线（无需 Key）**：使用内置的 Excel / CSV / Word 官方模板整理导入，或直接导入猫卷导出的 `.json` 题库。
   - **AI 智能解析（需 Key）**：拖入 `.docx` 或 `.pdf` 讲义 / 真题，自动切题并保留插图（扫描件自动离线 OCR）。
3. **开始刷题与复盘**：勾选书架题库 →「定向爆破」或「循序渐进」开始刷题；答完点「解析」优先查看本地解析、无则调 AI 讲解，侧滑随时记 Markdown 笔记。
4. **遗忘曲线复习与多端同步**：错题自动进入错题本并由 FSRS-5 排期，考前可用「近 24 小时错题速刷」集中回炉；同一 Wi-Fi 下扫码即可与电脑/平板免云端同步。

### 哪些功能需要 API Key？

基础刷题、离线模板导入、JSON 互通、公式等价判分、FSRS 复习、手写批注、Markdown 笔记与 Obsidian 导出、局域网同步**全部完全离线免费**。仅以下四类 AI 能力需要填入你自己的 Key（设置 → AI 配置，支持 DeepSeek / 通义 / 智谱 / Kimi / OpenAI / OpenRouter / 本地 Ollama）：

1. **DOCX / PDF AI 智能解析建库**（扫描件文字识别本身走本地离线 OCR，不耗额度）
2. **多模态手写 / 拍照草稿判分**（可单独配置独立视觉模型或本地 `qwen2.5vl`）
3. **AI 逐题解析与全屏追问**（题目自带本地解析时不消耗额度）
4. **错题本「生成建议」**（AI 深度薄弱诊断；本地统计与排行无需 Key）

---

## 数据安全与工程品质

| 维度 | 实现细节 |
| --- | --- |
| **本地数据存储** | 全量数据存放在本机 SQLite（schema v13，外键级联 + 索引优化 + 事务一致性），无账号、无遥测、无云端上传 |
| **密钥与备份加密** | API Key（含独立视觉模型 Key）均经 AES-256-GCM 加密，Android 优先接入系统 Keystore；默认备份自动剥离全部 Key，勾选含 Key 导出时强制使用口令整包加密 |
| **防篡改与混淆** | 正式包开启代码混淆与发布签名校验，阻止二次打包篡改 |
| **自动化验证** | **1132 项自动化测试**覆盖判题引擎、选项乱序映射、应用内更新校验、多行 LaTeX / 公式渲染与 JSON 转义修复、多模态双阶段管线、DOCX/OMML 图文与 PDF 栅格图区检测、多通道在线解析、RTL 排版、14 题模板往返、Markdown / Obsidian 导出、FSRS、局域网同步与零卡顿动效回归，每次推送由 [GitHub Actions](https://github.com/laow07573-web/daimao-quiz-master/actions) 自动执行 |

**技术栈**：Flutter 3.24 · Dart 3.5 · SQLite (`sqflite`) · Provider · FSRS-5 · AES-256-GCM · ML Kit OCR · Wintab · UDP 局域网发现

<details>
<summary>开发者指南：从源码构建与版本演进历程</summary>

#### 从源码构建

```bash
flutter pub get
flutter analyze --no-fatal-infos   # 应输出 0 error / 0 warning
flutter test                       # 全量测试（共 1132 项）
flutter build apk --release --obfuscate --split-debug-info=build/symbols
flutter build windows --release
```

- **Windows 完整门禁脚本**：推荐使用 `powershell -ExecutionPolicy Bypass -File tools\run_tests.ps1`，它会自动隔离临时 `LOCALAPPDATA` 测试库并在结束后清理，避免旧测试库残留引发误报。
- **版本号单一来源**：以 `pubspec.yaml` 的 `version:` 字段（当前 `2.0.3+25`）为唯一来源，正式构建通过 `--dart-define=APP_VERSION=v<版本>.<构建号>` 注入，并由 `test/version_single_source_test.dart` 自动校验一致性。
- **签名与密钥安全**：`android/key.properties`、`**/*.jks`、`**/*.keystore` 均已排除在 `.gitignore` 外，永不入库，请自行生成并离线备份。

#### 版本演进历程
- **2026.06** — 初版「呆猫刷题宝」立项动工
- **2026.08** — 重建为「猫卷」，完成 42 项底层修复与 AES-256-GCM 加密
- **2026.10（v1.29.0）** — 补齐 PDF 图文导入与端上离线 OCR、局域网题库分享（识别码 / 扫码 / 同名比对）与全新设计语言
- **2026.12（v2.0.0）** — 推出多模态作答判分与独立视觉模型、高数公式键盘与复杂矩阵防误判、Markdown 侧滑笔记与 Obsidian 导出、10 大原生题型与 19 题试验库、近 24h 错题速刷、RTL 自动排版、局域网 `SYNC-E01~E13` 错误码与 3×3 视觉系统
- **2026.12（v2.0.1）** — 完成全量代码审查（P0–P3）修复、Windows 桌面端与平板端原生体验升级，以及 **Mao Motion 4.0–4.2** 全链路零卡顿动效与高刷优化
- **2026.12（v2.0.2）** — 重构多通道在线解析（根治 `HTTP 550`），补齐 DOCX 内嵌图片提取、透明公式白底合成与 OMML 公式转换，重构 PDF 矢量图防腰斩检测、跨题防串图归属、混排公式质量预警与「标准提取 / 整页视觉 / 在线 OCR」模式切换，并完成双组安全与边界代码审查修复
- **2027.01（v2.0.3）** — 发起刷题新增「打乱选项排序」防背字母开关与字母映射提示；彻底修复 AI 解析及全端 12 处页面的多行 LaTeX / 数学符号 / MiSans 缺字乱码与 JSON 反斜杠吞字；新增三源容灾的应用内非强制更新检测弹窗（「忽略此版本」+ 设置页手动检查）并完成代码与美术双审查修复

</details>

---

## 常见问题

**Q：一定要配置 API Key 才能使用吗？**
不需要。内置示例库、Excel / CSV / Word 离线模板、猫卷 JSON 导入、刷题判分、FSRS 复习、手写批注、Markdown 笔记、Obsidian 导出与局域网同步全部离线可用。只有在用 AI 解析 DOCX / PDF、多模态草稿判分、AI 讲解追问或 AI 错题建议时才需要 Key，且完全支持本地 Ollama 零费用运行。

**Q：如何迁移到新手机或电脑？**
推荐直接用「局域网同步」扫码同步；或通过「设置 → 导出数据库备份」导出并在新设备导入。默认导出不含任何 API Key；若需连 Key 一起迁移，勾选含 Key 导出并设置口令（AES-256-GCM 加密，口令丢失无法恢复，请妥善记录）。

**Q：高数 / 线代矩阵题怎么作答更顺手？**
简单数值 / 分式 / 积分题可用内置 3 页数学公式键盘输入，支持离线等价判分；遇到二维矩阵、证明或长步骤计算题，推荐使用手写草稿纸演算后走「多模态判分」或「直接核对解答」，也可点击无痕「跳过本题」（不计错题、不污染统计）。

**Q：手写或拍照判分必须用支持视觉的主模型吗？**
不需要。可在设置中开启「独立视觉模型」，由 Qwen-VL / GLM-4V / Gemini / 本地 Ollama `qwen2.5vl` 等视觉模型先将草稿转写为 LaTeX，再交给你的主力推理模型逐步判分。

**Q：局域网同步提示连不上怎么办？**
应用会返回 `SYNC-E01` ~ `SYNC-E13` 标准错误码并给出对应排查指引；常见原因为两台设备不在同一子网、Windows 防火墙拦截或开启了 VPN 代理。也可点击局域网同步页的「手动直连」，直接输入对方显示的 `IP:端口`。

**Q：觉得 AI 解析风格不符合学科习惯可以改吗？**
可以。在「设置 → AI 解析提示词」中支持自由编写提示词并引用 `{{title}}`、`{{options}}`、`{{answer}}`、`{{subject}}`、`{{material}}` 占位符，也随时可以一键恢复官方权威教辅体例。

---

## Roadmap

| 方向 | 状态 | 说明 |
| --- | --- | --- |
| 局域网题库分享与多端同步 | ✅ 已实现 | 支持只同步题库、识别码 / 8 位临时码 / 扫码配对、同名比对与 `SYNC-E01~E13` 排障码 |
| Windows / 平板桌面工作台 | ✅ 已实现 | 自适应双栏、Wintab 笔压、DWM 标题栏、全局快捷键与高刷零卡顿动效 |
| Web 在线体验版 | 🚧 规划中 | 官网已提供基础在线试刷，后续探索更完整的免安装体验 |
| iOS 版本 | 🔍 评估中 | 视 Xcode 构建链与 iOS 通知 / 提醒适配进展推进 |
| 商业代码签名证书 | 🔍 评估中 | 用于消除 Windows SmartScreen 与 Android 未知来源提示 |

欢迎在 [Issues](https://github.com/laow07573-web/daimao-quiz-master/issues) 提出来自真实备考场景的需求。

---

## 参与贡献与支持

- **反馈问题 / 建议**：提交 [Issue](https://github.com/laow07573-web/daimao-quiz-master/issues)（请附上截图、操作步骤与相关日志）
- **提交代码**：阅读 [CONTRIBUTING.md](CONTRIBUTING.md) 后从 `main` 切出分支开发
- **安全漏洞披露**：请勿公开提 Issue，参照 [SECURITY.md](SECURITY.md) 私下联系

如果猫卷帮你省下了买题库会员的钱，或让你少抄了一本错题，欢迎点一颗 **Star**，让更多备考的同学看到这个项目。

---

## 致谢与许可

- **作者**：B 站 **[笨蛋鱼坏蛋猫](https://space.bilibili.com/432211049)**
- 开发过程使用了 AI 编程工具辅助，感谢所有早期测试与反馈建议的用户。
- 本项目基于 **[GNU AGPL-3.0](LICENSE)** 开源：自由使用、修改与分发（含商业用途），衍生作品及对外提供的网络服务须以相同协议公开完整源码，按「现状」提供且不附带任何担保。

Copyright (c) 2026 笨蛋鱼坏蛋猫
