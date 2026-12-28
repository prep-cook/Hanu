//! Full-window `/fb` feedback target picker and single-line note form.
//! Receives an owned snapshot of selectable targets from `hanu_runtime` and
//! builds a `rt.FeedbackInput` for non-blocking submission on `Enter`.

const std = @import("std");
const v = @import("vaxis");
const m = @import("hanu_model");
const rt = @import("hanu_runtime");
const uf = m.user_feedback;
const theme = @import("../theme.zig");
const kit = @import("../ui.zig");
const i18n = @import("../i18n.zig");
const Doc = @import("../render_text.zig");
const View = @import("../view.zig");
const ListCursor = @import("../list_cursor.zig");
const LineInput = @import("../line_input.zig").LineInput;
const Selection = @import("../selection.zig");
const Picker = @import("picker.zig");
const Viewer = @import("text_viewer.zig");
const A = std.mem.Allocator;

const FeedbackPicker = @This();
const Note = LineInput(uf.max_note_bytes);
const ratings = std.enums.values(uf.Rating);
const kinds = std.enums.values(uf.Kind);

pub const Focus = enum { target, note };
pub const Action = enum { none, cancel, submit };

arena: std.heap.ArenaAllocator,
choices: []const rt.FeedbackTargetChoice = &.{},
picker: Picker = .{},
rating: uf.Rating = .note,
kind: uf.Kind = .unknown,
note: Note = .{},
focus: Focus = .target,
notice_len: usize = 0,
notice_buf: [160]u8 = undefined,

/// Deep-copy `choices` into an owned arena; index 0 is pre-selected.
pub fn init(gpa: A, choices: []const rt.FeedbackTargetChoice) !FeedbackPicker {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const copy = try a.alloc(rt.FeedbackTargetChoice, choices.len);
    for (choices, copy) |src, *dst| {
        dst.* = .{
            .label = try a.dupe(u8, src.label),
            .live = src.live,
            .target_type = src.target_type,
            .node_id = src.node_id,
            .start_node = src.start_node,
            .end_node = src.end_node,
            .call_id = if (src.call_id) |cid| try a.dupe(u8, cid) else null,
        };
    }
    return .{ .arena = arena, .choices = copy };
}

pub fn deinit(p: *FeedbackPicker) void {
    p.arena.deinit();
}

pub fn notice(p: *const FeedbackPicker) []const u8 {
    return p.notice_buf[0..p.notice_len];
}

pub fn setNotice(p: *FeedbackPicker, text: []const u8) void {
    const end = m.utf8PrefixEnd(text, p.notice_buf.len);
    @memcpy(p.notice_buf[0..end], text[0..end]);
    p.notice_len = end;
}

pub fn clearNotice(p: *FeedbackPicker) void {
    p.notice_len = 0;
}

pub fn scroll(p: *FeedbackPicker, by: i64) void {
    p.clearNotice();
    p.picker.move(p.choices.len, by);
}

pub fn chosen(p: *const FeedbackPicker) ?rt.FeedbackTargetChoice {
    if (p.choices.len == 0) return null;
    return p.choices[@min(p.picker.selected, p.choices.len - 1)];
}

/// Build a `rt.FeedbackInput` allocated in `a` from the current form state.
pub fn request(p: *const FeedbackPicker, a: A) !rt.FeedbackInput {
    const choice = p.chosen() orelse return error.InvalidTarget;
    const trimmed = std.mem.trim(u8, p.note.text(), " \t\r\n");
    return .{
        .source = .human,
        .rating = p.rating,
        .kind = p.kind,
        .note = if (trimmed.len == 0) null else try a.dupe(u8, trimmed),
        .target_type = choice.target_type,
        .node_id = choice.node_id,
        .start_node = choice.start_node,
        .end_node = choice.end_node,
        .call_id = if (choice.call_id) |cid| try a.dupe(u8, cid) else null,
    };
}

fn cycleEnum(comptime E: type, current: E, back: bool) E {
    const vals = std.enums.values(E);
    const idx = ListCursor.cycle(@backingInt(current), vals.len, back);
    return vals[idx];
}

