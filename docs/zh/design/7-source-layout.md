<a id="7-source-layout"></a>
# 7. 源码布局

源码和测试位置见[目录结构](../../../AGENTS.md#layout)，模块所有权和允许的导入见[§1](1-layers.md)。

Messages 编解码器位于 `src/provider/messages.zig`。

`src/config/auth.zig` 负责解析网关密钥并标明来源。 `src/config/credentials.zig` 核对保存的密钥是否与所选网关匹配，并准备要交给 `src/config/files.zig` 批量写入的内容。

`config`、`hanu_store` 和 `hanu_exec` 都通过 `src/ownership.zig` 核对已打开文件或目录的所有者。

`src/store/inventory.zig` 遍历会话并逐批校验日志。`src/store/stats.zig` 管理每日统计缓存，按时间范围汇总用量。`src/runtime/engine.zig` 导出这两个模块的接口。L3 确定私有缓存目录并读取当前时间。
