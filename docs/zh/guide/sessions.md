# 会话与恢复

会话归属于启动 Hanu 的目录。请在该目录运行以下命令，或把 `-C DIR` 放在最前面。

| 目的 | 用法 | 保留内容 | 工作区文件 |
|---|---|---|---|
| 恢复 | `hanu -c`（最新）、`hanu --resume [SID]`、`/resume` | 原会话及其历史 | 不改动 |
| 复制会话（fork） | `hanu --resume SID --fork`、`hanu -c --fork` | 历史复制到新会话，原会话保留 | 不改动；两个会话编辑同一批文件 |
| 分支（branch） | `/branch NAME [ID]` | 在本会话内从当前或指定轮次建立命名对话分支 | 不改动 |
| 回退（rewind） | `/rewind [ID]`、`/clear` | 到该轮为止的历史，以及当时的上下文、工作目录和导出变量 | 不改动 |

回退不是 `git reset`：文件修改、Git 引用和其他副作用都保留。

`-n NAME` 为新会话命名，`--session-id ID` 指定 ID。`--resume` 接受 ID 或名称；多个会话同名时必须使用 ID。`-c` 跳过没有消息、名称和额外分支的会话。命令行指定的角色必须与会话一致。

## 沿用的内容

- **模型和推理强度**取自该分支最后一轮，`--model` 和 `--effort` 可覆盖。原服务商已删除时，TUI 会指出改用的默认模型，脚本须传 `--model`。
- **环境**以当前环境为基础，再应用该轮保存的 export 和 unset。启动环境有变化时，Hanu 提示一次。密钥变量不传给命令。
- 移动 `HOME` 后，让 `XDG_DATA_HOME` 仍指向原数据目录。

`--fork` 复制所有分支及其日志。有前台命令未结束或后台任务未完成时不能复制会话。

## 选择会话

使用 `/resume`，或运行不带 ID 的 `hanu --resume`：

| 按键 | 作用 |
|---|---|
| 直接输入 | 按名称、ID 或首条消息搜索；`Esc` 先清除，再关闭 |
| `↑`/`↓`、`Enter` | 选择并恢复。在灰色行上按 `Enter` 显示无法打开的原因。轮次运行中可以浏览，但不能打开其他会话 |
| `Space` | 预览 |
| `Ctrl+R` | 重命名（当前会话用 `/rename NAME`） |
| `Ctrl+A` | 切换全部项目和本目录 |
| `Ctrl+B` | 只看当前 Git 分支 |
| `Ctrl+W` | 包含本仓库的其他工作树 |

## 崩溃之后

`EffectsUnknown` 表示命令可能执行过也可能没有，处理前无法继续发送。先检查进程和工作区，再运行 `/ack-effects`。它不会重跑或撤销任何操作。

日志损坏可能导致会话无法恢复。若损坏内容位于最后一条已保存记录之后，`hanu --resume SID --fork` 可能复制出能继续的会话；若失败，可用 `hanu session export SID` 导出仍可读取的内容。

## 管理会话

| 命令 | 作用 |
|---|---|
| `hanu session list` | 本目录的会话，最新在前 |
| `hanu session show SID` | 单个会话详情 |
| `hanu session export SID [-f json\|md]` | 命令、退出码、用量和最后回答，不调用模型 |
| `hanu session log SID` | 经校验的历史，JSONL 格式 |
| `hanu session rm SID`、`hanu session prune --older 30d` | 删除；运行中的会话保留 |
| `hanu usage --agents [SID]` | worker 用量，单位为微美元 |

列表也包含 worker 在本目录启动的会话。`hanu usage --agents SID` 会列出会话 `SID` 启动的非交互 worker 的会话 ID。

会话存放在 `${XDG_DATA_HOME:-~/.local/share}/hanu/sessions/`。

JSON 导出还按轮次列出 `changed_files`：命令运行期间工作树净变更的路径和行数（[格式](../design/5.1-config.md#sessions)）。判断依据是文件时间，因此并不精确（[限制](../design/4-runtime.md)）。其他程序在命令运行期间所做的变更也会列出。命令结束后又被其他程序修改的文件不会列出。

如果打开 TUI 后未开始任何轮次就离开，新会话在退出时删除；命名过、指定了 ID 或执行过 `/clear`、`/rewind`、`/branch`、`/segment` 的除外。
