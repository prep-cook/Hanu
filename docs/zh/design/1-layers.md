<a id="1-layers-and-forbidden-imports"></a>
# 1. 分层与禁止导入

`build.zig` 在编译期约束模块导入，但无法检查调用方读取哪些字段。箭头指向依赖。

```mermaid
graph TB
    subgraph L3["L3 · 应用与前端"]
        MAIN[hanu_app] --> CFG[config]
        MAIN --> TUI[tui]
        MAIN --> HEAD[headless]
        TUI --> TP[term_proto]
        HEAD --> TP
    end
    subgraph L2["L2 · 控制"]
        ENG[hanu_runtime]
    end
    subgraph L1["L1 · 数据面"]
        STR[hanu_store]
        PROV["hanu_provider: Responses、Chat Completions、Messages"]
        EXEC[hanu_exec]
        MCP[hanu_mcp]
    end
    subgraph L0["L0 · 模型"]
        MOD[hanu_model]
    end
    MAIN --> ENG
    MAIN --> PROV
    MAIN --> MCP
    CFG --> PROV
    CFG --> MOD
    CFG --> UID[hanu_ownership]
    STR --> UID
    EXEC --> UID
    TUI --> ENG
    TUI --> MOD
    HEAD --> ENG
    HEAD --> MOD
    TP --> MOD
    ENG --> STR
    ENG --> PROV
    ENG --> EXEC
    ENG --> MOD
    STR --> MOD
    PROV --> MOD
    EXEC --> MOD
```

| 层 | 职责 | 边界 |
|---|---|---|
| L0 | 封闭类型、强类型 ID、`EventTree`、纯投影与校验、shell 与计量快照、提示词 | 仅 `std`。无外部 I/O 或 `std.Io` 句柄。`std.Io.Writer.fixed` 在内存中格式化字节。 |
| L1 | 各 I/O 模块独立，只接收各自所需的 `Opts` 参数 | 不导入同级模块或 `config`。只有 `store` 管理持久化事件树。`hanu_mcp` 仅使用 `std`。 |
| L2 | 单一有界邮箱（`Mail`）、Epoch Fencing、内联 `reconcileTo()`、Steering 与后台任务 | 只有运行时派生 `ProgramStatus`，并同步通知观察者。 |
| L3 | 配置、目录与 Skills 查询、装配、终端协议和两个前端 | 不直接发网络请求、启动工具或改写 `EventTree`。只有 `tui` 导入 `libvaxis`。 |

L3 解析并保存用户在 `/model` 和 `/effort` 中的选择。这两个命令只在 TUI 中处理。TUI 只向运行时 owner 传递公开值，不导入 `config` 或 `hanu_store`。选择回调不向 TUI 返回配置原文、请求头或凭据。用户反馈（`/fb`）同样经由 `hanu_runtime` 的命令和快照完成，前端不直接访问存储层。计划与后台任务的展示只属于 TUI。进度面板仅按完整任务 ID 请求查看或取消；取消经现有后台命令队列交给运行时，不直接控制进程。结算预览通过 `hanu_runtime.openArchiveAt` 读取已保存的前缀，不改写模型回执。

`zig build test-dag` 按 `hanu_exec` 的实际导入表编译 `src/exec/deny_*.zig`，并按各自的实际导入表编译 `src/tui/deny_store.zig` 与 `src/headless/deny_store.zig`，验证在禁止边界处导入 `hanu_store`、`config` 或通过相对路径导入模块外文件都会失败。集成测试由独立的 `roundtrip_test` 同时引入 `hanu_exec` 和 `hanu_store`。

将 API 字段（`response_id`、`segment_id`、`previous_response_id`、`prompt_cache_key`、`encrypted_content`、`reasoning_content`）、HTTP/WS 细节、`libvaxis` 类型和终端转义符排除在 L0 和 L2 之外。`tui` 与 `headless` 共享运行时和 `term_proto`。核心没有 `if (is_tui)` 分支。

L0 定义 Unicode 空格分隔符和影响单行显示的控制字符，由调用方决定拒绝哪些字符。`hanu_ownership` 共享描述符所有者校验、私有权限和目录同步，数据面无需同级互导。`Refusal` 记录用户文件被拒绝的原因和要显示的路径，由 `config` 填写。命令行用英文输出，TUI 按界面语言从字符串表取词。

在 `hanu_store` 内，`session.zig` 负责发布，`journal.zig` 负责日志分行和重放。`scan.zig` 复用同一分行器，供会话清单和统计只读扫描。只有恢复流程修复残缺尾行。清单和归档模块都不反向导入写入方。见[源码布局](7-source-layout.md)。

Bash 交接期间，L1 `exec` 保留管道，只有它能回收子进程。L2 处理控制请求，调用 L1 `store` 发布交接记录，再把原有 future 交给任务槽。前端只接收值，不接触进程句柄。

`hanu_provider` 只导入 `std` 和 `hanu_model`。`zig build test-dag` 用该模块的实际导入表编译反例：导入 `hanu_store`、`config` 或用相对路径越出 `src/provider` 都必须失败。模块内，目录 GET 和模型请求共用 HTTP 原语，彼此不依赖。

<a id="performance-exception"></a>
## 性能例外

`L1 exec/sink.zig` 是唯一获批的例外（`KEEP(perf-exemption)`）。前台 Bash 的输出通过一条管道直接读入预览环。后台任务用 `exec/archive.zig` 读取输出，不分配预览环。流式预览和被截断的模型输出共用同一个采集器。[§6.1](6-invariants.md#61-resource-limits) 只限制其 payload，不限制每次调用的全部内存。

`L3 tui` 使用 `frame.reset(.retain_capacity)` 或按宽度缓存折行时不需要例外。
