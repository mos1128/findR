# Findr

简体中文 | [English](README.en.md)

[![Flutter](https://img.shields.io/badge/Flutter-3.47.5-blue.svg)](https://flutter.dev/)
[![Dart](https://img.shields.io/badge/Dart-3.13.4-0175C2.svg)](https://dart.dev/)
[![SQLite](https://img.shields.io/badge/SQLite-FTS5%20%2B%20trigram-003B57.svg)](https://www.sqlite.org/)
[![License](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

本地优先的手机端个人长程记忆与检索助手，用来解决三类低频但容易遗忘的问题：**东西放哪了**、**临时待办**、**复杂操作流程**。

说一句、拍一张，剩下交给它整理：自动分类、提取位置层级与步骤清单，之后用自然语言即可查回。记忆库全部留在手机本地，模型完全自配（BYOK），无账号、无服务端、不强制云同步。

## 功能一览

![随手录入与自动整理](docs/images/01-capture-stream.jpg)

![大白话秒查与高亮核查](docs/images/02-locate-search.jpg)

![L3 整库推理裁决](docs/images/03-l3-advice.jpg)

![本地优先与开源自配](docs/images/04-local-open-source.jpg)

## 核心特性

- **多模态录入与分享接入**：同时支持文字、拍照/连拍、相册、语音与纯文本文件（`txt / md / markdown / json / csv / tsv / log / yaml / yml`，单文件上限 20,000 字）；支持从微信、浏览器、相册直接分享预填。
- **先落盘后解析**：素材立刻写入本地，断网不丢，网络恢复后自动补跑。图片支持按次关闭分析以节省 token，事后可一键补分析。
- **端侧与云端语音转写**：内置基于 SenseVoice 的本机离线语音转写（不联网、无需 Key），也支持接入云端 ASR 服务。
- **三级智能检索**：定位类问题由模型生成查询条件后在本地 SQLite（FTS5 + trigram）检索并逐级放宽（L1），再汇总答案卡片（L2）；推理类问题按相关度抽取前 200 条清单交由模型裁决为「必需 / 看情况 / 还缺什么」（L3）。
- **自动结构化与可定制**：自动提取实体、分类、位置树（房间 → 家具 → 容器）与步骤清单；关键信息缺失时在详情页追问补全；分类、位置与四段提示词均可自定义。
- **模型全自配（BYOK）**：支持 Anthropic、OpenAI Chat、OpenAI Responses 协议（DeepSeek、通义千问、Kimi、OpenAI、Anthropic 等均可接入），API Key 存放在系统密钥库。
- **完整备份与归档管理**：一键导出/导入 `.findrpack` 备份包（增量合并或全量覆盖，包含媒体文件与模型配置）；支持归档、批量处理与随时恢复。
- **应用内更新**：支持 GitHub / Gitee 双渠道检查与下载安装，GitHub 源可自定义加速地址并在失败时自动回退原站。

## 交互说明

- **录入与语音**：底部输入条支持在打字与按住说话间切换（检索页同一套交互）；纯文本文件与直接打字等价，超字数明确拒绝而非静默截断。
- **解析与追问**：解析成功即直接入库，无中间确认拦截；理解失败重试后仍失败的卡片会保留原文并标记「待整理」；信息不全时在详情页回答追问即可并入原文并重新整理。
- **归档语义**：归档的卡片移出记忆流与检索结果，但数据不删除，可在「设置 → 数据与维护 → 已归档」中恢复或彻底删除。

## 快速开始

### 直接安装（Android）

1. 前往 [GitHub Releases](https://github.com/mos1128/findR/releases) 或 [Gitee 发行版](https://gitee.com/ms6/findR/releases) 下载最新 `app-release.apk`。
2. 传输到手机并安装（首次需允许「安装未知应用」）。
3. 打开 App，进入「设置 → 主模型 (LLM)」，选择常用预设或手动填写协议、地址与模型名，填入 API Key 并点击「探测」确认可用。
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

本项目基于 [MIT License](LICENSE) 开源。
