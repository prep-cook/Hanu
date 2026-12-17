<a id="7-source-layout"></a>
# 7. 源码布局

源码和测试位置见[目录结构](../../../AGENTS.md#layout)，模块所有权和允许的导入见[§1](1-layers.md)。

Messages 编解码器位于 `src/provider/messages.zig`。

`src/config/auth.zig` 负责解析网关密钥并标明来源。 `src/config/credentials.zig` 核对保存的密钥是否与所选网关匹配，并准备要交给 `src/config/files.zig` 批量写入的内容。
