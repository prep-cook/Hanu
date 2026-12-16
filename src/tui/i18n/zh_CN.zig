//! Simplified Chinese, mainland wording.

const Strings = @import("../i18n.zig").Strings;

pub const strings: Strings = .{
    .group = .{ .session = "会话", .settings = "模型与设置", .view = "视图", .help = "帮助" },
    .popup_keys = .{ "↑/↓ 选择", "Tab 补全", "Enter 执行", "Esc 关闭" },
    .about = .{
        .clear = "回到空白对话",
        .rewind = "回到较早的轮次",
        .branch = "创建分支",
        .@"resume" = "在此切换到其他会话",
        .rename = "命名此会话",
        .segment = "开始新的提供方分段",
        .cancel = "停止当前轮次",
        .@"ack-effects" = "检查副作用后解锁",
        .theme = "切换颜色主题",
        .retry = "设置或查看自动重试",
        .context = "模型看到的内容",
        .compact = "要求模型压缩上下文",
        .usage = "费用与 token：此会话、此机器",
        .cost = "与 /usage 相同",
        .logs = "选择 Bash 调用",
        .copy = "复制上一条回答",
        .pager = "在分页器中打开输出",
        .image = "预览本地图片",
        .bg = "列出或取消后台任务",
        .help = "按键与命令",
        .skill = "使用 Skill",
        .exit = "退出 Hanu",
    },
    .help_title = "帮助 · Hanu",
    .help = "/retry [on|off|status] · /clear · /skill NAME (Tab) · /theme [main|moon|dawn|mist] 或 /theme NAME (Tab) · /help\n" ++
        "/rewind [ID] · /branch NAME [ID] · /context · /compact [FOCUS] · /segment · /image PATH\n" ++
        "/resume：输入即可搜索 · Enter 恢复 · Space 预览 · Ctrl+R 重命名 · Ctrl+A 所有项目 · Ctrl+B 当前分支 · Ctrl+W 所有工作树 · Esc 清除/关闭 · /rename [NAME]\n" ++
        "/usage 或 /cost：Session、Agents（此会话的工作者）与 Stats（此机器） · ←/→ 或 Tab 切换 · ↑/↓ 滚动 · r 刷新 Agents，Stats 中为全部时间/7d/30d · Esc 关闭\n" ++
        "/rewind、/branch 与 /clear：工作区文件与 Git 不会还原。\n" ++
        "/ack-effects 核实命令造成的影响后再解锁会话；不会重新执行命令\n" ++
        "Advisor：/bg [ls|cancel ID|cancel all] · /pager bg-ID 打开后台归档\n" ++
        "/logs 选择 Bash 调用 · /pager 当前调用 · Ctrl+P 日志或选择器 · c 命令 · b 调用\n" ++
        "日志：f 仅显示问题 · / 筛选 #、命令、保留的输出 · b/Esc 从分页器返回 · q 关闭\n" ++
        "Ctrl+O 对话记录（在空白草稿中按 PgUp/Home） · Ctrl+T 切换显示思考 · Alt/Shift+Enter 换行\n" ++
        "Ctrl+T 进度：1-9 跳转 · Enter 打开 · o 跟随 · [ ] 上一个/下一个 · Esc 返回\n" ++
        "/context：按大小降序排列 · r 按文件顺序 · Enter 打开行 · i 原始文件 · y 复制文件 · Esc 返回\n" ++
        "Up/Down 逐行移动，在首尾行切换输入历史 · Ctrl+A/E 行首/行尾 · Ctrl+U/K 删除至行首/行尾\n" ++
        "Ctrl+R 搜索输入历史：输入可缩小范围 · Ctrl+R/↑ 更早 · Enter 编辑 · Esc/Ctrl+G 保留草稿\n" ++
        "粘贴 20+ 行或 2 KiB 的内容显示为 [pasted N lines] 或 [pasted N KiB]；仍完整发送\n" ++
        "Alt+↑ 在空白编辑器中：编辑最新的队列输入 · Esc/Ctrl+C 在忙碌时暂停未发送的输入\n" ++
        "发送消息以按顺序继续（先处理暂停的输入）；退出时不会保存\n" ++
        "Ctrl/Alt+Left/Right 或 Alt+B/F 按词移动 · Ctrl+W 或 Alt+Backspace 删除词\n" ++
        "Ctrl+Y 取回由 Ctrl+U/K/W 删除的文本 · Alt+Y 换成之前删除的文本 · Ctrl+_ 或 Ctrl+/ 撤销\n" ++
        "/copy [code|bash] · 在 Ctrl+O 中：拖动复制 · 双击字词 · 三击整行 · Ctrl+click 打开链接\n" ++
        "/ 列出命令：↑/↓ 选择 · Tab 补全 · Enter 执行 · Esc 关闭 · /exit 退出\n" ++
        "分页器、上下文与帮助：/ 查找（智能大小写） · Enter 查找 · n/N 下一个/上一个 · Esc 取消\n" ++
        "y 复制选区或已加载的文本 · Esc/q 关闭",
    .viewer = .{
        .copy = "y 复制",
        .find = "/ 查找",
        .next = "n/N 下一个/上一个",
        .wheel = "滚轮",
        .close = "Esc/q 关闭",
        .enter_find = "Enter 查找",
        .cancel = "Esc 取消",
        .match = "匹配",
        .wrapped = "已绕回",
        .missing = "未找到",
        .quit = "q 关闭",
    },
    .activity = .{
        .ran_one = "执行了 N 个 shell 命令",
        .ran_many = "执行了 N 个 shell 命令",
        .running_one = "正在执行 N 个 shell 命令",
        .running_many = "正在执行 N 个 shell 命令",
        .failed = "N 个失败",
        .expand = "ctrl+o 展开",
        .stop_task = "停止任务",
        .stopped = "已停止",
        .cancel_failed = "取消失败",
        .already_finished = "已结束",
    },
};
