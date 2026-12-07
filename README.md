# English → French Video Worker

本项目是基于 VoiceStudio 本地 API 的英语视频转法语工具。它保留原 worker 的单人/多人配音规则，并加入“整篇 SRT 人工审核后才生成”的门槛，适合本地 CPU 运行。

## 现在能做什么

1. 读取英语 MP4，通过 VoiceStudio 转写并生成带时间轴的英文 SRT。
2. 生成一份法语初稿 `french-draft.srt`，任务停在“等待法语口播稿”。
3. 在窗口中一次性替换完整法语 SRT（不是逐句替换），点击确认后才进入配音。
4. 按原有规则保留单人或多人音色映射，不自动擅自增加角色。
5. 使用 OmniVoice GGUF 本地生成法语语音；不依赖云端 TTS。
6. 自动适配音频与画面：优先调整语速，必要时将视频最多慢放约 1.5 倍；保留背景音乐并将法语音轨设为默认。
7. 失败任务记录失败时间，窗口显示阶段、进度和错误信息；可重试失败样片。
8. 纯 CPU 模式运行；GPU 不是必需条件。

## 文件说明

- `Open-French-Video-Tool.cmd`：双击启动窗口。
- `french-video-gui.ps1`：窗口界面、任务队列、完整 SRT 替换和确认。
- `french-video-worker.ps1`：后台处理、转写、翻译初稿、TTS、时长适配和导出。
- `model-manifest.json`：模型用途、仓库和估算大小。
- `setup.ps1`：检查 VoiceStudio、CPU 模式和模型缓存。
- `data/`：运行时状态、翻译稿和输出目录；不会提交到 Git。

## 安装（另一台 Windows 电脑）

前置：安装 VoiceStudio，并让它能在 `http://127.0.0.1:3900` 提供本地 API；安装 FFmpeg；安装 PowerShell 5+。将本仓库完整下载到任意路径后，在 PowerShell 执行：

```powershell
Set-ExecutionPolicy -Scope Process Bypass
.\setup.ps1
```

首次使用需要下载模型，空间建议至少 8 GB（推荐 12 GB），CPU 内存建议 16 GB。模型下载到 `%LOCALAPPDATA%\OmniVoice\hf_cache`，不会写入 GitHub 仓库。

## 使用流程

1. 双击 `Open-French-Video-Tool.cmd`。
2. 选择英语 MP4，创建任务并等待英文转写/法语初稿完成。
3. 选中“等待法语口播稿”的任务，打开编辑器。
4. 用人工审核后的完整法语 SRT 覆盖文本，保持编号和时间轴格式，点击“确认法语稿并开始配音”。
5. 等待任务完成，在输出目录取得 MP4；失败时查看失败时间和错误信息后重试。

## 法语 SRT 要求

必须是标准 SRT：编号、`HH:MM:SS,mmm --> HH:MM:SS,mmm` 时间轴、文本、空行。编号和时间轴应与初稿对应；只修改法语文本最安全。不要把 Markdown 代码围栏一起粘贴进去。

## CPU 与内存建议

优先选 `faster-whisper-small` 做转写可降低内存；OmniVoice GGUF 为当前 TTS 引擎。不要同时启动多个 worker；关闭其它占用内存的程序。视频过长或内存不足时，先分段处理。

## 重要边界

GitHub 只保存代码、说明和模型清单，不保存模型缓存、视频和音频成品。单个 GitHub 文件超过 100 MB 会被拒绝，大模型也不适合写入 Git 历史。需要离线整包时，应另行制作外部压缩包或使用 Git LFS，并确认模型许可和存储额度。

## 故障排查

- 窗口打不开：用 PowerShell 执行 `Set-ExecutionPolicy -Scope Process Bypass` 后重试。
- API 不通：确认 VoiceStudio 已启动且 `http://127.0.0.1:3900` 可访问。
- 模型缺失：运行 `setup.ps1`，或在 VoiceStudio 模型管理页下载 `model-manifest.json` 中的必需项。
- 任务失败：查看窗口失败阶段/失败时间和 `data/state/*.json` 的 `error` 字段；不要删除状态文件后再反馈。
