<p align="center"><img src="docs/assets/hanu.svg" width="120" alt="Hanu"></p>

# Hanu

Hanu 是面向 Linux 与 macOS 的终端编程助手，模型只用一个工具 `bash`。它既可在终端界面中使用，也可在脚本中以 headless 模式运行，两者共享同一运行时。

[English](README.md) | **简体中文**

<p align="center"><img src="docs/assets/chat.zh-CN.png" alt="Hanu 修复一个失败的测试：Bash 命令的分组摘要、测试输出、简短回答和 cart.py 的改动"></p>

## 安装

需要 Linux 或 macOS，`PATH` 上要有 `bash` 和支持 `-0` 的 `env`。

```sh
v=0.1.0-alpha.10 target=x86_64-linux       # 或 aarch64-linux、aarch64-macos
curl -fLO https://github.com/prep-cook/Hanu/releases/download/v$v/hanu-$v-$target.tar.gz
tar -xzf hanu-$v-$target.tar.gz hanu
mkdir -p ~/.local/bin && install -m 755 hanu ~/.local/bin/   # 或 PATH 上的其他目录
```

校验和与已知限制见[发布页](https://github.com/prep-cook/Hanu/releases)。macOS 版未经公证，用浏览器下载后需运行 `xattr -d com.apple.quarantine hanu`。

## 从源码构建

还需要 Zig `0.17.1`。从仓库根目录运行：

```sh
zig build                 # 安装到 zig-out/bin/hanu；首次构建 TUI 需取得固定依赖
zig build test
export PATH="$PWD/zig-out/bin:$PATH"
```

只构建脚本模式时运行 `zig build -Dtui=false`（不下载 `libvaxis`）；对应测试是 `zig build test -Dtui=false`。

## 快速开始

在项目目录中运行：

```sh
hanu                                    # 首次启动进入设置向导：外观、服务商、密钥、模型
hanu -p '说明这个项目如何运行测试'         # 用于脚本：运行一轮，最终回答写入 stdout
hanu setup                              # 修改外观、服务商、密钥或模型
```

输入请求后按 `Enter`。`Esc` 取消当前轮次，`/help` 查看按键，`/exit` 退出。

`hanu -c` 继续上一个会话。对话中 `/model` 切换模型，按 `Tab` 切换服务商；`/tui fullscreen` 进入全屏。已有 `credentials` 文件时，向导也不会自动打开。

<table>
<tr>
<td width="50%" valign="top"><img src="docs/assets/setup.zh-CN.png" alt="hanu setup 的第一屏：选择自动、深色或浅色外观，下方有预览"></td>
<td width="50%" valign="top"><img src="docs/assets/model.zh-CN.png" alt="/model 选择器：可切换 OpenAI 和 Anthropic，列出模型的上下文与价格，并可调整推理强度"></td>
</tr>
</table>

全屏模式下，点击文件名即可查看文件并跳到对应的行。窗口达到 121 列时，文件显示在对话右侧；更窄时占满整页。该轮修改的行会标出。任何模式都可以用 `/open 路径` 打开文件。

<p align="center"><img src="docs/assets/reader.zh-CN.png" alt="左侧是全屏对话，文件名带下划线；右侧打开 src/timer.zig 第 17 行，修改的行已标出"></p>

Markdown 文件打开后直接显示排版效果，按 `m` 可在排版效果和源码之间切换。

<table>
<tr>
<td width="50%" valign="top"><img src="docs/assets/markdown.zh-CN.png" alt="排版后的 README.md：标题、代码块、列表和表格"></td>
<td width="50%" valign="top"><img src="docs/assets/markdown-source.zh-CN.png" alt="同一文件的源码，带行号"></td>
</tr>
</table>

全屏对话会显示回答中的图片，点击即可整页查看；任何模式都可以用 `/open chart.png` 打开图片。支持 Kitty 图形协议的终端（如 kitty、Ghostty）显示清晰的图片；其他终端以及非全屏的对话用色块显示。

<table>
<tr>
<td width="50%" valign="top"><img src="docs/assets/preview.zh-CN.png" alt="对话中显示清晰的图表，标题提示点击打开"></td>
<td width="50%" valign="top"><img src="docs/assets/picture.zh-CN.png" alt="同一张图表整页显示，每个数字都清晰可读"></td>
</tr>
</table>

在 tmux 中显示清晰的图片，还须在 `~/.tmux.conf` 中加入下面这一行，然后执行 `tmux source-file ~/.tmux.conf`。

```tmux
set -g allow-passthrough on
```

## 内存占用

Hanu 是一个原生可执行文件，底层没有 JavaScript 或其他运行时。首屏绘制后的空闲内存：

| 工具 | 版本 | 空闲 RSS | 峰值 RSS（VmHWM） |
|---|---|---|---|
| Hanu | 0.1.0-alpha | 4.8 MiB | 4.8 MiB |
| Codex CLI | 0.178.0 | 86–90 MiB | 99–102 MiB |
| Claude Code | 2.1.348 | 102.7 MiB | 105–107 MiB |
| Gemini CLI | 0.74.0 | 421 MiB | 421 MiB |
| OpenCode | 1.19.6 | 1.7–1.8 GiB | 1.8–2.3 GiB |

2026-12-17 在 Linux x86_64 上测量。每个工具都在 120×40 的伪终端中、以空 `HOME` 启动，空闲 12 秒后读取。数值为该工具整个进程树的 `/proc/<pid>/status` 之和，取两次运行的范围。Gemini CLI 和 OpenCode 从 npm 安装。对话变长后内存会增加，所以这些都是各工具的下限。

## 文档

- [命令与按键](docs/zh/guide/commands.md)
- [配置](docs/zh/guide/configuration.md)
- [会话与恢复](docs/zh/guide/sessions.md)
- [Headless 模式](docs/zh/guide/headless.md)
- [架构与设计](docs/zh/DESIGN.md)

## 参与贡献

本仓库不接受外部贡献者的拉取请求。问题和建议请通过 issue 反馈。

[AGPL-3.0-only 许可证](LICENSE)
