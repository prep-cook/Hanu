//! Traditional Chinese, Taiwan wording.

const Strings = @import("../i18n.zig").Strings;

pub const strings: Strings = .{
    .group = .{ .session = "工作階段", .settings = "模型與設定", .view = "檢視", .help = "說明" },
    .popup_keys = .{ "↑/↓ 選擇", "Tab 自動完成", "Enter 執行", "Esc 關閉" },
    .about = .{
        .clear = "回到空白對話",
        .rewind = "回到較早的回合",
        .branch = "建立分支",
        .@"resume" = "在此切換至其他工作階段",
        .rename = "命名此工作階段",
        .segment = "開始新的提供者區段",
        .cancel = "停止目前的回合",
        .@"ack-effects" = "檢查副作用後解鎖",
        .theme = "切換色彩主題",
        .retry = "設定或查看自動重試",
        .context = "模型看到的內容",
        .compact = "要求模型壓縮上下文",
        .usage = "費用與 token：此工作階段、此機器",
        .cost = "與 /usage 相同",
        .logs = "選擇 Bash 呼叫",
        .copy = "複製上一個回答",
        .pager = "在分頁器中開啟輸出",
        .image = "預覽本機圖片",
        .bg = "列出或取消背景工作",
        .help = "按鍵與命令",
        .skill = "使用 Skill",
        .exit = "結束 Hanu",
    },
    .help_title = "說明 · Hanu",
    .help = "/retry [on|off|status] · /clear · /skill NAME (Tab) · /theme [main|moon|dawn|mist] 或 /theme NAME (Tab) · /help\n" ++
        "/rewind [ID] · /branch NAME [ID] · /context · /compact [FOCUS] · /segment · /image PATH\n" ++
        "/resume：輸入即可搜尋 · Enter 恢復 · Space 預覽 · Ctrl+R 重新命名 · Ctrl+A 所有專案 · Ctrl+B 目前分支 · Ctrl+W 所有工作樹 · Esc 清除/關閉 · /rename [NAME]\n" ++
        "/usage 或 /cost：Session、Agents（此工作階段的工作者）與 Stats（此機器） · ←/→ 或 Tab 切換 · ↑/↓ 捲動 · r 重新整理 Agents，Stats 中為全部時間/7d/30d · Esc 關閉\n" ++
        "/rewind、/branch 與 /clear：工作區檔案與 Git 不會還原。\n" ++
        "/ack-effects 確認命令造成的影響後，再解鎖工作階段；不會重新執行命令\n" ++
        "Advisor：/bg [ls|cancel ID|cancel all] · /pager bg-ID 開啟背景封存檔\n" ++
        "/logs 選擇 Bash 呼叫 · /pager 目前的呼叫 · Ctrl+P 日誌或選擇器 · c 命令 · b 呼叫\n" ++
        "日誌：f 僅顯示問題 · / 篩選 #、命令、保留的輸出 · b/Esc 從分頁器返回 · q 關閉\n" ++
        "Ctrl+O 對話記錄（在空白草稿中按 PgUp/Home） · Ctrl+T 切換顯示思考 · Alt/Shift+Enter 換行\n" ++
        "Ctrl+T 進度：1-9 跳至指定項目 · Enter 開啟 · o 跟隨 · [ ] 上一個/下一個 · Esc 返回\n" ++
        "/context：依大小遞減排列 · r 依檔案順序 · Enter 開啟列 · i 原始檔案 · y 複製檔案 · Esc 返回\n" ++
        "Up/Down 逐行移動，在首尾行切換輸入紀錄 · Ctrl+A/E 行首/行尾 · Ctrl+U/K 刪除至行首/行尾\n" ++
        "Ctrl+R 搜尋輸入紀錄：輸入可縮小範圍 · Ctrl+R/↑ 較舊 · Enter 編輯 · Esc/Ctrl+G 保留草稿\n" ++
        "貼上 20+ 行或 2 KiB 的內容會顯示為 [pasted N lines] 或 [pasted N KiB]；仍完整送出\n" ++
        "Alt+↑ 於空白編輯器：編輯最新的佇列輸入 · Esc/Ctrl+C 在忙碌時暫停未送出的輸入\n" ++
        "傳送訊息即可依序繼續（先處理暫停的輸入）；結束時不會儲存\n" ++
        "Ctrl/Alt+Left/Right 或 Alt+B/F 依字詞移動 · Ctrl+W 或 Alt+Backspace 刪除字詞\n" ++
        "Ctrl+Y 取回由 Ctrl+U/K/W 刪除的文字 · Alt+Y 換成先前刪除的文字 · Ctrl+_ 或 Ctrl+/ 復原\n" ++
        "/copy [code|bash] · 在 Ctrl+O 中：拖曳複製 · 按兩下選取字詞 · 按三下選取整行 · Ctrl+click 開啟連結\n" ++
        "/ 列出命令：↑/↓ 選擇 · Tab 自動完成 · Enter 執行 · Esc 關閉 · /exit 結束\n" ++
        "分頁器、上下文與說明：/ 尋找（智慧大小寫） · Enter 尋找 · n/N 下一個/上一個 · Esc 取消\n" ++
        "y 複製選取範圍或已載入的文字 · Esc/q 關閉",
    .viewer = .{
        .copy = "y 複製",
        .find = "/ 尋找",
        .next = "n/N 下一個/上一個",
        .wheel = "滾輪",
        .close = "Esc/q 關閉",
        .enter_find = "Enter 尋找",
        .cancel = "Esc 取消",
        .match = "符合",
        .wrapped = "已繞回",
        .missing = "找不到",
        .quit = "q 關閉",
    },
    .activity = .{
        .ran_one = "執行了 N 個 shell 命令",
        .ran_many = "執行了 N 個 shell 命令",
        .running_one = "正在執行 N 個 shell 命令",
        .running_many = "正在執行 N 個 shell 命令",
        .failed = "N 個失敗",
        .expand = "ctrl+o 展開",
        .stop_task = "停止任務",
        .stopped = "已停止",
        .cancel_failed = "取消失敗",
        .already_finished = "已結束",
    },
};