fn pasteNote(p: *FeedbackPicker, k: v.Key, words: *const i18n.Strings.Feedback) void {
    var one: [4]u8 = undefined;
    const raw = Note.keyText(k, &one) orelse return;
    var cleaned: [uf.max_note_bytes]u8 = undefined;
    var out_len: usize = 0;
    const utf = std.unicode.Utf8View.init(raw) catch {
        p.setNotice(words.note_invalid);
        return;
    };
    var it = utf.iterator();
    while (it.nextCodepointSlice()) |slice| {
        const cp = std.unicode.utf8Decode(slice) catch {
            p.setNotice(words.note_invalid);
            return;
        };
        if (cp == '\n' or cp == '\r' or cp == '\t') {
            if (out_len + 1 > uf.max_note_bytes - p.note.len) {
                p.setNotice(words.note_too_long);
                return;
            }
            cleaned[out_len] = ' ';
            out_len += 1;
            continue;
        }
        if (m.isControlOrLineBreak(cp)) continue;
        if (out_len + slice.len > uf.max_note_bytes - p.note.len) {
            p.setNotice(words.note_too_long);
            return;
        }
        @memcpy(cleaned[out_len..][0..slice.len], slice);
        out_len += slice.len;
    }
    if (out_len != 0) _ = p.note.insert(cleaned[0..out_len]);
}

pub fn key(p: *FeedbackPicker, k: v.Key, pasted: bool, words: *const i18n.Strings.Feedback) Action {
    p.clearNotice();
    if (pasted) {
        if (p.focus == .note) p.pasteNote(k, words);
        return .none;
    }
    if (k.codepoint == v.Key.escape or k.matchExact('c', .{ .ctrl = true })) return .cancel;
    if (k.matchExact(v.Key.enter, .{})) return if (p.choices.len != 0) .submit else .none;
    if (k.matchExact(v.Key.tab, .{}) or k.matchExact(v.Key.tab, .{ .shift = true })) {
        p.focus = if (p.focus == .target) .note else .target;
        return .none;
    }
    if (k.matchExact(v.Key.up, .{}) or k.matchExact(v.Key.down, .{})) {
        p.picker.move(p.choices.len, if (k.codepoint == v.Key.up) -1 else 1);
        return .none;
    }
    switch (p.focus) {
        .target => {
            if (!k.matchExact(k.codepoint, .{})) return .none;
            switch (k.codepoint) {
                'q' => return .cancel,
                v.Key.left => p.rating = cycleEnum(uf.Rating, p.rating, true),
                v.Key.right => p.rating = cycleEnum(uf.Rating, p.rating, false),
                '+' => p.rating = .up,
                '-' => p.rating = .down,
                'n' => p.rating = .note,
                '[' => p.kind = cycleEnum(uf.Kind, p.kind, true),
                ']' => p.kind = cycleEnum(uf.Kind, p.kind, false),
                '/', 'i' => p.focus = .note,
                else => _ = p.picker.navigate(p.choices.len, k.codepoint),
            }
        },
        .note => {
            if (k.matchExact(v.Key.left, .{}) or k.matchExact('b', .{ .ctrl = true })) {
                p.note.step(false);
            } else if (k.matchExact(v.Key.right, .{}) or k.matchExact('f', .{ .ctrl = true })) {
                p.note.step(true);
            } else if (k.matchExact(v.Key.home, .{}) or k.matchExact('a', .{ .ctrl = true })) {
                p.note.cursor = 0;
            } else if (k.matchExact(v.Key.end, .{}) or k.matchExact('e', .{ .ctrl = true })) {
                p.note.cursor = p.note.len;
            } else if (k.matchExact(v.Key.backspace, .{})) {
                p.note.remove(true);
            } else if (k.matchExact(v.Key.delete, .{})) {
                p.note.remove(false);
            } else if (k.matchExact('u', .{ .ctrl = true })) {
                p.note.len = 0;
                p.note.cursor = 0;
            } else if (!k.mods.ctrl and !k.mods.alt and !k.mods.super) {
                var one: [4]u8 = undefined;
                if (Note.keyText(k, &one)) |bytes| {
                    if (!p.note.insert(bytes) and bytes.len > uf.max_note_bytes - p.note.len) {
                        p.setNotice(words.note_too_long);
                    }
                }
            }
        },
    }
    return .none;
}

