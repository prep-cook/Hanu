# Hanu

Hanu 是 Linux 上的终端编程助手：模型只用一个工具 `bash` 读写文件、运行程序。它沿用 FreeHand 的单工具思路和 `omp` 式终端交互；Zig `0.17.x` 将领域模型、存储/传输/执行、运行时和前端组成四层单向依赖图（DAG）。全屏界面使用 `libvaxis`，脚本模式与它共享会话和执行逻辑。

## 设计哲学

Hanu 保留 FreeHand 的灵魂，并补齐三个维度：

- **对模型极简**：Shell、Memory、Meter，尽可能少的宿主干预。
- **对人类友好**：舒服的 TUI、高信息密度、清晰的执行过程、随时可以介入。
- **对系统严谨**：可靠的持久化、恢复、重试、取消和副作用管理。

凝练为三条核心原则：

> **模型拥有决策权，用户拥有控制权，宿主负责事实的可靠性。**

每增加一个功能，先问三个问题：

1. 这是模型自己无法解决的问题吗？
2. 这是人类理解或控制 Agent 所必需的吗？
3. 这是宿主为了保证正确性必须承担的责任吗？

如果三个答案都是否，那就不应该加入。

## 构建与第一次运行

需要 Linux、Zig `0.17.x`，以及 `PATH` 上的 `bash` 和支持 `-0` 的 `env`。从仓库根目录运行：

```sh
zig build                 # 安装到 zig-out/bin/hanu；首次构建 TUI 需取得固定依赖
zig build test
export PATH="$PWD/zig-out/bin:$PATH"
```

只需要脚本模式？改用 `zig build -Dtui=false`，无需下载 `libvaxis`；对应测试是 `zig build test -Dtui=false`。

**先确认项目信任边界。** Hanu 自动读取启动目录的 `.hanu/config.json`，不弹信任提示。项目可改变网关地址、取密钥的环境变量名、请求头和 Skills 目录；`bash` 以当前用户权限运行，无命令审批或内置沙箱。请先检查陌生项目的配置，再提供凭据。

默认连接 `http://127.0.0.1:8317/v1` 的 Responses 接口，模型为 `gpt-5.4`。将网关凭据放入环境变量 `HANU_API_KEY`；其他网关或模型可用 `HANU_BASE_URL`、`HANU_MODEL` 或 CLI 选项覆盖。

```sh
hanu probe                       # auto 分别探测 WS 和 SSE；无密钥：SKIP，退出 77，不发请求
hanu                             # 在终端中启动 TUI，也可传一个首题参数
hanu -p '说明这个项目如何运行测试'             # 输出会话 ID 与回答
hanu -p '列出这些测试' --json-events          # JSONL 事件流，不发 OSC
hanu skills                      # 列出本地 Skills，无需模型调用
```

`probe` 每种选定传输只尝试一次；有凭据但探测失败时退出 1，不会报 SKIP。`hanu --help` 列出参数。优先级为 CLI > `HANU_*` > `.hanu/config.json` > 用户配置 > 默认值。用户配置取绝对 `$XDG_CONFIG_HOME/hanu/config.json`，否则取 `$HOME/.config/hanu/config.json`（需要绝对 `HOME`）。

TUI 默认使用 Rosé Pine `main`。可用 `hanu --theme moon`、环境变量 `HANU_THEME` 或配置项 `"theme": "dawn"` 选择 `main`、`moon` 或浅色的 `dawn`。

## 会话与交互

在**原启动目录**运行 `hanu --resume <sid>` 可继续会话；稳定启动环境的指纹须匹配。`hanu log <sid>` 只读扫描已发布 head 的谱系，输出 JSONL，不加载模型或重试配置，也不用密钥。会话保存在 `${XDG_DATA_HOME:-$HOME/.local/share}/hanu/sessions/<sha256(project_abs_path)>/<sid>/`；忽略相对 `XDG_DATA_HOME`，若也没有绝对 `HOME` 就不能持久化。

| 想做什么 | 在 TUI 中操作 |
|---|---|
| 发消息或补充指令 | `Enter` 提交；忙时排入下一轮。`Alt+Enter` / `Shift+Enter` 换行，`Tab` 补全；粘贴多行后按一次 `Enter` |
| 查看工具和上下文 | `Ctrl+O` 折展 Bash，`Ctrl+T` 折展 Thinking；`/context` 看已提交上下文。翻页键或滚轮滚动，`q` / `Esc` 关闭浮层 |
| 查看 Bash 输出 | `Ctrl+P` 只有一次调用时直接看日志，多次时打开 `/logs` 列表。用 `↑` / `↓` 选任意调用，`Enter` 查看输出或归档，`b` / `Backspace` 返回列表。`/pager` 直接看当前视口最近一次调用；大归档用 `Home` / `End` 切换首尾 512 KiB |
| 回到某轮或另开分支 | `/rewind` 选边界（Enter 确认），`/rewind ID` 直接回退，`/branch NAME [ID]` 新建或切换分支；`/clear` 回到根 |
| 控制请求与工具 | `/retry` 查重试状态，`/retry on`、`/retry off` 切换；`/segment` 重置连接段。编辑器中忙时 `Esc` / `Ctrl+C` 或 `/cancel` 中断；空闲且输入为空，1.5 秒内双 `Ctrl+C` 退出 |
| 切换主题 | `/theme` 按 `main` → `moon` → `dawn` → `main` 循环，或用 `/theme dawn` 直接选择。只影响当前界面，忙时也可切换 |
| 预览本地图片 | `/image PATH` 在当前视口预览本地图片（不写入模型上下文）；助手回复中的本地 Markdown 图片也会自动渲染 |
| 使用技能或查看帮助 | `/skill NAME` 请求使用已索引的 Skill；`/help` 查看快捷键 |

**`/rewind` 不是 `git reset`**：它移动会话 head，恢复上下文和已提交的 Bash 目录/导出环境，重置 WS 前缀。已改写的工作区文件、Git 引用和其他外部副作用都不会回滚。

在 `herdr-core` (`hc`) 中无需插件：TUI 用 OSC 7501 报告状态，用 OSC 7 / OSC 2 报告目录和标题，支持 `hc send --wait` 与 `hc read --lines N`。hc 0.1.17 的顶层 `cwd` 是启动目录，已提交的前台目录看 `foreground.cwd`。

[架构与配置细节](docs/DESIGN.md) · [MIT 许可证](LICENSE)
