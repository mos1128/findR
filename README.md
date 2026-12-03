# Findr

简体中文 | [English](README.en.md)

[![Flutter](https://img.shields.io/badge/Flutter-3.47.5-blue.svg)](https://flutter.dev/)
[![Dart](https://img.shields.io/badge/Dart-3.13.4-0175C2.svg)](https://dart.dev/)
[![SQLite](https://img.shields.io/badge/SQLite-FTS5%20%2B%20trigram-003B57.svg)](https://www.sqlite.org/)
[![License](https://img.shields.io/badge/License-AGPL--3.0-blue.svg)](LICENSE)

Findr 是一款帮你记**东西放哪了**、**临时待办**和**复杂操作步骤**的 Android 记忆助手。

拍一张、说一句，剩下交给它整理：自动分类、提取位置层级与步骤清单，之后用大白话就能查回来。数据全部留在自己手机里，不用注册账号、不依赖第三方服务器，接入自己的模型 API 即可使用。

## 功能一览

![随手录入与位置复用](docs/images/01-capture-stream.jpg)

![卡片双页与多轮补充对话](docs/images/02-card-chat.jpg)

![大白话秒查与高亮核查](docs/images/03-locate-search.jpg)

![L3 整库推理裁决](docs/images/04-l3-advice.jpg)

![本地优先与开源自配](docs/images/05-local-open-source.jpg)

## 核心特性

- **拍照、语音、文字一起记**：支持拍照/连拍、相册、语音、文字与纯文本文件（`txt / md / markdown / json / csv / tsv / log / yaml / yml`，单文件上限 20,000 字），也能从微信、浏览器、相册直接分享进来预填。
- **自动复用已有位置**：记过某件物品的位置后，只需说一句「护照和身份证放在一起的」，AI 会自动关联并复用已有位置层级，免去重复描述。
- **断网也能随手记**：素材立刻存进本机，断网不丢，恢复网络后自动补跑整理。图片支持按次关闭分析以省 token，事后可一键补分析。
- **支持本机离线语音转写**：内置基于 SenseVoice 的端侧语音识别（下载模型后离线可用、无需 API Key），也支持接入云端语音接口。
- **卡片双页与多轮补充对话**：首轮录入即开启一来一回自然对话，信息不全时可多轮追问补全且不污染原文；助手气泡支持折叠查看「思考过程」与单轮 token / 缓存命中率，手动修改字段保存后可一键按新内容重新整理。
- **查位置，也能给建议**：问「护照放哪了」直接在本地快速检索、放宽匹配并汇总答案；问「出国玩该带啥」会按相关度抽取整库条目，分出「必需 / 看情况 / 还缺什么」。
- **免登录、自配模型**：无账号、无服务端、无订阅费；支持 Anthropic、OpenAI Chat、OpenAI Responses 协议（DeepSeek、通义千问、Kimi、OpenAI、Anthropic 等均可接入），配置页一键「检测并保存」自动探测连通性、图像分析与协议级结构化输出能力，API Key 存于系统密钥库。
- **一键备份与归档**：支持导出/导入 `.findrpack` 完整备份包（增量合并或全量覆盖，含图片录音与模型配置）；支持归档、批量管理与随时恢复。
- **应用内更新**：支持 GitHub / Gitee 双渠道检查与下载安装，GitHub 源可自定义加速地址并在失败时自动回退原站。

## 交互说明

- **录入与语音**：底部输入条支持在打字与按住说话间切换（检索页同一套交互）；纯文本文件与直接打字等价，超字数明确拒绝而非静默截断。
- **解析与追问**：解析成功即直接入库，无中间确认拦截；理解失败重试后仍失败的卡片会保留原文并标记「待整理」；详情页「补充对话」从首轮原始录入起完整记录多轮问答、字段更新摘要、思考过程（默认折叠）与 token/缓存统计，在「卡片信息」页手动修改并保存后也可一键按新内容重新整理。
- **归档语义**：归档的卡片移出记忆流与检索结果，但数据不删除，可在「设置 → 数据与维护 → 已归档」中恢复或彻底删除。

## 快速开始

### 直接安装（Android）

1. 前往 [GitHub Releases](https://github.com/mos1128/findR/releases) 或 [Gitee 发行版](https://gitee.com/ms6/findR/releases) 下载最新 `app-release.apk`。
2. 传输到手机并安装（首次需允许「安装未知应用」）。
3. 打开 App，进入「设置 → 主模型 (LLM)」，选择常用预设或手动填写协议、地址与模型名，填入 API Key 并点击「检测并保存」，自动探测连通性、图像分析与结构化输出能力后落库。
4. （可选）如需语音录入或语音检索，进入「设置 → 语音识别 (ASR)」，选择「本机」并下载 SenseVoice 离线模型（约 228 MB，下载后本地离线转写、无需 API Key），也可配置云端 ASR 接口。

### 从源码构建

环境要求：Flutter 3.47.5（Dart 3.13.4），构建 Android 安装包需要 Android SDK。

```bash
# 在仓库根目录安装依赖（pub workspaces 统一解析）
flutter pub get

# 运行到已连接设备
flutter run

# 构建 Android arm64 release 包（需签名配置，产物为 app-release.apk）
flutter build apk --release --target-platform android-arm64
```

架构约定、发版脚本与真机验收清单见 [DEVELOPMENT.md](DEVELOPMENT.md)。

## 贡献

欢迎提交 Issue 与 Pull Request。

1. Fork 本仓库
2. 创建特性分支（`git checkout -b feature/your-feature`）
3. 提交更改（`git commit -m 'feat: add your feature'`）
4. 推送到分支（`git push origin feature/your-feature`）
5. 开启 Pull Request

提交前请确保静态分析与测试全部通过：

```bash
flutter analyze && flutter test
```

## 致谢

- [SenseVoice](https://github.com/FunAudioLLM/SenseVoice) - 提供多语言端侧语音识别模型能力
- [LinuxDo](https://linux.do) - 感谢社区的支持与交流

## 开源协议

本项目基于 [GNU AGPL-3.0](LICENSE) 开源：个人可免费使用、学习与修改；任何对外分发或基于本项目提供网络服务的修改版本均须以相同协议开源全部源码并保留原作者署名。