pub fn render(p: *FeedbackPicker, ui: *View, frame: A, win: v.Window, pal: *const theme.Palette) !void {
    const words = &i18n.of(ui.lang).feedback;
    const n = p.choices.len;
    p.picker.selected = @min(p.picker.selected, n -| 1);
    const badge = try frame.print("{d}/{d}", .{ if (n == 0) @as(usize, 0) else p.picker.selected + 1, n });
    if (!Viewer.begin(&p.picker.selection, win, pal, words.title, badge)) return;

    const margin = kit.marginAt(win.width);
    const inner = kit.panel(win);
    const x0 = kit.lead(win.width);
    const footer_y: u16 = win.height - 1;

    if (win.height < 6) {
        const y: u16 = if (win.height > 1) 1 else 0;
        _ = pal.write(inner, y, x0, try kit.cut(frame, words.small, inner.width -| x0), .{ .fg = pal.warning });
        if (win.height >= 3) {
            _ = kit.Footer.init(pal, win, footer_y, ui.ui.hits, v.Key.escape, words.cancel);
        }
        return;
    }

    const has_notice = p.notice_len != 0;
    const notice_y: u16 = footer_y - 1;
    const note_y: u16 = footer_y - 1 - @as(u16, @intFromBool(has_notice));
    const meta_y: u16 = note_y - 1;
    const list_top: u16 = if (win.height >= 4) 2 else 1;
    const has_rule = meta_y > list_top + 2;
    const rule_y: u16 = if (has_rule) meta_y - 1 else meta_y;
    const list_h: u16 = rule_y -| list_top;

    if (list_h != 0) {
        p.picker.list.page = list_h;
        p.picker.sync(n);
        const port: Selection.Viewport = .{
            .width = win.width,
            .y = list_top,
            .height = list_h,
            .total = n,
            .top = p.picker.list.top,
            .x = 0,
            .inset = margin,
        };
        const rows = theme.strip(win, 0, port.cols());
        if (n == 0) {
            _ = kit.dim(pal, rows, list_top, x0, try kit.cut(frame, words.empty, rows.width -| x0));
        } else {
            for (port.top..@min(n, port.top + list_h)) |i| {
                const y: u16 = list_top + @as(u16, @intCast(i - port.top));
                const active = i == p.picker.selected;
                const bg = kit.listRow(pal, rows, y, active, .default);
                const row = theme.strip(rows, kit.item_x, rows.width -| kit.item_x);
                const choice = p.choices[i];
                const type_word = words.target_types[@backingInt(choice.target_type)];
                const tag = if (choice.live)
                    try frame.print("[{s} {s}]", .{ words.live, type_word })
                else
                    try frame.print("[{s}]", .{type_word});
                const tag_style: v.Style = .{
                    .fg = if (choice.live) pal.warning else if (active) pal.accent else pal.muted,
                    .bg = bg,
                    .bold = choice.live or active,
                };
                var x = pal.write(row, y, 0, tag, tag_style);
                if (choice.start_node != null and choice.end_node != null) {
                    const span = try frame.print(" #{d}..#{d}", .{ choice.start_node.?, choice.end_node.? });
                    x = pal.write(row, y, x, span, .{ .fg = pal.muted, .bg = bg });
                } else if (choice.node_id) |nid| {
                    const ref = try frame.print(" #{d}", .{nid});
                    x = pal.write(row, y, x, ref, .{ .fg = pal.muted, .bg = bg });
                }
                const label = try Doc.single(frame, choice.label);
                if (x + 1 < row.width and label.len != 0) {
                    const text_style: v.Style = .{ .fg = if (active) pal.text else pal.subtle, .bg = bg, .bold = active };
                    _ = pal.write(row, y, x + 1, try kit.cut(frame, label, row.width -| (x + 1)), text_style);
                }
                if (ui.ui.hits) |hits| {
                    hits.add(rows, y, 0, rows.width, .{ .codepoint = 0 }, .{ .id = i, .control = .item, .arg = @intCast(i) });
                }
            }
        }
        p.picker.selection.place(port);
        p.picker.selection.paint(pal, win, &p.picker);
    }

    if (has_rule) kit.rule(pal, win, rule_y, pal.border, &.{});

    // Rating & kind selector row.
    try renderMetaRow(p, frame, inner, meta_y, x0, pal, words);

    // Single-line note input row.
    try renderNoteRow(p, frame, win, inner, note_y, x0, pal, words);

    // Optional refusal notice row.
    if (has_notice) {
        const msg = try kit.cut(frame, try Doc.single(frame, p.notice()), inner.width -| x0);
        _ = pal.write(inner, notice_y, x0, msg, .{ .fg = pal.warning });
    }

    // Footer hints.
    var f = kit.Footer.init(pal, win, footer_y, ui.ui.hits, v.Key.escape, words.cancel);
    if (!has_notice and ui.feedback.items.len != 0) return Viewer.message(frame, &f, ui.feedback.items);
    if (n != 0) f.key(v.Key.enter, words.submit);
    f.key(v.Key.tab, if (p.focus == .target) words.focus_note else words.focus_target);
    f.vertical(words.move);
    if (p.focus == .target) {
        f.group(words.rate, &.{ .{ .start = 0, .end = 1, .cp = v.Key.left }, .{ .start = 2, .cp = v.Key.right } });
        f.brackets(words.cycle_kind);
    }
}

