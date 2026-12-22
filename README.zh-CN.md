<p align="center"><img src="docs/assets/hanu.svg" width="120" alt="Hanu"></p>

# Hanu

Hanu 是面向 Linux 与 macOS 的终端编程助手，模型只用一个工具 `bash`。内联 TUI 与 headless 模式共享同一运行时。设计文档见[架构与设计](docs/zh/DESIGN.md)。

[English](README.md) | **简体中文**

## 构建

需要 Linux 或 macOS、Zig `0.17.x`、`bash`，以及 `PATH` 上支持 `-0` 的 `env`。从仓库根目录运行：

```sh
zig build                 # 安装到 zig-out/bin/hanu；首次构建 TUI 需取得固定依赖
zig build test
export PATH="$PWD/zig-out/bin:$PATH"
```

只构建脚本模式时运行 `zig build -Dtui=false`（不下载 `libvaxis`）；对应测试是 `zig build test -Dtui=false`。

## 快速开始

执行 `hanu`。首次启动会依次询问外观、服务商、密钥和模型，然后进入对话。以后可用 `hanu setup` 修改。

在脚本中使用时，将网关 URL 放入环境变量 `HANU_BASE_URL`，密钥放入 `HANU_API_KEY`。未设置 URL 时，连接 `http://127.0.0.1:8317/v1` 的 OpenAI Responses 接口。默认模型为 `gpt-5.4`。

执行 `hanu status` 可查看[密钥来源](docs/zh/guide/configuration.md)，不会发送请求。环境变量中的非空密钥优先于匹配的已保存密钥。通过非回环 HTTP 发送密钥前 Hanu 会发出警告；访问远程网关请使用 HTTPS。

要在对话中更换密钥，请打开 `/config`，在用户配置中选择“服务商”。核对 `base_url`，在“API 密钥”一栏按 `[` 或 `]` 选择“保存”或“更换”，再按 `↓` 输入密钥。Hanu 隐藏输入，按服务商将密钥明文写入 `~/.config/hanu/credentials`（权限 `0600`）。只有选择“立即重启”才会切换当前连接。

在对话中，用 `/model` 从本地目录选择模型，用 `/effort` 单独调整推理强度。按 `Enter` 保存为用户默认值，按 `s` 仅应用于当前会话。只有当前模型是用户默认模型时，才能用 `/effort` 保存推理强度。如果[项目配置](docs/zh/design/5.1-config.md#model-choices)覆盖了新默认值，保存后当前会话不变。

`/status` 显示当前会话和密钥来源。`/config` 显示各项配置的生效值和来源。按 `[` 或 `]` 选择用户或项目配置，按 `Enter` 编辑。按 `Ctrl+S` 确认更改，再按 `Enter` 保存。`/usage` 显示本次会话的用量。在用量页按 `Tab` 查看本机统计。按 `[` 或 `]` 切换概览和模型视图，按 `r` 更改统计范围，按 `Esc` 关闭面板。

用户和项目配置都可编辑 `skills_dirs`。要编辑 `extra_headers` 和 `mcp_servers`，请选择用户配置。在[条目列表](docs/zh/design/5.2-tui.md#editing-settings)中按 `a` 添加、`e` 编辑、`d` 删除，按 `Ctrl+G` 返回主列表。Hanu 在屏幕上隐藏请求头的值和 MCP 参数，但会将它们以明文写入 `config.json`。

```sh
hanu                                    # 以默认 agent 角色启动 TUI，也可传一个首题参数
hanu setup                              # 选择外观、服务商、密钥和模型
hanu advisor                            # 以 Advisor 角色启动 TUI（读取 ~/.config/hanu/advisor.md，仅 Responses 支持后台任务）
hanu -p '说明这个项目如何运行测试'         # 最终回答写入 stdout，诊断写入 stderr
hanu probe                              # Responses 默认探测 WS 和 SSE，Chat 和 Messages 仅探测 SSE
hanu model list --refresh               # 查询并缓存网关模型列表与本地能力元数据
hanu skill list                         # 列出本地 Skills，无需模型调用
hanu mcp ls                             # 列出已配置服务当前提供的工具
hanu mcp show SERVER TOOL               # 查看工具的输入参数模式
hanu mcp call SERVER TOOL '{}'          # 调用无需参数的工具
hanu config show                        # 列出每项设置及设定它的层
```

`probe` 读取模型目录，对每种选定的传输方式只尝试一次。无密钥时输出 `SKIP`，退出码为 `77`，不发请求。任一探测失败时退出码为 `1`。

## 内存占用

Hanu 是一个静态链接的可执行文件，底层没有 JavaScript 或其他运行时。首屏绘制后的空闲内存：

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
- [会话与恢复](docs/zh/guide/sessions.md)
- [Headless 模式](docs/zh/guide/headless.md)
- [配置](docs/zh/guide/configuration.md)：配置、MCP、模型目录（DeepSeek、GLM、Kimi）、通过 Anthropic Messages 使用 Claude、价格和用量、主题、界面语言
- [架构与设计](docs/zh/DESIGN.md)

## 参与贡献

本仓库不接受外部贡献者的拉取请求。问题和建议请通过 issue 反馈。

[AGPL-3.0-only 许可证](LICENSE)
