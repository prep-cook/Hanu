<a id="8-proposed-extensions-m4"></a>
# 8. 拟议扩展（M4）

V0–V1 禁止投机的空接口和未使用的配置键。M4 拟通过 L3 的 `hanu_ext` 扩展现有边界：

- 插件将 Skill 与 CLI 或 MCP 组合。绝不内嵌 JS/Lua/WASM VM。
- Hooks 默认是异步只读的 `Observer`。它绝不阻塞运行时。并发上限为 `4`，并在 `10 s` 后超时。
- 同步 `pre_turn_inject` 和 `pre_exec_gate` 需要显式 opt-in，并有硬性 `3 s` 超时。将 `pre_turn_inject` 持久化到 `EventTree`，以保证回退确定性。
- 外部编排和 ACP 复用 L2 的 `Command / DomainEvent` 协议进行 RPC。