fn renderMetaRow(p: *const FeedbackPicker, frame: A, inner: v.Window, y: u16, x0: u16, pal: *const theme.Palette, words: *const i18n.Strings.Feedback) !void {
    const label_style: v.Style = .{ .fg = pal.subtle };
    var x = pal.write(inner, y, x0, try frame.print("{s}:", .{words.rating}), label_style);
    for (ratings) |r| {
        const chosen_r = r == p.rating;
        const word = words.ratings[@backingInt(r)];
        const text = if (chosen_r) try frame.print("[{s}]", .{word}) else word;
        if (x + 1 + theme.width(text) > inner.width) break;
        x = pal.write(inner, y, x + 1, text, .{ .fg = if (chosen_r) pal.focus else pal.muted, .bold = chosen_r });
    }
    const kind_prefix = try frame.print("{s}:", .{words.kind});
    const sep_w = theme.width(kit.glyph.sep);
    if (x + sep_w + theme.width(kind_prefix) + 4 >= inner.width) return;
    x = kit.separator(pal, inner, y, x, .default);
    x = pal.write(inner, y, x, kind_prefix, label_style);

    // Measure whether all kinds fit on the row; otherwise show `[selected] (i/N)`.
    var all_w: u16 = 0;
    for (kinds) |k| {
        const word = words.kinds[@backingInt(k)];
        all_w +|= 1 + theme.width(word) + @as(u16, if (k == p.kind) 2 else 0);
    }
    if (all_w <= inner.width -| x) {
        for (kinds) |k| {
            const chosen_k = k == p.kind;
            const word = words.kinds[@backingInt(k)];
            const text = if (chosen_k) try frame.print("[{s}]", .{word}) else word;
            x = pal.write(inner, y, x + 1, text, .{ .fg = if (chosen_k) pal.focus else pal.muted, .bold = chosen_k });
        }
    } else {
        const compact = try frame.print("[{s}] ({d}/{d})", .{ words.kinds[@backingInt(p.kind)], @backingInt(p.kind) + 1, kinds.len });
        _ = pal.write(inner, y, x + 1, try kit.cut(frame, compact, inner.width -| (x + 1)), .{ .fg = pal.focus, .bold = true });
    }
}

fn renderNoteRow(p: *const FeedbackPicker, frame: A, win: v.Window, inner: v.Window, y: u16, x0: u16, pal: *const theme.Palette, words: *const i18n.Strings.Feedback) !void {
    const active = p.focus == .note;
    const label_style: v.Style = .{ .fg = if (active) pal.focus else pal.subtle, .bold = active };
    const x = pal.write(inner, y, x0, try frame.print("{s}:", .{words.note}), label_style);
    const field_x = x + 1;
    const count_text = try frame.print("{d}/{d}", .{ p.note.len, uf.max_note_bytes });
    const count_style: v.Style = .{ .fg = if (p.note.len >= uf.max_note_bytes - 64) pal.warning else pal.muted };
    const count_left = kit.flushRight(pal, inner, y, count_text, count_style, field_x + 8);
    const field_end = if (count_left) |left| left -| 1 else inner.width;
    const field_w = field_end -| field_x;
    if (field_w == 0) return;

    const field = theme.strip(inner, field_x, field_w);
    if (p.note.len == 0 and !active) {
        _ = pal.write(field, y, 0, try kit.cut(frame, words.note_placeholder, field_w), .{ .fg = pal.muted });
        return;
    }
    const shown = if (active) p.note.visible(field_w) else p.note.text();
    _ = pal.write(field, y, 0, if (active) shown else try kit.cut(frame, shown, field_w), .{ .fg = pal.text });
    if (active) {
        const start_byte = p.note.len - shown.len;
        const before = p.note.text()[start_byte..p.note.cursor];
        const col = theme.width(before);
        win.showCursor(@min(win.width -| 1, field_x +| col), y);
    }
}

