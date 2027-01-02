<a id="7-source-layout"></a>
# 7. 源码布局

源码和测试位置见[目录结构](../../../AGENTS.md#layout)，模块所有权和允许的导入见[§1](1-layers.md)。

`src/model/model_profile.zig` 定义规则清单、绑定、切换意图、记忆与观测快照、带校验和的历史及规则差异（由 `model_profile_test.zig` 测试）。

`src/model/types.zig` 定义项目键、路由键与规则哈希共用的 64 位小写十六进制检查 `BlobHash.validHex`，负责 UTF-8 清洗和有界读取的末尾处理，并定义运行时、日志校验和 TUI 回放共用的 `BashHandover` 回执标记。`src/model/user_feedback.zig` 定义仅依赖 `std` 的用户反馈记录、带校验和的封装、折叠规约、`RouteIdentity`/`RouteDescriptor` 与 `TurnEnd`（由 `user_feedback_test.zig` 测试）。`src/model/episode.zig` 定义纯 L0 的 `Episode`、`OutcomeSummary`、`NodeFrictionFacts`、`DerivedSignals`、`EpisodeCost` 与 `DriftSummary` 类型及规约函数（由 `episode_test.zig` 测试）。`src/model/prompt_overlay.zig` 定义严格的第 1 版临时提示词覆盖 schema、兼容性校验与确定性 `profileHash`（由 `prompt_overlay_test.zig` 测试，`prompt.zig` 将覆盖规则插入到 `AGENTS.md` 与 Skills 之前）。`model_test.zig` 测试公开值和提示词，`task_test.zig` 测试任务解析和折叠。依赖私有辅助函数的测试保留在实现文件中。

`src/provider` 内部按职责拆分：

- `codec.zig`（Responses）、`chat.zig`（Chat Completions）和 `messages.zig`（Messages）共用 `common.zig` 的投影、回放、Bash、用量和错误摘要脱敏逻辑。`semantics_test.zig` 测试这些共同约定。
- `transport.zig` 管理会话。`exchange.zig` 跟踪单次尝试的进度期限和终态。`ws_link.zig` 在多次尝试间复用同一个任务负责读写，因为 TLS 1.3 KeyUpdate 可能同时改变两个方向的状态。调用 `poll` 前，先检查明文缓冲区和底层流缓冲区。
- `http.zig` 处理凭据、请求头、端点、内容类型和 `Retry-After`。`catalog.zig` 直接使用这些原语。HTTP 客户端与每页临时 Arena 都由传入的通用分配器分配。下一次 GET 前释放本页临时内存；只有解码后的行及其字符串进入模型报告持有的输出 Arena。

`src/app/` 内部按职责拆分：

- `settings.zig` 用启动目录、环境变量和命令行参数处理配置页请求。它不向 TUI 传递已保存的敏感值，离线校验列表和映射的修改，与 CLI 共用配置写入逻辑。`selection.zig` 生成模型选项，在保存或应用前重新核验。只有启用 TUI 时才加载 `settings_test.zig`、`selection_test.zig` 和 `setup_test.zig`。三者共用仅供测试的 `sync_fault.zig`，它让目录同步失败。
- `connection.zig` 通过 `Context` 借用启动目录、环境变量、命令行参数和 I/O。它核对配置页的模型目录和凭据绑定，准备写入，并报告已替换的文件。
- `launch_model.zig` 为启动和运行时的模型选择提供服务商显示名称和启动计价规则，不依赖前端。`output_test.zig` 在两种构建中测试 CLI 输出。
- `setup.zig` 判断启动时是否打开设置向导，填入初始选项，请求模型列表，核对下次启动的配置，并通过 `settings.zig` 保存。
- `cli.zig` 定义命令名、输出列、`--note` 的适用范围以及各命令的选项重复规则（仅 `model memory add` 可重复 `--ref`）。`parse.zig` 只读取一次选项值，记住首个用法错误后继续检查帮助、版本和 JSON 事件选项。`help.zig` 在编译期根据命令规格与 `config.keys` 生成帮助。`cli_test.zig` 校验语法与每页的 80 列上限。
- `objects.zig` 分派对象命令，为 `feedback_cmd.zig` 和 `model_rsi_cmd.zig` 提供共用的 `rsiEnabled`、`openDataRootOptional` 与 `collectRedactSecrets`。两个模块都通过 `hanu_runtime` 访问存储，不导入 `hanu_store`。
- `feedback_cmd.zig` 实现 `hanu feedback add|list|show|resolve|export|mine`（含 `export --include-implicit`）。`model_rsi_cmd.zig` 通过 `hanu_runtime.profiles` 处理离线记忆与提示词操作，在打开输入文件前检查 `--base-rev`，并核对回执中的所有副本。`feedback_cmd_test.zig`、`model_rsi_cmd_test.zig` 和 `main_test.zig` 覆盖命令处理、离线访问与启动拦截。
- `main.zig` 分派命令。`launch.zig` 检查启动目录、解析 `data_root`、`project_key`、`base_url` 与 `run_purpose`、在角色和 `rsi.mode` 解析之后与创建会话/分叉/请求网关之前加载并校验临时 `--prompt-overlay FILE`、创建或恢复会话并启动前端。只有在前端确认启动之前失败，才会清理新建的 fork。`startup_log.zig` 为 TUI 暂存最多 16 条警告或错误，每条上限 4,224 字节，并统计丢弃的行数。

`src/config/` 内部按职责拆分：

- `settings.zig` 定义配置键并读取单层配置。`config.zig` 合并各层并解释值的来源。`edit.zig` 暂存单层修改，并校验模型默认值的保存请求。配置页适配器校验合并预览后，`files.zig` 负责检查、读取、加锁和批量发布。`escape.zig` 转义要在终端显示的不可信文本。
- `providers.zig` 保存命名服务商的连接信息并匹配模型前缀。`models.zig` 读取本地模型能力，在应用项目覆盖前记录可信 API。只有 `catalog.zig` 会合并远端观测和基准数据。所有网关请求均由 `config.gateway` 选择服务商，再由 `auth.zig` 检查环境变量，再通过 `credentials.zig` 直接读取保存的密钥。`catalog.zig` 也使用解析后的 `auth.Gateway`。`prompt_overlay.zig` 负责 `--prompt-overlay FILE` 的非阻塞 `O_NOFOLLOW` 普通文件读取、路径约束检查以及角色与版本兼容性校验。

`config`、`hanu_store` 和 `hanu_exec` 都通过 `src/ownership.zig` 核对已打开描述符的所有者。配置与存储还共用私有创建权限和目录同步。`src/ownership_test.zig` 测试描述符所有权。

`src/exec/child.zig` 启动 Bash 和 Git 时，解除子进程对 SIGHUP、SIGINT、SIGQUIT 和 SIGTERM 的屏蔽，并恢复这些信号的默认处理方式。每次 Bash 调用都在独立会话中启动。`src/exec/git.zig` 负责启动时的 Git 探测和工作区状态查询。`src/exec/bash.zig` 复用该模块查找可执行文件，检查子进程是否退出但不提前回收。`src/exec/turn_diff.zig` 直接调用该模块执行 Git 命令，每次扫描前清除继承的 `GIT_*` 变量。

`src/store/` 内的职责：

- `session.zig` 管理写入方、轮次守卫和提交。`metadata.zig` 校验发布元数据并规划待处理任务。`background_history.zig` 索引任务来源与结算记录。
- `journal.zig` 按 16 KiB 分块读取 JSONL，校验哈希与标注（`turn_files` 与 `turn_end`），并为恢复和热分叉重放日志。`files.zig` 负责有界读取、文件身份和原子替换。`call_files.zig` 为可转入后台的调用隔离编辑文件。`archives.zig` 打开、创建、复制和回收归档，交接时重命名已固定的溢出文件。
- `scan.zig` 遍历会话、流式校验批次并抢救损坏日志。`inventory.zig` 管理会话名、列表和加锁删除。`report.zig` 生成导出、`/export` 文件和运行交接报告；`handoff.zig` 单独负责运行中的任务交接。`handoff_test.zig` 通过任务 CLI 测试分页和准入限制。
- `private.zig` 为反馈和模型存储提供共用的所有权校验与打开操作、原子替换后的读取重试、锁、分段枚举、轮转和追加。
- `model_profile.zig` 负责快照、不可变规则目录、原子绑定切换、绑定意图和 `memory.intent.json` 恢复、`resolveActive` 项目复查及历史扫描重试。`model_profile_test.zig` 覆盖存储与并发编辑。
- `feedback.zig` 负责通过 `0700`/`0600` 权限与所有权校验的只追加反馈日志（`feedback/<stem>.jsonl`，16 MiB 轮转与独立 `<stem>.lock`）、一次写入的 `models/<route_key>/route.json`、带证据核验的无锁查询以及有界脱敏显式导出（由 `feedback_test.zig` 测试）。
- `signals.zig` 负责无锁只读的任务片段重建、树祖先分叉去重、分层挖掘、按路由的指纹漂移汇总以及脱敏的 `--include-implicit` 组合导出（由 `signals_test.zig` 测试）。
- `stats.zig` 管理每日缓存，按时间范围汇总用量。仅在没有 `meta.json` 时，合法的零字节日志才表示会话尚未开始。发布后日志被清空则计为不可读，分叉会话也一样。`src/runtime/engine.zig` 导出清单、统计、反馈与信号接口。L3 提供私有缓存目录和当前时间。

`src/runtime/` 内的职责：

- `engine.zig` 导出 `profiles`，通过 `Options.rsi_mode` 控制 RSI，准备并安装提示词快照。禁用时 `feedback.zig` 的 `feedbackTargets` 返回空列表。`profile_lifecycle_test.zig` 覆盖创建、恢复、空闲切换、关闭 RSI 和前缀重放。
- `engine.zig` 管理运行时状态、初始化、关闭与前端查询，编译期将同级模块的实现绑定到 owner 类型。只有测试构建加载 `engine_test.zig`、`image_test.zig`、`invalid_call_test.zig` 和 `recovery_test.zig`。
- `controls.zig` 解析命令、管理 Steering 并协调导航。`turn.zig` 管理前台尝试、工具授权和发布。`queue.zig` 是唯一邮箱。
- `shell.zig` 执行用户输入的命令，并保存结果，直到有消息将其发送。`shell_test.zig` 仅在测试构建中加载。
- `handover.zig` 管理 Bash 作业，在发布时移交 future。`handover_test.zig` 无需终端即可测试交接边界。
- `tasks.zig` 规划、激活和结算后台任务，检查自动唤醒条件。`background.zig` 管理槽位、Worker 和归档核验。
- `files.zig` 读取计划并采集轮次文件。`project_instructions.zig` 查找项目指令。`project_instructions_test.zig` 测试查找边界和截断行为。`accounting.zig` 管理限制、子进程预算与运行交接；`ledger.zig` 读写运行报告。`feedback.zig` 负责实时反馈定位、待绑定跟踪和有界异步 FIFO 写入器（由 `feedback_test.zig` 测试）。`feedback_test.zig` 导入测试专用的 `test_fixture.zig`，提供会话环境和按脚本响应的 SSE 服务端。

`src/headless/` 内的职责：

- `root.zig` 管理启动和关闭。宿主在运行时初始化前创建，在运行时关闭后释放。只有测试构建加载 `headless_test.zig`。
- `input.zig` 按大小限制读取 JSONL 命令，并提供与 `-p` 共用的斜杠命令检查。`controller.zig` 预留轮次、管理输入队列，处理取消、超时和交接。
- `host.zig` 输出纯文本、JSONL 和终端状态。`heartbeat.zig` 跟踪静默时长，先核对活跃轮次，再尝试写入输出流。轮次锁和输出流锁从不嵌套。
- `signals.zig` 在 Linux 上用 `signalfd`、在 macOS 上用 `kqueue` 处理终止信号和工作线程完成通知。

`src/tui/` 内的职责：

- `setup.zig` 包含设置向导的界面、事件循环和绘制。
- `app.zig` 把 TTY 主循环接入运行时。`model_choice.zig` 定义服务商和模型目录字段、公开的模型行数据及选择回调。`worker.zig` 协调轮次、控制命令和观察者回调，在视图锁内复制可转到后台的 Bash 调用令牌和启动时间。`term.zig` 管理信号与终端模式。`external.zig` 启动外部编辑器并读回文件。`alert.zig` 决定是否通知已离开的用户及通知方式。`frame.zig` 统一处理终端尺寸，并绘制主屏区域（`region.zig`）和备用屏幕。全屏聊天和面板共用备用屏幕。`hit.zig` 根据 `ui.zig` 和各列表绘制的点击区域匹配按下和松开事件。`opener.zig` 处理其他鼠标事件，打开链接，并把复制内容交给 tmux。`symbols.zig` 在输出每帧时替换终端无法显示的符号。
- `decoder.zig` 解析输入帧。`editor.zig` 管理草稿、历史、撤销、剪切环与粘贴令牌。`image_input.zig` 读取粘贴的图片文件，并在消息中查找图片标签。`file_picker.zig` 管理 `@` 列表并启动扫描；扫描通过 `Runtime.listPaths` 由 `exec/paths.zig` 执行。`slash.zig` 定义弹窗与命令表，`commands.zig` 负责补全和提交。
- `view.zig` 分离共享状态与 TTY 独占的 `View.ui`。`viewport.zig` 保存每个视口的位置和选区。`view.zig` 统一处理各视口的失效通知。`projection.zig` 根据报告和日志回放构建单元。`transcript.zig` 负责提交、布局、选区与滚动。`chrome.zig` 绘制输入框和状态栏。`turn_status.zig` 统计流式输出和思考耗时，设置轮次的时间格式。`todo.zig` 管理计划与计时，`tasks_view.zig` 管理任务窗口与归档尾读。`dock.zig` 计算并绘制计划和后台任务共用的伴随栏。
- `cells.zig` 测量块与滚动锚点。`bash_cell.zig` 对调用分组，`bash_activity.zig` 按类别汇总调用，`turn_files.zig` 将变更文件映射到行。只有绘制阶段写入链接池。`text_units.zig` 为原文和 Markdown 布局定义文本边界。`media.zig` 缓存本地图片的光栅预览。
- `markdown.zig` 在折行时保留回答中的完整路径。`panel_io.zig` 处理点击路径和 `/open` 请求。`panel/reader.zig` 保存文件快照，核对新增行，在 `panel/text_viewer.zig` 可搜索的正文旁绘制行号和标记。`app.zig` 在全窗口面板与 `View.ui.pane` 之间移动阅读器或进度视图。`frame.zig` 绘制两个子窗口时共用一张点击映射表。`opener.zig` 把鼠标坐标换算成窗格内的坐标。
- `media.zig` 为预览和图片页解码图片。`picture.zig` 按窗口大小缩放图片，绘制半块字符或 Unicode 占位符，并封装 Kitty 命令。`previews.zig` 上传和删除全屏聊天中的图片。`app.zig` 每轮输入循环发送一个数据块。`term.zig` 在交还终端前删除图片。
- `panel_io.zig` 负责读取会话、预览、用量快照、代理账本和计划。`panel/overlays.zig` 用标签联合体分派面板。`panel/picker.zig` 绘制回退和日志列表。`panel/text_viewer.zig` 和对话记录查看器用 `panel/find.zig` 搜索，`text_viewer.zig` 用 `panel/pager.zig` 读取归档窗口。
- `panel/sessions_scan.zig` 扫描和过滤会话，不依赖 libvaxis。`panel/sessions.zig` 处理按键、预览和绘制。`panel/progress.zig` 按完整 ID 跟踪选择、跟随和取消确认。`worker.zig` 在每秒一次的截止时刻刷新任务和预览缓存。`panel/context.zig` 和 `panel/help.zig` 绘制上下文和帮助面板。RSI 关闭时 `panel_io.zig` 立即拒绝 `/fb`。否则 `panel/feedback_picker.zig` 绘制 `/fb` 目标选择器与单行说明表单，不导入 `config` 或 `hanu_store`。
- `panel/model.zig` 绘制模型和推理强度表单，处理按键。`panel_io.zig` 在视图锁外读取目录并提交选择的副本。
- `panel/connection.zig` 把模型选择器和隐藏输入字段用于配置页。`panel/connection_view.zig` 绘制表单、确认页和重启选项。
- `panel/settings.zig` 负责切换和滚动标签页。`panel/status.zig` 显示当前会话。`panel/config.zig` 管理草稿和预览。`panel/hidden.zig` 隐藏输入并清除缓冲区。`panel/config_view.zig` 绘制列表、表单和确认页。`panel/usage.zig` 和 `panel/stats.zig` 共用 `panel/report.zig` 中的表格布局。`panel/stats.zig` 绘制概览和模型视图，并生成当前视图的文本报告。
- `list_cursor.zig` 与 `line_input.zig` 提供不分配堆内存的视口和单行编辑状态。各语言共用 `i18n/strings.zig`。只有测试构建加载同级 `*_test.zig`，包括 `app_test.zig`、`view_test.zig`、`markdown_test.zig` 以及 `panel/` 下的测试。
- `panel/status.zig` 定义设置页的显示输入，`panel/report.zig` 管理模型用量行。`region_test.zig` 保存测试终端和回滚历史检查。`panel/config_test.zig` 和 `panel/connection_test.zig` 通过公开接口测试表单。
- `glyph_guard_test.zig` 检查界面字形和绘制调用。`overlay_guard_test.zig` 检查面板及隐藏输入的借用方式。`i18n.zig` 核对帮助分组的行数，并检查两种中文界面中时间、显示模式和日志来源的用词区别。

`tests/check.sh` 在 `tests/ci/feedback_mine_cli.py` 后运行 `tests/ci/model_profile_cli.py`，验证关闭效果、修订、记忆不改变提示词及回执矛盾检查，再用 `tools/hanu-eval` 访问回环 SSE 网关生成的不可变 `0600` 回执发布规则。`tools/rsi_eval/runner.py` 为评估进程显式开启手动模式（由 `tests/ci/eval_unit.py` 测试）。

在 Zig 核心之外，`tools/hanu-eval` 封装纯 Python 3 标准库包 `tools/rsi_eval/`（`schema.py`、`sandbox.py`、`runner.py`、`verdict.py`、`cli.py`），用于受控配对 A/B 评估与不可变 `0600` 回执生成，由 `tests/ci/eval_unit.py` 与 `tests/ci/eval_ab.py` 测试覆盖。`tools/rsi_eval/_fs.py` 创建私有目录，并在不跟随符号链接的前提下计算文件与目录树的哈希。
