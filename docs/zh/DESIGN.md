[English](../en/DESIGN.md) | **简体中文**

<a id="hanu-architecture-and-design"></a>
# Hanu 架构与设计

| 小节 | 文件 | 范围 |
|---|---|---|
| §0 | [0-philosophy.md](design/0-philosophy.md) | 功能准入与设计规则 |
| §1 | [1-layers.md](design/1-layers.md) | 模块依赖与禁止导入 |
| §2 | [2-model.md](design/2-model.md) | 事件树、上下文编辑、提示词与计量 |
| §3 | [3-dataplanes.md](design/3-dataplanes.md) | 存储、提供方、Bash 与 MCP |
| §4 | [4-runtime.md](design/4-runtime.md) | 轮次所有权、取消、Steering 与限额 |
| §5.1 | [5.1-config.md](design/5.1-config.md) | 配置、命名服务商、命令与模型目录 |
| §5.2 | [5.2-tui.md](design/5.2-tui.md) | 终端交互与会话切换 |
| §5.3 | [5.3-herdr.md](design/5.3-herdr.md) | 终端协议、无界面事件与退出码 |
| §6 | [6-invariants.md](design/6-invariants.md) | 资源上限、故障与恢复规则 |
| §7 | [7-source-layout.md](design/7-source-layout.md) | 源码布局 |
| §8 | [8-future.md](design/8-future.md) | M4 的插件、Hooks 与 RPC 设想 |

## 评审草案（非现行契约）

- [反馈与递归自改进（RFC v2）](rfc/feedback-rsi-v2.md)