test "feedback picker pre-selects index 0, switches target/rating/kind/note, and builds FeedbackInput" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const words = &i18n.of(.en).feedback;

    const choices = [_]rt.FeedbackTargetChoice{
        .{ .label = "live command", .live = true, .target_type = .tool_call, .call_id = "call-1" },
        .{ .label = "first task", .target_type = .episode, .start_node = 1, .end_node = 5 },
        .{ .label = "Hanu (host)", .target_type = .host },
    };
    var p = try FeedbackPicker.init(t.allocator, &choices);
    defer p.deinit();

    // Index 0 pre-selected, neutral defaults.
    try t.expectEqual(@as(usize, 0), p.picker.selected);
    try t.expectEqual(uf.Rating.note, p.rating);
    try t.expectEqual(uf.Kind.unknown, p.kind);

    // Down switches to task #1..#5; '+' sets rating .up; ']' sets kind .model.
    try t.expectEqual(Action.none, p.key(.{ .codepoint = v.Key.down }, false, words));
    try t.expectEqual(@as(usize, 1), p.picker.selected);
    try t.expectEqual(Action.none, p.key(.{ .codepoint = '+' }, false, words));
    try t.expectEqual(uf.Rating.up, p.rating);
    try t.expectEqual(Action.none, p.key(.{ .codepoint = '-' }, false, words));
    try t.expectEqual(uf.Rating.down, p.rating);
    try t.expectEqual(Action.none, p.key(.{ .codepoint = ']' }, false, words));
    try t.expectEqual(uf.Kind.model, p.kind);

    // Tab focuses note, typing inserts into LineInput, Enter submits.
    try t.expectEqual(Action.none, p.key(.{ .codepoint = v.Key.tab }, false, words));
    try t.expectEqual(Focus.note, p.focus);
    for ("bad answer") |ch| {
        try t.expectEqual(Action.none, p.key(.{ .codepoint = ch }, false, words));
    }
    try t.expectEqualStrings("bad answer", p.note.text());
    try t.expectEqual(Action.submit, p.key(.{ .codepoint = v.Key.enter }, false, words));

    const req = try p.request(a);
    try t.expectEqual(uf.Rating.down, req.rating);
    try t.expectEqual(uf.Kind.model, req.kind);
    try t.expectEqualStrings("bad answer", req.note.?);
    try t.expectEqual(uf.TargetType.episode, req.target_type.?);
    try t.expectEqual(@as(?u64, 1), req.start_node);
    try t.expectEqual(@as(?u64, 5), req.end_node);

    // Esc cancels.
    try t.expectEqual(Action.cancel, p.key(.{ .codepoint = v.Key.escape }, false, words));
}

test "feedback picker enforces 1024-byte note limit and renders safely across widths and languages" {
    const t = std.testing;
    var ar = std.heap.ArenaAllocator.init(t.allocator);
    defer ar.deinit();
    const a = ar.allocator();
    const words = &i18n.of(.en).feedback;

    const choices = [_]rt.FeedbackTargetChoice{
        .{ .label = "fix build\nscript", .live = true, .target_type = .episode },
        .{ .label = "sess-1", .target_type = .session },
    };
    var p = try FeedbackPicker.init(t.allocator, &choices);
    defer p.deinit();

    // Fill note to 1024 bytes, then verify extra byte or oversized paste is refused with notice.
    try t.expectEqual(Action.none, p.key(.{ .codepoint = v.Key.tab }, false, words));
    var big: [uf.max_note_bytes]u8 = @splat('a');
    p.note.set(&big);
    try t.expectEqual(@as(usize, uf.max_note_bytes), p.note.len);
    try t.expectEqual(Action.none, p.key(.{ .codepoint = 'z' }, false, words));
    try t.expectEqual(@as(usize, uf.max_note_bytes), p.note.len);
    try t.expectEqualStrings(words.note_too_long, p.notice());

    // Render cleanly across tiny, narrow, and wide screens in every language.
    var ui: View = .{ .a = t.allocator, .io = t.io, .host = "local", .model = "m", .effort = "low" };
    defer ui.deinit();
    for (std.enums.values(i18n.Language)) |lang| {
        ui.lang = lang;
        for ([_][2]u16{ .{ 12, 4 }, .{ 40, 8 }, .{ 80, 20 }, .{ 120, 30 } }) |sz| {
            const screen = try a.create(v.Screen);
            screen.* = try v.Screen.init(a, .{ .cols = sz[0], .rows = sz[1], .x_pixel = 0, .y_pixel = 0 });
            const win: v.Window = .{ .screen = screen, .width = sz[0], .height = sz[1], .x_off = 0, .y_off = 0, .parent_x_off = 0, .parent_y_off = 0 };
            try p.render(&ui, a, win, theme.palette(.main));
        }
    }
}
