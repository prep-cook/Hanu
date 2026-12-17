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

默认连接 `http://127.0.0.1:8317/v1` 的 OpenAI Responses 接口，模型为 `gpt-5.4`。将网关凭据放入环境变量 `HANU_API_KEY`。

```sh
hanu                                    # 以默认 agent 角色启动 TUI，也可传一个首题参数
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

## 文档

- [命令与按键](docs/zh/guide/commands.md)
- [会话与恢复](docs/zh/guide/sessions.md)
- [Headless 模式](docs/zh/guide/headless.md)
- [配置](docs/zh/guide/configuration.md)：配置、MCP、模型目录（DeepSeek、GLM、Kimi）、通过 Anthropic Messages 使用 Claude、价格和用量、主题、界面语言
- [架构与设计](docs/zh/DESIGN.md)

## 参与贡献

本仓库不接受外部贡献者的拉取请求。问题和建议请通过 issue 反馈。

[AGPL-3.0-only 许可证](LICENSE)
