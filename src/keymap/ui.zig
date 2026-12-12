//! What both hosts keep that the core knows nothing about, and the logic over it that must not differ between them: the
//! chord in progress, the buffer picker, the file picker, the prompt, the message in the status bar, and the quit guard.
//! A host translates its own keys into `Nav` and calls in; it draws the state however it likes.
//!
//! The file operations themselves are the core's (`editor.Runtime`): this only decides which one a key asks for, and
//! turns what the runtime reports (`Event`s) into a line of text.
const std = @import("std");
const editor = @import("editor");
const keymap = @import("root.zig");
const user_keys = @import("user_keys.zig");
const changed = keymap.changed;
const recent = @import("recent.zig");
const row_actions = @import("row_actions.zig");
const guards = @import("guards.zig");
const file_info = @import("file_info.zig");
const path_complete = @import("path_complete.zig");

/// What a host that listens (`docs/design-listen.md`) gives the keymap: plain functions, because the keymap knows nothing of sockets.
pub const ListenControl = struct {
    ctx: *anyopaque,
    /// Whether it listens now and who is attached; the names (joined with ", ") are written into `names`.
    status: *const fn (ctx: *anyopaque, names: []u8) keymap.status.Listener,
    /// Closes the connection of every peer and refuses new ones until `allow`; how many there were.
    drop: *const fn (ctx: *anyopaque) usize,
    /// Accepts connections again.
    allow: *const fn (ctx: *anyopaque) void,
    /// Stops listening: the socket is closed and removed.
    stop: *const fn (ctx: *anyopaque) void,
    /// What the user asked of a pending proposal of an agent (`id`, or the oldest when it is 0); the sentence to say, written into `out` (or a literal).
    review: *const fn (ctx: *anyopaque, rt: *editor.Runtime, what: Review, id: u32, out: []u8) []const u8,
    /// The oldest pending proposal as the lines of its diff (`@` header, `-` removed, `+` added), in `gpa`'s memory; null when none waits.
    diff: *const fn (ctx: *anyopaque, rt: *editor.Runtime, gpa: std.mem.Allocator) ?Diff,
};

/// A proposal's diff for the review: its id and the text (owned by the caller).
pub const Diff = struct { id: u32, text: []u8 };

/// What a proposal action asks.
pub const Review = enum { show, accept, reject };

pub const Ui = struct {
    /// The user's home folder as the host got it from its environment ("" when it has none): the global bar shows the root as `~/...` under it.
    home: []const u8 = "",
    chord: keymap.Chord = .{},
    /// Owns the leader tree built from the user's bindings (`applyBindings`); `chord.tree` points into it.
    keys_arena: ?std.heap.ArenaAllocator = null,
    picker: keymap.Picker = .{},
    files: keymap.FilePicker = .{},
    /// The fuzzy list: the command palette or quick open, and what its rows stand for.
    finder: keymap.Finder = .{},
    finder_kind: FinderKind = .palette,
    /// The palette's rows' bindings, quick open's paths (relative to the root), and search in files' hits, indexed by the rows' `value`.
    finder_bindings: std.ArrayList(keymap.Binding) = .empty,
    finder_paths: [][]u8 = &.{},
    finder_hits: []editor.SearchHit = &.{},
    /// The list of languages' own copy (`showLanguagesFrom`): every string owned, freed with the list. It stays while the health check of
    /// one language is shown, so Esc can build the list again.
    language_items: []editor.LanguageHealth = &.{},
    language_tools: editor.ToolHealth = .{},
    /// Which language's row the list goes back to when the health check is closed.
    language_row: usize = 0,
    /// The launch picker's own copy (`showLaunchPickerFrom`): every string owned, freed with the list.
    launch_items: editor.LaunchList = .{},
    /// The actions menu of the selected row of a list (`row_actions.zig`): while it is open it has the keys and is drawn instead of the list, which keeps its state.
    row_menu: row_actions.Menu = .{},
    /// The last list of places that was shown, kept (a copy, owned) so `Alt+K s l` can show it again: its hits and the title it had (without the `(first N)`).
    last_hits: ?editor.SearchHits = null,
    last_title: []u8 = &.{},
    prompt: keymap.Prompt = .{},
    /// The path suggestions under a path prompt (`path_complete`): the listing made from the text before the first Tab (kept all
    /// through a Tab cycle), the text it is the listing of (`live`, which follows each Tab), the text before the first Tab (`base`),
    /// how many Tabs in a row followed it, and for which prompt kind. Empty when no path prompt has a listing.
    path_listing: path_complete.Listing = .{},
    path_listing_live: std.ArrayList(u8) = .empty,
    path_listing_base: std.ArrayList(u8) = .empty,
    path_listing_kind: ?keymap.Prompt.Kind = null,
    path_tab_press: usize = 0,
    /// The hover box: how far it is scrolled (lines, clamped when it is laid out), whether the user dismissed this text, a hash of the
    /// text it was last laid out for (a new text shows again, from the top), whether it was shown at the last layout, and where (the
    /// host's cells and rows, for a click or the wheel over it).
    hover_scroll: usize = 0,
    hover_hidden: bool = false,
    hover_seen: u64 = 0,
    hover_visible: bool = false,
    hover_spot: keymap.hover.Spot = .{ .x = 0, .y = 0, .w = 0, .h = 0, .above = false },
    /// The host's clipboard, filled in at startup; empty, copies go nowhere and pastes find nothing.
    clipboard: keymap.Clipboard = .{},
    /// The host's direct keys, filled in at startup (`keymap.Shortcut`): the which-key list and the palette show them beside an action.
    shortcuts: []const keymap.Shortcut = &.{},
    /// The find bar's options, and the last text searched for (what Ctrl+F offers again).
    match_case: bool = false,
    whole_word: bool = false,
    regex: bool = false,
    last_query: std.ArrayList(u8) = .empty,
    /// The text replace in files is looking for: kept between its two prompts, empty otherwise.
    replace_query: std.ArrayList(u8) = .empty,
    /// Shown in the status bar in place of the position, until the next key.
    message: std.ArrayList(u8) = .empty,
    /// Quit was asked while there was unsaved work: asking again quits.
    /// The system's time zone, for the file browser's times (`loadZone`); null shows UTC.
    zone: ?std.tz.Tz = null,
    /// The question waiting for its one-key answer, if any (`guards.zig`): it has the keys and is drawn instead of every list.
    question: ?guards.Question = null,
    /// What follows the Save as a question opened.
    after_save_as: ?guards.Question = null,
    /// The buffers a quit in progress was told to discard.
    quit_discarded: std.ArrayList(editor.BufferId) = .empty,
    running: bool = true,
    /// The syntax colours the terminal editor draws with, and whether the host has any (the window does not: its colours are its own).
    syntax_style: keymap.SyntaxStyle = .{},
    syntax_supported: bool = false,
    /// The window editor sets it: the text size keys and chords do something (`takeFontRequest`). The terminal leaves it false and says its font is the terminal's.
    font_supported: bool = false,
    /// The window sets it: themes can be switched (`theme_pick`, `theme_reload`); the terminal leaves it false and says themes are the window's.
    theme_supported: bool = false,
    /// The names of the built-in themes the host has (`dark`, `light`), in the order the picker lists them; borrowed, the host keeps them alive.
    theme_builtins: []const []const u8 = &.{},
    /// The name of the theme in force, as the host last said (`setThemeCurrent`; owned; empty before the host says), marked in the picker and what a reload asks for.
    theme_current: []u8 = &.{},
    /// The theme a pick or a reload asked for, until the host takes it (`takeThemeRequest`; owned).
    theme_request: ?[]u8 = null,
    /// A text size change a chord or the palette asked for, until the host takes it (`takeFontRequest`).
    font_request: ?keymap.FontAction = null,
    /// The move mode, while it is on (`paneModal`).
    move: ?Move = null,
    /// The window editor sets it: it has terminal panes. The terminal leaves it false.
    terminal_supported: bool = false,
    /// What a chord, the palette or a pane command asked of the host's terminals, until it takes it (`takeTerminalRequest`).
    terminal_request: ?TerminalRequest = null,
    /// What the host listens with, when it does (`lcod --listen` in the terminal editor): the bar says who is attached, and two actions cut them off. Null in a host that
    /// does not listen, whose actions then say so.
    listen: ?ListenControl = null,
    /// The panes (split views): the tree of which view is drawn where (`keymap.panes`), made on the first `syncPanes`. The host says how big the place for
    /// the panes is (`setPaneArea`) and draws each of `placedPanes`; the core's views are what `syncPanes` follows.
    panes: ?keymap.panes.Layout = null,
    /// The host's own layout, when it does not use the terminal's cell tree (the window keeps its tiles): the pane actions and `syncPanes` go through it, and
    /// `panes`, `pane_area`, `placedPanes`, `focusPaneAt` and the seam functions (all of them cell geometry) are not used.
    pane_backend: ?keymap.panes.Backend = null,
    pane_area: keymap.panes.Rect = .{},
    /// The terminal's docks (`keymap.panes.DockState`); a host with its own layout (`pane_backend`) keeps its own and these are not used.
    docks: keymap.panes.DockState = .{},
    pane_gap: u32 = 1,
    /// What each dock holds: its tabs and the one shown. Which dock is open, and how big, is the layout's.
    dock_tabs: keymap.dock_tabs.Set = .{},
    /// The debug pane in the bottom dock (`debugSync`, `debugView`, `debugKey`): its section and cursor, the rows the core last gave, the version they were
    /// filled at, and what this Ui did to the dock (so it undoes only its own opening).
    debug_pane: keymap.debug_pane.Pane = .{},
    debug_panel: ?editor.DebugPanel = null,
    debug_seen: u64 = std.math.maxInt(u64),
    /// The diff pane in the right dock: its cursor, the diff it shows (made in `diff_arena`, again when the core's `diffVersion` moves) and the version it was made for.
    diff_pane: keymap.diff_pane.Pane = .{},
    diff_arena: ?std.heap.ArenaAllocator = null,
    diff_shown: ?editor.DiffView = null,
    diff_seen: u64 = std.math.maxInt(u64),
    /// The agent pane in the left dock: its prompt and scroll, the thread it shows (made in `agent_arena`, again when the core's `agentVersion` moves) and the
    /// version it was made for.
    agent_pane: keymap.agent_pane.Pane = .{},
    agent_arena: ?std.heap.ArenaAllocator = null,
    agent_shown: ?editor.AgentPanel = null,
    /// The proposal under review, which takes the place of the agent pane's thread: its id, its diff text (owned) and the row the diff is scrolled to. Null text: none.
    review_id: u32 = 0,
    review_text: ?[]u8 = null,
    review_scroll: usize = 0,
    /// `Alt+K i m` started the agent and waits for its models (`agentSync` opens the list).
    models_wait: bool = false,
    agent_seen: u64 = std.math.maxInt(u64),
    /// The core was told the pane is shown (`Command.debug_inspect` `panel`).
    debug_told: bool = false,
    /// The bottom dock was opened by `debugSync` when a session began (it is closed when the session ends, unless the user closed it first or it was open before).
    debug_opened: bool = false,
    debug_was_active: bool = false,
    /// The breakpoint (an index into the pane's list) whose condition or log message the open prompt is editing.
    debug_edit: usize = 0,
    /// How many rows the pane has in the dock (the host sets it when it lays the dock out): what the page keys move by. A host that lays out its own docks
    /// (the window) sets it; the terminal's `dockRows` is the same number.
    debug_rows: usize = 10,
    /// How many rows the right dock's diff pane shows (set by the host that draws it, for its page keys).
    diff_rows: usize = 10,
    /// The files tree (`filesSync`, `filesView`, `filesKey`): its model, how many rows the host shows (for the page keys), and the file the cursor last followed.
    tree: keymap.files_pane.Pane = .{},
    tree_rows: usize = 10,
    /// Where the window editor drew each dock's tabs and rows last frame (pixels), so a click can say which tab or row it hit. Left zero by the terminal editor.
    dock_geom: [3]DockGeom = @splat(.{}),
    tree_followed: ?[]u8 = null,
    /// What the open prompt of the tree is about (owned): the folder a new file goes in, or the path to move or delete.
    tree_target: ?[]u8 = null,
    /// The agent pane's size in characters, as a host with its own layout last measured it (the window sets it when it draws the pane; its keys wrap and page by it).
    agent_cols: usize = 40,
    agent_rows: usize = 10,
    /// Which side of the focused pane the next new pane goes on: set by the `Alt+W` mode and the split actions, `.right` for a split that came from
    /// the core's own command (the palette's "Split view").
    pane_split_dir: keymap.panes.Dir = .right,
    /// The view that had the focus at the last `syncPanes`: a new view goes beside it.
    pane_last_focus: ?editor.ViewId = null,
    /// The `Alt+W` mode is on: the next key is a pane command (`paneKey`).
    pane_mode: bool = false,
    /// The resize mode (`Alt+W s`, or the leader's `w s`): arrows move the focused pane's edges until Esc.
    pane_resize: bool = false,
    /// The docks mode (`Alt+W d`): letters show or hide a dock, step its tabs or send it elsewhere, until Esc. `dock_send` waits for the side after `o`.
    dock_mode: bool = false,
    /// The `Alt+B` mode.
    buffer_mode: bool = false,
    /// The buffers still to close of a "close all" or "close others", the next one last (`guards.closeNext`).
    close_queue: std.ArrayList(editor.BufferId) = .empty,
    dock_send: bool = false,
    /// The docks mode is showing the list of panels (`l`): a letter shows that panel.
    dock_list: bool = false,
    /// The seam the mouse is dragging, from `seamPress` to `seamRelease`.
    pane_seam: ?keymap.panes.Seam = null,

    /// The keys a picker or a prompt understands, whichever host they came from.
    pub const Nav = union(enum) {
        escape,
        enter,
        backspace,
        delete,
        up,
        down,
        left,
        right,
        home,
        end,
        page_up,
        page_down,
        /// Clears a prompt's line.
        kill_line,
        /// In the find bar: match case or not (smart case otherwise), and whole words only or not.
        toggle_case,
        toggle_word,
        /// In the find bar and the search in files bar: the query is a regular expression or a literal.
        toggle_regex,
        /// Tab: accepts a completion when the list is open.
        tab,
        /// Printable text.
        text: []const u8,
    };

    pub const FinderKind = enum { palette, quick_open, project_hits, syntax_style, code_actions, recent_files, recent_dirs, changed_files, marks, languages, language_report, launch, themes, agent_models, agents };

    /// Whether Enter in a list of this kind leaves it open. A list of places the user looks through (`project_hits`: search in files, references,
    /// and the lists that follow it) stays: Enter opens the place and the list keeps its rows, its filter and its selected row until Esc. A list
    /// that is a choice (the palette, quick open, code actions, the syntax picker) closes on Enter.
    pub fn keepsOpen(kind: FinderKind) bool {
        return kind == .project_hits;
    }

    /// Puts the user's chords into the leader tree (`user_keys.build`): from now on a chord walks the merged tree. Returns the first problem as one message
    /// ("settings.zon: bindings: ..." owned by `gpa`), or null when every entry applied; entries without a problem apply either way. Called again it starts from the
    /// built-in tree. A chord in progress is cancelled.
    pub fn applyBindings(ui: *Ui, gpa: std.mem.Allocator, bindings: []const editor.settings.Bind) !?[]u8 {
        // A fresh arena each time: the new tree is built beside the old one, so a failure leaves the current chords working. The problem lines live in it
        // too, so the message is made before the arena is handed over.
        var fresh: std.heap.ArenaAllocator = .init(gpa);
        errdefer fresh.deinit();
        const arena = fresh.allocator();
        var problems: std.ArrayList([]const u8) = .empty;
        const tree = try user_keys.build(arena, bindings, &problems);
        const message: ?[]u8 = if (problems.items.len == 0) null else try std.fmt.allocPrint(gpa, "settings.zon: bindings: {s}", .{problems.items[0]});

        if (ui.keys_arena) |*old| old.deinit();
        ui.keys_arena = fresh;
        ui.chord.tree = tree;
        ui.chord.cancel(); // a chord half pressed would walk the old tree's menus
        return message;
    }

    // ---- the debug pane in the bottom dock ----

    /// Called each frame after `syncPanes`. Refills the rows when the core's `debugPanelVersion` moved; when a session begins it opens the bottom dock
    /// without giving it the focus, and when it ends it closes the dock it opened (not one the user opened, nor one the user closed meanwhile); it tells
    /// the core (`debug_inspect` `panel`) whether the pane is shown (the dock is open and a session exists), so a hidden pane costs the adapter nothing.
    pub fn debugSync(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        const version = rt.debugPanelVersion();
        if (version != ui.debug_seen) {
            if (ui.debug_panel == null) ui.debug_panel = editor.DebugPanel.init(gpa);
            const panel = &ui.debug_panel.?;
            panel.reset();
            try rt.fillDebugPanel(panel);
            ui.debug_seen = version;

            // A session began: open the bottom dock unless the user already has it open, and give the focus back to the panes. One the user
            // opened stays the user's (it is not closed when the session ends).
            const dd = ui.dock_tabs.dockOf(.debug) orelse .bottom;
            if (panel.active and !ui.debug_was_active) {
                if (ui.dockOpen(dd)) {
                    // The user's dock stays theirs: only the tab changes (the dock is not closed when the session ends).
                    _ = ui.dock_tabs.show(.debug);
                    ui.debug_opened = false;
                } else {
                    _ = ui.dock_tabs.show(.debug);
                    try ui.paneAction(gpa, rt, .{ .dock_toggle = dd });
                    _ = ui.leaveDock(rt);
                    ui.debug_opened = true;
                }
            } else if (!panel.active and ui.debug_was_active) {
                // A session ended: close the dock this Ui opened for it, unless the user closed it first or it was open before.
                if (ui.debug_opened and ui.dockOpen(dd))
                    try ui.paneAction(gpa, rt, .{ .dock_toggle = dd });
                ui.debug_opened = false;
            }
            ui.debug_was_active = panel.active;
        }

        // Tell the core only when what it is asked changes: while the pane is shown every stop is inspected, and a hidden one costs nothing.
        const shown = ui.debugDockShown();
        if (shown != ui.debug_told) {
            ui.debug_told = shown;
            try rt.run(.{ .debug_inspect = .{ .panel = shown } });
        }
    }

    /// The bottom dock is open: it shows the debug pane (its breakpoint list is the user's, so it needs no session; the other tabs say "not debugging").
    pub fn debugDockShown(ui: *Ui) bool {
        if (ui.debug_panel == null) return false;
        return ui.panelShown(.debug);
    }

    /// Whether the panel is the tab its dock shows and the dock is open.
    pub fn panelShown(ui: *Ui, p: keymap.dock_tabs.Panel) bool {
        const d = ui.dock_tabs.dockOf(p) orelse return false;
        return ui.dock_tabs.shown(d) == p and ui.dockOpen(d);
    }

    /// How many rows of contents the dock holding the panel has (0 when closed): what the panel's page keys use. One more than a dock's rectangle less its title when the dock has tabs: the tab strip is the title.
    pub fn panelRows(ui: *Ui, p: keymap.dock_tabs.Panel) usize {
        const d = ui.dock_tabs.dockOf(p) orelse return 0;
        // The debug pane's first row is its sections, so the dock's tab strip (when it has one) takes a row of its contents; the others' title row is the strip.
        const strip: usize = if (p == .debug and ui.dock_tabs.tabs(d).len >= 2) 1 else 0;
        return ui.dockRows(d) -| strip;
    }

    /// Shows the panel: its tab is the one shown, its dock is open and has the focus.
    pub fn showPanel(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, p: keymap.dock_tabs.Panel) !void {
        const d = ui.dock_tabs.dockOf(p) orelse return;
        _ = ui.dock_tabs.show(p);
        if (p == .files and ui.tree.follow) try ui.treeFollow(gpa, rt, true);
        if (ui.dockFocused() == d) return;
        if (ui.dockOpen(d)) try ui.paneAction(gpa, rt, .{ .dock_toggle = d }); // hidden, to be shown with the focus
        try ui.paneAction(gpa, rt, .{ .dock_toggle = d });
    }

    /// The command of a panel (`Alt+2` for the diff, `Alt+K i o` for the agent): shows the panel, or hides its dock when it is the tab shown.
    pub fn togglePanel(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, p: keymap.dock_tabs.Panel) !void {
        const d = ui.dock_tabs.dockOf(p) orelse return;
        if (ui.panelShown(p)) return ui.paneAction(gpa, rt, .{ .dock_toggle = d });
        try ui.showPanel(gpa, rt, p);
    }

    /// The pane's rows for a dock `rows` tall, in `frame`'s memory; null when `debugDockShown` is false.
    pub fn debugView(ui: *Ui, frame: std.mem.Allocator, rows: usize) !?keymap.debug_pane.View {
        if (!ui.debugDockShown()) return null;
        const panel = if (ui.debug_panel) |*p| p else return null;
        return try ui.debug_pane.view(frame, panel, rows);
    }

    /// The bottom dock has the focus and shows the pane: the host sends its keys to `debugKey` (and the letters `debug_pane.charKey` knows) instead of
    /// swallowing them.
    pub fn debugOwnsKeys(ui: *Ui) bool {
        if (!ui.debugDockShown()) return false;
        const d = ui.dockFocused() orelse return false;
        return d == ui.dock_tabs.dockOf(.debug);
    }

    /// A key for the pane: moves the cursor, or runs the effect (`debug_inspect`, or the prompt for a watch / an expression). A no-op unless `debugOwnsKeys`.
    /// The prompt's Enter runs `watch_add` / `eval` with the text (empty text does nothing); Esc closes it.
    pub fn debugKey(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, k: keymap.debug_pane.Key, rows: usize) !void {
        if (!ui.debugOwnsKeys()) return;
        const panel = if (ui.debug_panel) |*p| p else return;
        switch (ui.debug_pane.key(panel, k, rows)) {
            .none => {},
            .run => |what| try rt.run(.{ .debug_inspect = what }),
            .ask_watch => try ui.prompt.show(gpa, .debug_watch, ""),
            .ask_eval => try ui.prompt.show(gpa, .debug_eval, ""),
            .ask_input => try ui.prompt.show(gpa, .debug_input, ""),
            .ask_condition => |i| {
                ui.debug_edit = i;
                try ui.prompt.show(gpa, .debug_condition, panel.breakpoints[i].condition);
            },
            .ask_log => |i| {
                ui.debug_edit = i;
                try ui.prompt.show(gpa, .debug_log, panel.breakpoints[i].log_message);
            },
        }
    }

    // ---- the diff pane in the right dock ----

    /// Called each frame after `syncPanes`. While the right dock is open it makes the diff again when the core's `diffVersion` moved (another buffer, other text, another commit);
    /// while it is closed it keeps nothing (the diff is made from the text on demand, so a hidden pane costs no work and no memory).
    pub fn diffSync(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        if (!ui.panelShown(.diff)) {
            if (ui.diff_arena) |*a| a.deinit();
            ui.diff_arena = null;
            ui.diff_shown = null;
            ui.diff_seen = std.math.maxInt(u64);
            ui.diff_pane.reset();
            return;
        }
        const version = rt.diffVersion();
        if (ui.diff_shown != null and version == ui.diff_seen) return;
        var fresh: std.heap.ArenaAllocator = .init(gpa);
        errdefer fresh.deinit();
        const made = try rt.diffView(fresh.allocator());
        if (ui.diff_arena) |*a| a.deinit();
        ui.diff_arena = fresh;
        ui.diff_shown = made;
        ui.diff_seen = version;
    }

    /// The right dock is open: it shows the diff pane.
    pub fn diffDockShown(ui: *Ui) bool {
        return ui.panelShown(.diff);
    }

    /// The pane's rows for a dock `rows` tall, in `frame`'s memory; null when `diffDockShown` is false or the diff is not made yet.
    pub fn diffView(ui: *Ui, frame: std.mem.Allocator, rows: usize) !?keymap.diff_pane.View {
        if (!ui.diffDockShown()) return null;
        const v = ui.diff_shown orelse return null;
        return try ui.diff_pane.view(frame, v, rows);
    }

    /// The right dock has the focus and shows the pane: the host sends its keys to `diffKey` (and the letters `diff_pane.charKey` knows) instead of swallowing them.
    pub fn diffOwnsKeys(ui: *Ui) bool {
        if (!ui.diffDockShown()) return false;
        const d = ui.dockFocused() orelse return false;
        return d == ui.dock_tabs.dockOf(.diff);
    }

    /// A key for the pane: moves the cursor, or goes to the line (the caret moves and the focus goes back to the panes), or reverts the hunk there (one undo step, the focus stays in the
    /// pane so the next hunk is one key away). A no-op unless `diffOwnsKeys`.
    pub fn diffKey(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, k: keymap.diff_pane.Key, rows: usize) !void {
        _ = gpa;
        if (!ui.diffOwnsKeys()) return;
        const v = ui.diff_shown orelse return;
        switch (ui.diff_pane.key(v, k, rows)) {
            .none => {},
            .goto => |line| {
                try rt.run(.{ .move = .{ .to_line_cell = .{ .line = line - 1, .cell = 0 } } });
                _ = ui.leaveDock(rt);
            },
            .revert => |line| {
                try rt.run(.{ .move = .{ .to_line_cell = .{ .line = line - 1, .cell = 0 } } });
                try rt.run(.vcs_revert_hunk);
            },
        }
    }

    // ---- the files tree ----

    /// What a pointer needs to know of a dock the window drew: the height of its title strip, of a row, and the span of each tab on the strip, from the dock's left edge.
    pub const DockGeom = struct {
        title_h: f32 = 0,
        line_h: f32 = 1,
        tabs: usize = 0,
        tab_x: [keymap.dock_tabs.max_tabs][2]f32 = @splat(.{ 0, 0 }),
    };

    /// A click in the window's dock `d`, at (`x`, `y`) from its top left corner: on the title strip it shows the tab under the pointer; below it, in the tree, it selects the row.
    pub fn dockClick(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, d: keymap.panes.Dock, x: f32, y: f32) !void {
        const g = ui.dock_geom[d.index()];
        const tabs = ui.dock_tabs.tabs(d).slice();
        if (y < g.title_h) {
            for (tabs, 0..) |tab, i| {
                if (i < g.tabs and x >= g.tab_x[i][0] and x < g.tab_x[i][1]) _ = ui.dock_tabs.show(tab);
            }
            return;
        }
        if (ui.dock_tabs.shown(d) != .files or g.line_h <= 0) return;
        try ui.treeClick(gpa, rt, @intFromFloat((y - g.title_h) / g.line_h));
    }

    /// Called each frame after `syncPanes`. While the tree is shown it follows the file of the current buffer (when `follow` is on and the tree does not have the focus) and
    /// builds again when the disk or git's status moved; while it is hidden it keeps no rows and the runtime stops watching its folders.
    pub fn treeSync(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        if (!ui.panelShown(.files)) {
            if (ui.tree.arena != null) ui.tree.hide(rt);
            if (ui.tree_followed) |f| gpa.free(f);
            ui.tree_followed = null;
            return;
        }
        const focused = ui.dockFocused() == ui.dock_tabs.dockOf(.files);
        // Just shown (by any key): the cursor starts on the current file; after that it follows the buffer only while the tree has no focus.
        if (ui.tree.follow and (!focused or ui.tree.arena == null)) try ui.treeFollow(gpa, rt, false);
        _ = try ui.tree.sync(gpa, rt);
    }

    /// The path of the current buffer's file relative to the root, null when it has none or lies outside the root.
    fn currentRelative(rt: *const editor.Runtime) ?[]const u8 {
        const abs = rt.currentPath() orelse return null;
        const rel = rt.nameFor(abs);
        if (rel.ptr == abs.ptr) return null; // not inside the root
        return rel;
    }

    /// The cursor goes to the current buffer's file, when it is another than the one last followed (or `force`).
    fn treeFollow(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, force: bool) !void {
        const rel = currentRelative(rt) orelse return;
        if (!force) {
            if (ui.tree_followed) |last| if (std.mem.eql(u8, last, rel)) return;
        }
        const kept = try gpa.dupe(u8, rel);
        if (ui.tree_followed) |last| gpa.free(last);
        ui.tree_followed = kept;
        try ui.tree.reveal(gpa, rel);
    }

    /// The tree's rows for a dock `rows` tall, in `frame`'s memory; null when it is not shown.
    pub fn treeView(ui: *Ui, frame: std.mem.Allocator, rows: usize) !?keymap.files_pane.View {
        if (!ui.panelShown(.files)) return null;
        ui.tree_rows = @max(1, rows);
        return try ui.tree.view(frame, rows);
    }

    /// The dock that holds the tree has the focus and shows it: the host sends its keys to `treeKey`.
    pub fn treeOwnsKeys(ui: *Ui) bool {
        if (!ui.panelShown(.files)) return false;
        const d = ui.dockFocused() orelse return false;
        return d == ui.dock_tabs.dockOf(.files);
    }

    /// A key for the tree: moves, opens or closes a folder, opens a file in the panes (the focus goes there), shows what git ignores, or shows the current file. A no-op
    /// unless `treeOwnsKeys`.
    pub fn treeKey(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, k: keymap.files_pane.Key, rows: usize) !void {
        if (!ui.treeOwnsKeys()) return;
        switch (try ui.tree.key(gpa, k, rows)) {
            .none => {},
            .open => |path| {
                const target = try gpa.dupe(u8, path);
                defer gpa.free(target);
                _ = try rt.open(target);
                _ = ui.leaveDock(rt);
            },
            .reveal => try ui.treeFollow(gpa, rt, true),
            .ask => |ask| try ui.treeAsk(gpa, ask),
        }
        _ = try ui.tree.sync(gpa, rt); // what the key changed shows at once
    }

    /// Opens the prompt for a change the tree asks for, remembering what it is about.
    fn treeAsk(ui: *Ui, gpa: std.mem.Allocator, ask: keymap.files_pane.Ask) !void {
        const target = try gpa.dupe(u8, ask.path);
        if (ui.tree_target) |old| gpa.free(old);
        ui.tree_target = target;
        switch (ask.what) {
            .new_file, .new_folder => {
                const initial = if (target.len == 0) try gpa.dupe(u8, "") else try std.fmt.allocPrint(gpa, "{s}/", .{target});
                defer gpa.free(initial);
                try ui.prompt.show(gpa, if (ask.what == .new_file) .tree_new_file else .tree_new_folder, initial);
            },
            .rename => try ui.prompt.show(gpa, .tree_rename, target),
            .delete => {
                try ui.say(gpa, "delete {s}? y and Enter confirm, Esc cancels", .{target});
                try ui.prompt.show(gpa, .tree_delete, "");
            },
        }
    }

    /// Enter in one of the tree's prompts: does the change on disk and shows the result in the tree.
    fn treeAnswer(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, kind: keymap.Prompt.Kind, text: []const u8) !void {
        const target = ui.tree_target orelse return;
        switch (kind) {
            .tree_new_file, .tree_new_folder => {
                const name = std.mem.trim(u8, text, " ");
                if (name.len == 0 or name[name.len - 1] == '/') return; // only the folder: no name was given
                try rt.treeCreate(name, kind == .tree_new_folder);
                try ui.tree.reveal(gpa, name);
                if (kind == .tree_new_file) {
                    _ = try rt.open(name);
                    _ = ui.leaveDock(rt);
                }
            },
            .tree_rename => {
                const name = std.mem.trim(u8, text, " ");
                if (name.len == 0) return;
                try rt.treeRename(target, name);
                try ui.tree.reveal(gpa, name);
            },
            .tree_delete => {
                if (text.len > 0 and (text[0] == 'y' or text[0] == 'Y')) try rt.treeDelete(target);
            },
            else => {},
        }
        ui.tree.dirty = true;
    }

    /// A click on row `index` of what the tree shows (counted from the first drawn row): selects it, and opens a file or toggles a folder.
    pub fn treeClick(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, index: usize) !void {
        if (!ui.panelShown(.files)) return;
        const at = ui.tree.top + index;
        if (at >= ui.tree.rows.len) return;
        try ui.tree.select(gpa, at);
        try ui.treeKey(gpa, rt, .enter, ui.tree_rows);
    }

    // ---- the agent pane in the left dock ----

    /// Called each frame after `syncPanes`. While the left dock is open it takes the thread again when the core's `agentVersion` moved; while it is closed it keeps
    /// nothing and the pane starts afresh (prompt and scroll) the next time. The agent keeps running and keeps the thread in the core.
    pub fn agentSync(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        if (ui.models_wait) try ui.modelsArrived(gpa, rt);
        if (!ui.agentDockShown()) {
            if (ui.agent_arena) |*a| a.deinit();
            ui.agent_arena = null;
            ui.agent_shown = null;
            ui.agent_seen = std.math.maxInt(u64);
            ui.agent_pane.reset();
            ui.reviewClose(gpa);
            return;
        }
        const version = rt.agentVersion();
        if (ui.agent_shown != null and version == ui.agent_seen) return;
        var fresh: std.heap.ArenaAllocator = .init(gpa);
        errdefer fresh.deinit();
        const made = try rt.agentPanel(fresh.allocator());
        if (ui.agent_arena) |*a| a.deinit();
        ui.agent_arena = fresh;
        ui.agent_shown = made;
        ui.agent_seen = version;
    }

    /// The left dock is open: it shows the agent pane.
    pub fn agentDockShown(ui: *Ui) bool {
        return ui.panelShown(.agent);
    }

    /// The pane's lines for a dock `cols` wide and `rows` tall, in `frame`'s memory; null when `agentDockShown` is false or `agentSync` has not run since it opened.
    pub fn agentView(ui: *Ui, frame: std.mem.Allocator, cols: usize, rows: usize) !?keymap.agent_pane.View {
        if (!ui.agentDockShown()) return null;
        if (ui.review_text) |text| {
            const lines = try keymap.agent_pane.reviewLines(frame, text, cols);
            ui.review_scroll = @min(ui.review_scroll, lines.len -| keymap.agent_pane.reviewArea(rows));
            const head = try std.fmt.allocPrint(frame, "proposal #{d}", .{ui.review_id});
            return try keymap.agent_pane.reviewView(frame, lines, ui.review_scroll, head, "y accepts, x rejects, Esc closes, PgUp/PgDn scroll", cols, rows);
        }
        const panel = ui.agent_shown orelse return null;
        if (panel.asking.len > 0 and panel.ask_diff.len > 0) {
            // the agent asks about a change: it is shown as a diff where the thread was
            const lines = try keymap.agent_pane.reviewLines(frame, panel.ask_diff, cols);
            ui.review_scroll = @min(ui.review_scroll, lines.len -| keymap.agent_pane.reviewArea(rows));
            return try keymap.agent_pane.reviewView(frame, lines, ui.review_scroll, panel.asking, "Esc stops the turn, PgUp/PgDn scroll", cols, rows);
        }
        return try ui.agent_pane.view(frame, panel, cols, rows);
    }

    /// The left dock has the focus and shows the pane: the host sends typed text to `agentText` and its other keys to `agentKey` instead of swallowing them.
    pub fn agentOwnsKeys(ui: *Ui) bool {
        if (!ui.agentDockShown()) return false;
        const d = ui.dockFocused() orelse return false;
        return d == ui.dock_tabs.dockOf(.agent);
    }

    /// While the agent asks the person something (`AgentPanel.asking`), a typed `y`, `a` or `n` (either case) answers it instead of going to the prompt: allow, allow for the
    /// session, refuse. True when it was taken.
    pub fn agentAnswerKey(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, text: []const u8) !bool {
        if (!ui.agentOwnsKeys()) return false;
        if (ui.review_text != null) {
            // under review: `y` accepts the proposal, `x` or `n` rejects it, nothing else is typed
            if (text.len != 1) return true;
            const what: Review = switch (text[0]) {
                'y', 'Y' => .accept,
                'x', 'X', 'n', 'N' => .reject,
                else => return true,
            };
            const id = ui.review_id;
            ui.reviewClose(gpa);
            const l = ui.listen orelse return true;
            var out: [400]u8 = undefined;
            try ui.say(gpa, "{s}", .{l.review(l.ctx, rt, what, id, &out)});
            return true;
        }
        const panel = ui.agent_shown orelse return false;
        if (panel.asking.len == 0 or text.len != 1) return false;
        const answer: editor.AgentAnswer = switch (text[0]) {
            'y', 'Y' => .allow,
            'a', 'A' => .allow_always,
            'n', 'N' => .deny,
            else => return false,
        };
        try rt.run(.{ .agent_answer = answer });
        ui.review_scroll = 0; // the next question starts at its top
        return true;
    }

    /// Typed or pasted text for the prompt. A no-op unless `agentOwnsKeys`.
    pub fn agentText(ui: *Ui, text: []const u8) void {
        if (!ui.agentOwnsKeys() or ui.review_text != null) return;
        ui.agent_pane.insert(text);
    }

    /// A key for the pane: scrolls, edits the prompt, sends it (`Command.agent_send`) or stops the turn (`Command.agent_cancel`). A no-op unless `agentOwnsKeys`.
    pub fn agentKey(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, k: keymap.agent_pane.Key, cols: usize, rows: usize) !void {
        if (!ui.agentOwnsKeys()) return;
        const asked = if (ui.agent_shown) |p| (if (p.asking.len > 0 and p.ask_diff.len > 0) p.ask_diff else null) else null;
        if (ui.review_text orelse asked) |text| {
            // under review (or while a question shows its diff) the page keys scroll the diff and the rest does nothing; Ctrl+C still stops the turn
            if (k == .cancel and asked != null) return ui.agentKeyThread(rt, k, cols, rows);
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            const lines = try keymap.agent_pane.reviewLines(arena.allocator(), text, cols);
            const area = keymap.agent_pane.reviewArea(rows);
            const last = lines.len -| area;
            switch (k) {
                .page_down => ui.review_scroll = @min(ui.review_scroll + @max(area -| 1, 1), last),
                .page_up => ui.review_scroll -|= @max(area -| 1, 1),
                .end => ui.review_scroll = last,
                else => {},
            }
            return;
        }
        const panel = ui.agent_shown orelse editor.AgentPanel{};
        switch (ui.agent_pane.key(k, panel, cols, rows)) {
            .none => {},
            .send => |text| try rt.run(.{ .agent_send = text }),
            .cancel => try rt.run(.agent_cancel),
        }
    }

    fn agentKeyThread(ui: *Ui, rt: *editor.Runtime, k: keymap.agent_pane.Key, cols: usize, rows: usize) !void {
        const panel = ui.agent_shown orelse editor.AgentPanel{};
        switch (ui.agent_pane.key(k, panel, cols, rows)) {
            .none => {},
            .send => |text| try rt.run(.{ .agent_send = text }),
            .cancel => try rt.run(.agent_cancel),
        }
    }

    /// What Esc does in the pane: while a turn runs it stops the turn and answers true (the host does nothing more); else false (the host gives the focus back).
    pub fn agentEscape(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !bool {
        if (ui.review_text != null) {
            ui.reviewClose(gpa); // Esc closes the review first
            return true;
        }
        const panel = ui.agent_shown orelse return false;
        if (!panel.running) return false;
        try rt.run(.agent_cancel);
        return true;
    }

    /// Opens the review of the oldest pending proposal in the agent pane (the left dock is shown and takes the focus), or says none waits.
    fn reviewOpen(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        const l = ui.listen orelse return ui.say(gpa, "no proposals here: an editor listens when an agent is set (LCOD_ACP) or with --listen", .{});
        const diff = l.diff(l.ctx, rt, gpa) orelse return ui.say(gpa, "no proposal is waiting", .{});
        if (!ui.agentOwnsKeys()) try ui.showPanel(gpa, rt, .agent);
        ui.reviewClose(gpa);
        ui.review_id = diff.id;
        ui.review_text = diff.text;
    }

    /// Ends the review: the pane shows the thread again.
    fn reviewClose(ui: *Ui, gpa: std.mem.Allocator) void {
        if (ui.review_text) |t| gpa.free(t);
        ui.review_text = null;
        ui.review_id = 0;
        ui.review_scroll = 0;
    }

    pub fn deinit(ui: *Ui, gpa: std.mem.Allocator) void {
        ui.reviewClose(gpa);
        ui.tree.deinit(gpa);
        if (ui.tree_followed) |f| gpa.free(f);
        if (ui.tree_target) |t| gpa.free(t);
        if (ui.agent_arena) |*a| a.deinit();
        if (ui.diff_arena) |*a| a.deinit();
        if (ui.panes) |*p| p.deinit();
        if (ui.debug_panel) |*p| p.deinit();
        if (ui.keys_arena) |*a| a.deinit();
        ui.hideFinder(gpa);
        ui.finder_bindings.deinit(gpa);
        ui.picker.hide(gpa);
        ui.files.hide(gpa);
        ui.prompt.hide(gpa);
        ui.freePathListing(gpa);
        ui.row_menu.hide(gpa);
        ui.quit_discarded.deinit(gpa);
        ui.close_queue.deinit(gpa);
        if (ui.zone) |*z| z.deinit();
        ui.forgetLastPlaces(gpa);
        ui.message.deinit(gpa);
        ui.last_query.deinit(gpa);
        ui.replace_query.deinit(gpa);
        gpa.free(ui.theme_current);
        if (ui.theme_request) |request| gpa.free(request);
    }

    /// Forgets the find text replace in files keeps between its two prompts.
    fn clearReplaceQuery(ui: *Ui, gpa: std.mem.Allocator) void {
        ui.replace_query.deinit(gpa);
        ui.replace_query = .empty;
    }

    /// The search spec the bar's options and `query` make, as search in files and replace in files read it.
    fn projectSpec(ui: *const Ui, query: []const u8) editor.SearchSpec {
        return .{
            .query = query,
            .case = if (ui.match_case) .sensitive else .smart,
            .whole_word = ui.whole_word,
            .regex = ui.regex,
        };
    }

    /// The list to draw now, if one is shown, in the order the hosts show them: the suggestions under a path prompt, the file
    /// picker, the fuzzy list, the buffer picker, then the which-key list of a chord in progress. Null when none. Allocated from
    /// `frame`.
    pub fn overlay(ui: *const Ui, frame: std.mem.Allocator, rt: *const editor.Runtime) !?keymap.overlay.Overlay {
        if (ui.question) |q| return try guards.overlay(frame, rt, q);
        if (ui.prompt.open) return try ui.promptOverlay(frame, rt);
        if (ui.row_menu.open) return try row_actions.overlay(frame, ui);
        if (ui.files.open) return try keymap.overlay.filePicker(frame, rt, &ui.files);
        if (ui.finder.open) return try keymap.overlay.finder(frame, &ui.finder);
        if (ui.picker.open) return try keymap.overlay.picker(frame, &ui.picker);
        if (ui.paneModal()) return try ui.paneOverlay(frame);
        if (ui.chord.active()) return try keymap.overlay.whichKey(frame, rt, &ui.chord, ui.shortcuts);
        return null;
    }

    /// The keys of the pane mode that is on (`Alt+W`, its resize mode, or its move mode), as a list drawn like the which-key list of `Alt+K`: the
    /// header names the mode, a row is `{keys}  {what it does}`. No row is selected: the keys are the modes', not a list's. Allocated from `frame`.
    fn paneOverlay(ui: *const Ui, frame: std.mem.Allocator) !keymap.overlay.Overlay {
        const Hint = struct { keys: []const u8, label: []const u8, detail: []const u8 };
        const mode: []const Hint = &.{
            .{ .keys = "Arrows", .label = "Split", .detail = "a new pane on that side of this one" },
            .{ .keys = "Shift+Arrows", .label = "Swap", .detail = "exchange this pane with its neighbour that way" },
            .{ .keys = "w", .label = "Close", .detail = "close this pane" },
            .{ .keys = "m", .label = "Move", .detail = "choose another place for this pane" },
            .{ .keys = "s", .label = "Resize", .detail = "move this pane's edges with the arrows" },
            .{ .keys = "d", .label = "Docks", .detail = "show, hide, send and step the docks' tabs" },
            .{ .keys = "Esc", .label = "Cancel", .detail = "leave the pane mode" },
        };
        const resize: []const Hint = &.{
            .{ .keys = "Arrows", .label = "Move the edges", .detail = "the edge on that side moves out, or in when there is no split there" },
            .{ .keys = "Esc", .label = "Done", .detail = "end the resize mode" },
        };
        const moving: []const Hint = &.{
            .{ .keys = "Arrows", .label = "Choose a place", .detail = "the box shows where the pane would go" },
            .{ .keys = "Enter", .label = "Confirm", .detail = "put the pane in the chosen place" },
            .{ .keys = "Esc", .label = "Cancel", .detail = "leave the pane where it is" },
        };
        const buffers: []const Hint = &.{
            .{ .keys = "d", .label = "Close", .detail = "close this buffer" },
            .{ .keys = "a", .label = "Close all", .detail = "close every buffer" },
            .{ .keys = "o", .label = "Close others", .detail = "close every buffer but this one" },
            .{ .keys = "u", .label = "Close saved", .detail = "close every buffer with no unsaved changes" },
            .{ .keys = "s", .label = "Save", .detail = "write this buffer to its file" },
            .{ .keys = "w", .label = "Save all", .detail = "write every unsaved buffer that has a file" },
            .{ .keys = "n  p", .label = "Step", .detail = "the next or previous buffer" },
            .{ .keys = "c", .label = "New", .detail = "open an empty buffer" },
            .{ .keys = "l", .label = "List", .detail = "pick a buffer from the open ones" },
            .{ .keys = "Esc", .label = "Cancel", .detail = "leave the buffer mode" },
        };
        const docks: []const Hint = &.{
            .{ .keys = "1  2  3", .label = "Show or hide", .detail = "the left, right or bottom dock (as Alt+1, Alt+2, Alt+3)" },
            .{ .keys = "l", .label = "Panels", .detail = "list the panels you can show: Files, Agent, Diff, Debug" },
            .{ .keys = "n  p", .label = "Tabs", .detail = "the next or previous tab of the focused dock" },
            .{ .keys = "o", .label = "Send", .detail = "then 1, 2 or 3: move the focused dock's tabs to that side" },
            .{ .keys = "Arrows", .label = "Focus", .detail = "move the focus between the docks and the panes" },
            .{ .keys = "Esc", .label = "Done", .detail = "end the docks mode" },
        };
        const sending: []const Hint = &.{
            .{ .keys = "1  2  3", .label = "Send to", .detail = "the left, right or bottom dock" },
            .{ .keys = "Esc", .label = "Back", .detail = "do not send" },
        };
        if (ui.dock_mode and ui.dock_list) {
            // one row per panel: its letter, its name, and where it lives and whether it is the tab shown there
            const all = @typeInfo(keymap.dock_tabs.Panel).@"enum".field_names;
            const rows = try frame.alloc(keymap.overlay.Row, all.len);
            inline for (all, rows) |name, *row| {
                const p = @field(keymap.dock_tabs.Panel, name);
                const where: []const u8 = if (ui.dock_tabs.dockOf(p)) |d| switch (d) {
                    .left => "left dock",
                    .right => "right dock",
                    .bottom => "bottom dock",
                } else "no dock";
                row.* = .{
                    .text = try std.fmt.allocPrint(frame, "  {c}  {s: <6}", .{ p.key(), p.label() }),
                    .detail = try std.fmt.allocPrint(frame, "{s}{s}", .{ where, if (ui.dock_tabs.isShown(p)) ", shown there" else "" }),
                };
            }
            return .{ .header = " Alt+W \u{203a} Docks \u{203a} Panels   Esc back", .rows = rows };
        }
        const hints: []const Hint = if (ui.buffer_mode) buffers else if (ui.move != null) moving else if (ui.pane_resize) resize else if (ui.dock_mode and ui.dock_send) sending else if (ui.dock_mode) docks else mode;
        const header: []const u8 = if (ui.buffer_mode) " Alt+B" else if (ui.move != null) " Alt+W \u{203a} Move" else if (ui.pane_resize) " Alt+W \u{203a} Resize" else if (ui.dock_mode and ui.dock_send) " Alt+W \u{203a} Docks \u{203a} Send" else if (ui.dock_mode) " Alt+W \u{203a} Docks" else " Alt+W";
        var keys_w: usize = 0;
        var label_w: usize = 0;
        for (hints) |h| {
            keys_w = @max(keys_w, h.keys.len);
            label_w = @max(label_w, h.label.len);
        }
        const rows = try frame.alloc(keymap.overlay.Row, hints.len);
        for (hints, rows) |h, *row| {
            row.* = .{ .text = try std.fmt.allocPrint(frame, "  {s: <[2]}  {s: <[3]}", .{ h.keys, h.label, keys_w, label_w }), .detail = h.detail };
        }
        return .{ .header = header, .rows = rows };
    }

    /// The suggestions under a path prompt (`path_complete`), as a list: a row per entry (` {name}`, a directory with its `/` and
    /// emphasised), the header ` {dir_text}   Tab completes, Esc`, and the row the Tab cycle is on selected (none before the first
    /// Tab). The listing is the one kept for the text before the first Tab all through a cycle, else a fresh one for what is typed.
    /// Null when the prompt is not a path prompt (`change root` lists directories only). Allocated from `frame`.
    fn promptOverlay(ui: *const Ui, frame: std.mem.Allocator, rt: *const editor.Runtime) !?keymap.overlay.Overlay {
        const kind = ui.prompt.kind;
        if (!isPathPrompt(kind)) return null;
        const dirs_only = kind == .set_root;
        const cached = ui.pathListingLive(kind);
        var fresh: path_complete.Listing = .{};
        const l: *const path_complete.Listing = if (cached)
            &ui.path_listing
        else blk: {
            fresh = if (dirs_only)
                try path_complete.listDirs(frame, rt, ui.prompt.text())
            else
                try path_complete.list(frame, rt, ui.prompt.text());
            break :blk &fresh;
        };
        if (l.entries.len == 0) return null; // nothing fits (a new name, a directory that is not there): no list, no noise
        const rows = try frame.alloc(keymap.overlay.Row, l.entries.len);
        for (l.entries, rows) |entry, *row| {
            row.* = .{
                .text = try std.fmt.allocPrint(frame, " {s}", .{entry}),
                .style = if (path_complete.isDirName(entry)) .emphasis else .normal,
            };
        }
        return .{
            .header = try std.fmt.allocPrint(frame, " {s}   Tab completes, Esc", .{l.dir_text}),
            .rows = rows,
            .selected = if (cached) ui.pathCycleRow() else null,
            .empty = " nothing matches",
        };
    }

    /// The prompt kinds that complete a path: the ones `path_complete` serves.
    fn isPathPrompt(kind: keymap.Prompt.Kind) bool {
        return kind == .open_path or kind == .save_as or kind == .set_root;
    }

    /// Whether the kept listing is for the prompt's current text (it follows each Tab), and of its kind.
    fn pathListingLive(ui: *const Ui, kind: keymap.Prompt.Kind) bool {
        const kept_kind = ui.path_listing_kind orelse return false;
        return kept_kind == kind and std.mem.eql(u8, ui.path_listing_live.items, ui.prompt.text());
    }

    /// The row of the kept listing the Tab cycle is on: the first name (or the extension) after one Tab, the next ones after;
    /// none before the first Tab (or with no entries).
    fn pathCycleRow(ui: *const Ui) ?usize {
        const n = ui.path_listing.entries.len;
        if (ui.path_tab_press == 0 or n == 0) return null;
        return (ui.path_tab_press - 1) % n;
    }

    /// Forgets the kept path listing and ends any Tab cycle.
    fn freePathListing(ui: *Ui, gpa: std.mem.Allocator) void {
        ui.path_listing.deinit(gpa);
        ui.path_listing_live.deinit(gpa);
        ui.path_listing_live = .empty;
        ui.path_listing_base.deinit(gpa);
        ui.path_listing_base = .empty;
        ui.path_listing_kind = null;
        ui.path_tab_press = 0;
    }

    /// Lists again for the prompt's text (the text before the first Tab: a Tab cycle starts over), keeping the listing with `gpa`.
    /// Nothing for a prompt that is not a path prompt, or no prompt. The old listing goes first, whatever the outcome.
    fn rebuildPathListing(ui: *Ui, gpa: std.mem.Allocator, rt: *const editor.Runtime) !void {
        ui.freePathListing(gpa);
        const kind = ui.prompt.kind;
        if (!ui.prompt.open or !isPathPrompt(kind)) return;
        const text = ui.prompt.text();
        ui.path_listing = if (kind == .set_root)
            try path_complete.listDirs(gpa, rt, text)
        else
            try path_complete.list(gpa, rt, text);
        errdefer ui.freePathListing(gpa);
        try ui.path_listing_live.appendSlice(gpa, text);
        try ui.path_listing_base.appendSlice(gpa, text);
        ui.path_listing_kind = kind;
    }

    /// Tab in a path prompt: the kept listing (or one made for the text now, when nothing has been listed yet) completes the text
    /// as `path_complete.tab` says; the next Tab continues the same listing, round. Nothing for a prompt that is not a path prompt.
    fn pathTab(ui: *Ui, gpa: std.mem.Allocator, rt: *const editor.Runtime) !void {
        const kind = ui.prompt.kind;
        if (!isPathPrompt(kind)) return;
        if (!ui.pathListingLive(kind)) try ui.rebuildPathListing(gpa, rt);
        const press = ui.path_tab_press;
        const next = (try path_complete.tab(gpa, &ui.path_listing, ui.path_listing_base.items, press)) orelse return;
        defer gpa.free(next);
        ui.prompt.clear();
        try ui.prompt.insert(gpa, next);
        ui.path_listing_live.clearRetainingCapacity();
        try ui.path_listing_live.appendSlice(gpa, next);
        ui.path_tab_press = press + 1;
    }

    /// How many rows the list that is open takes at the bottom of a text area `fit` rows tall (the overlay's height, see
    /// `keymap.overlay.Overlay.height`); 0 when no list is open. A host snapshots the focused pane with this many rows less, so the line the
    /// core keeps the caret on is above the list, not hidden under it. Allocated from `frame`.
    pub fn overlayRows(ui: *const Ui, frame: std.mem.Allocator, rt: *const editor.Runtime, fit: usize) !usize {
        if (ui.prompt.open and ui.question == null) {
            const ov = (try ui.promptOverlay(frame, rt)) orelse return 0;
            return ov.height(fit);
        }
        const ov = (try ui.overlay(frame, rt)) orelse return 0;
        return ov.height(fit);
    }

    /// The widest the hover box is, in cells, and the most lines it shows at once.
    pub const hover_max_width = 80;
    pub const hover_max_height = 12;

    /// The hover box for `text` (the snapshot's `hover_text`) with the caret at (`caret_x`, `caret_y`) cells and rows in a text area of `area_w` by
    /// `area_h`: null when there is no text, the user dismissed it, or there is no room. The text is wrapped to the smaller of `hover_max_width` and
    /// `area_w`, less a cell of padding on each side; the box is as wide as its widest line plus the padding and as tall as the lines, at most
    /// `hover_max_height`, placed with `hover.place` and then scrolled by `hover_scroll` (clamped, and stored back). A text different from the last one
    /// shown again from the top and no longer dismissed; no text forgets the last one. Sets `hover_visible` and `hover_spot`. Allocated from `frame`.
    pub fn hoverView(ui: *Ui, frame: std.mem.Allocator, text: []const u8, caret_x: usize, caret_y: usize, area_w: usize, area_h: usize) !?keymap.hover.View {
        if (text.len == 0) {
            // nothing to show: the text that was there is forgotten, so it is shown again if it comes back
            ui.hover_scroll = 0;
            ui.hover_hidden = false;
            ui.hover_seen = 0;
            ui.hover_visible = false;
            return null;
        }
        const seen = std.hash.Wyhash.hash(0, text);
        if (seen != ui.hover_seen) {
            // a different text: shown again from the top, even after the user dismissed the last one
            if (ui.hover_seen != 0) {
                ui.hover_scroll = 0;
                ui.hover_hidden = false;
            }
            ui.hover_seen = seen;
        }
        if (ui.hover_hidden) {
            ui.hover_visible = false;
            return null;
        }

        const max_w = @min(hover_max_width, area_w);
        const lines = try keymap.hover.wrap(frame, text, max_w -| 2);
        if (lines.len == 0) {
            ui.hover_visible = false;
            return null;
        }
        const box_w = keymap.hover.widest(lines) + 2;
        const box_h = @min(lines.len, hover_max_height);
        const spot = keymap.hover.place(box_w, box_h, caret_x, caret_y, area_w, area_h);
        if (spot.h == 0) {
            ui.hover_visible = false;
            return null;
        }
        const first = keymap.hover.clampScroll(lines.len, spot.h, ui.hover_scroll);
        ui.hover_scroll = first;
        ui.hover_visible = true;
        ui.hover_spot = spot;
        return .{ .lines = lines[first..][0..spot.h], .spot = spot, .total = lines.len, .first = first };
    }

    /// Scrolls the hover box by `delta` lines (negative: up). Not below the top; the bottom is clamped at the next layout.
    pub fn hoverScroll(ui: *Ui, delta: isize) void {
        if (delta < 0) {
            ui.hover_scroll -|= @intCast(-delta);
        } else {
            ui.hover_scroll +|= @intCast(delta);
        }
    }

    /// Hides the hover box until there is a different text.
    pub fn hoverDismiss(ui: *Ui) void {
        ui.hover_hidden = true;
        ui.hover_visible = false;
    }

    /// Whether a picker or the prompt has the keys.
    pub fn modal(ui: *const Ui) bool {
        return ui.question != null or ui.picker.open or ui.files.open or ui.prompt.open or ui.finder.open;
    }

    /// What the status bar says of the listener, for the frame about to be drawn: `names` is the room the names are written into. A host that does not listen says nothing.
    pub fn listenerStatus(ui: *const Ui, names: []u8) keymap.status.Listener {
        const l = ui.listen orelse return .{};
        return l.status(l.ctx, names);
    }

    pub fn say(ui: *Ui, gpa: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
        ui.message.clearRetainingCapacity();
        try ui.message.print(gpa, fmt, args);
    }

    // ---- one key press ----

    /// A key is about to be handled: the message of the last one goes.
    pub fn beginKey(ui: *Ui) void {
        ui.message.clearRetainingCapacity();
    }

    /// Quitting (Ctrl+Q, `Alt+K q`): asks about each unsaved buffer first (`guards.zig`).
    pub fn requestQuit(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        try guards.quit(ui, gpa, rt);
    }

    /// A turn of the wheel while something that lists is open: `steps` rows down (negative: up). True when it was for the list (or a question
    /// that is up) and must not reach the text.
    pub fn listWheel(ui: *Ui, steps: isize) bool {
        if (ui.question != null) return true;
        if (ui.row_menu.open) {
            const m = &ui.row_menu;
            m.selected = @intCast(std.math.clamp(@as(isize, @intCast(m.selected)) +| steps, 0, @as(isize, @intCast(m.len -| 1))));
        } else if (ui.prompt.open) {
            return true; // a path prompt's suggestions are not a list to choose from
        } else if (ui.files.open) {
            ui.files.move(steps);
        } else if (ui.finder.open) {
            ui.finder.move(steps);
        } else if (ui.picker.open) {
            ui.picker.move(steps);
        } else if (ui.chord.active()) {
            // the arrows wrap round this list; the wheel stops at its ends, as in the others
            const room: isize = @intCast(ui.chord.entries().len -| 1);
            const at: isize = @intCast(ui.chord.selection());
            ui.chord.move(std.math.clamp(at +| steps, 0, room) - at);
        } else return false;
        return true;
    }

    /// Reads the system's time zone; a host calls it once at startup.
    pub fn loadZone(ui: *Ui, gpa: std.mem.Allocator, io: std.Io) void {
        if (ui.zone) |*z| z.deinit();
        ui.zone = file_info.localZone(gpa, io);
    }

    /// Saving the current buffer (Ctrl+S): asks before writing over a change on disk.
    pub fn save(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        try guards.save(ui, gpa, rt);
    }

    /// A key while a picker or the prompt is open. False if none is (the key is not for them).
    pub fn modalKey(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, nav: Nav) !bool {
        if (ui.question != null) {
            try guards.key(ui, gpa, rt, nav);
            return true;
        }
        if (ui.row_menu.open) {
            try row_actions.key(ui, gpa, rt, nav);
            return true;
        }
        if (nav == .tab and !ui.prompt.open and
            (ui.finder.open or ui.picker.open or (ui.files.open and ui.files.filter.items.len == 0)))
        {
            if (try row_actions.open(ui, gpa, rt)) return true;
        }
        if (ui.prompt.open) {
            try ui.promptKey(gpa, rt, nav);
        } else if (ui.finder.open) {
            try ui.finderKey(gpa, rt, nav);
        } else if (ui.files.open) {
            try ui.filesKey(gpa, rt, nav);
        } else if (ui.picker.open) {
            try ui.bufferKey(gpa, rt, nav);
        } else return false;
        return true;
    }

    fn promptKey(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, nav: Nav) !void {
        const pr = &ui.prompt;
        const finding = pr.kind == .find;
        switch (nav) {
            .escape => {
                if (ui.after_save_as != null) guards.cancel(ui);
                if (pr.kind == .project_replace or pr.kind == .project_replace_with) ui.clearReplaceQuery(gpa);
                pr.hide(gpa); // the search stays: its matches are shown until it is cleared
            },
            .enter => switch (pr.kind) {
                .find => try rt.run(.search_next), // the bar stays open: Enter steps through the matches
                .replace, .replace_all => {
                    const all = pr.kind == .replace_all;
                    const text = try gpa.dupe(u8, pr.text());
                    defer gpa.free(text);
                    pr.hide(gpa);
                    try ui.replaceWith(gpa, rt, text, all);
                },
                .goto_line => {
                    const place = keymap.goto.parse(pr.text());
                    if (place) |p| {
                        pr.hide(gpa);
                        try rt.run(.{ .move = .{ .to_line_col = .{ .line = p.line, .col = p.col } } });
                    } else {
                        try ui.say(gpa, "not a line: {s}", .{pr.text()});
                        pr.hide(gpa);
                    }
                },
                .project_replace => {
                    const text = try gpa.dupe(u8, pr.text());
                    defer gpa.free(text);
                    pr.hide(gpa);
                    ui.clearReplaceQuery(gpa);
                    if (text.len == 0) return; // nothing to find: nothing else
                    try ui.replace_query.appendSlice(gpa, text);
                    // a pattern that does not compile, or a text that is nowhere: say so instead of asking what to replace it with
                    const spec = projectSpec(ui, ui.replace_query.items);
                    if (!try rt.patternValid(spec)) {
                        ui.clearReplaceQuery(gpa);
                        return ui.say(gpa, "invalid pattern: {s}", .{text});
                    }
                    const hits = try rt.searchProject(gpa, spec);
                    const none = hits.items.len == 0;
                    editor.Runtime.freeHits(gpa, hits);
                    if (none) {
                        ui.clearReplaceQuery(gpa);
                        return ui.say(gpa, "no matches for \"{s}\"", .{text});
                    }
                    try ui.prompt.show(gpa, .project_replace_with, "");
                },
                .project_replace_with => {
                    const with = try gpa.dupe(u8, pr.text());
                    defer gpa.free(with);
                    const query = try ui.replace_query.toOwnedSlice(gpa);
                    defer gpa.free(query);
                    ui.replace_query = .empty;
                    pr.hide(gpa);
                    try ui.replaceInProject(gpa, rt, query, with);
                },
                .rename => {
                    const text = try gpa.dupe(u8, pr.text());
                    defer gpa.free(text);
                    pr.hide(gpa);
                    if (text.len > 0) try rt.run(.{ .rename = text }); // the runtime says what happened
                },
                .debug_watch, .debug_eval => {
                    // the pane's prompts: Enter runs `watch_add` / `eval` with the text (empty does nothing); the host's tests specify it
                    const kind = pr.kind;
                    const text = try gpa.dupe(u8, pr.text());
                    defer gpa.free(text);
                    pr.hide(gpa);
                    if (text.len > 0) {
                        const what: editor.DebugInspect = switch (kind) {
                            .debug_watch => .{ .watch_add = text },
                            else => .{ .eval = text },
                        };
                        try rt.run(.{ .debug_inspect = what });
                    }
                },
                .debug_input => {
                    const text = try gpa.dupe(u8, pr.text());
                    defer gpa.free(text);
                    pr.hide(gpa);
                    try rt.run(.{ .debug_inspect = .{ .program_input = text } });
                },
                .tree_new_file, .tree_new_folder, .tree_rename, .tree_delete => {
                    const kind = pr.kind;
                    const text = try gpa.dupe(u8, pr.text());
                    defer gpa.free(text);
                    pr.hide(gpa);
                    try ui.treeAnswer(gpa, rt, kind, text);
                },
                .agent_model, .agent_command => {
                    const kind = pr.kind;
                    const text = try gpa.dupe(u8, pr.text());
                    defer gpa.free(text);
                    pr.hide(gpa);
                    try rt.run(if (kind == .agent_model) .{ .agent_set_model = text } else .{ .agent_set_command = text });
                },
                .mark_note => {
                    // the note of the mark on the caret's line (the mark is made when there is none); an empty note leaves the mark with none
                    const text = try gpa.dupe(u8, pr.text());
                    defer gpa.free(text);
                    pr.hide(gpa);
                    try rt.run(.{ .mark_note = text });
                },
                .debug_condition, .debug_log => {
                    // an empty text clears the condition or the message
                    const kind = pr.kind;
                    const text = try gpa.dupe(u8, pr.text());
                    defer gpa.free(text);
                    pr.hide(gpa);
                    const at: editor.BreakpointText = .{ .index = ui.debug_edit, .text = text };
                    try rt.run(.{ .debug_inspect = if (kind == .debug_condition) .{ .breakpoint_condition = at } else .{ .breakpoint_log = at } });
                },
                .workspace_symbols => {
                    const text = try gpa.dupe(u8, pr.text());
                    defer gpa.free(text);
                    pr.hide(gpa);
                    if (text.len > 0) try rt.run(.{ .workspace_symbols = text }); // the runtime says what happened
                },
                .project_search => {
                    const text = try gpa.dupe(u8, pr.text());
                    defer gpa.free(text);
                    pr.hide(gpa);
                    if (text.len > 0) try ui.runProjectSearch(gpa, rt, text);
                },
                .open_path, .save_as, .set_root => {
                    const kind = pr.kind;
                    const text = try gpa.dupe(u8, pr.text());
                    defer gpa.free(text);
                    pr.hide(gpa);
                    if (text.len > 0) try rt.run(.{ .file = switch (kind) {
                        .open_path => .{ .open = text },
                        .save_as => .{ .save_as = text },
                        else => .{ .set_root = text },
                    } });
                    if (kind == .save_as) try guards.savedAs(ui, gpa, rt);
                },
            },
            .backspace => pr.backspace(),
            .delete => pr.delete(),
            .left => pr.left(),
            .right => pr.right(),
            .home => pr.home(),
            .end => pr.end(),
            .kill_line => pr.clear(),
            .text => |t| try pr.insert(gpa, t),
            .toggle_case => ui.match_case = !ui.match_case,
            .toggle_word => ui.whole_word = !ui.whole_word,
            .toggle_regex => ui.regex = !ui.regex,
            .up, .down, .page_up, .page_down => {},
            .tab => try ui.pathTab(gpa, rt),
        }
        // The path suggestions follow the prompt's text; a Tab keeps the listing it is cycling (it is not listed again).
        if (nav != .tab) {
            if (pr.open) try ui.rebuildPathListing(gpa, rt) else ui.freePathListing(gpa);
        }
        // the find bar searches as it is typed, and again when an option changes
        if (finding and pr.open and nav != .escape and nav != .enter) try ui.runSearch(gpa, rt);
    }

    // ---- search ----

    /// Opens the find bar: on the selected text if there is a short one-line selection, else on the last text searched for.
    pub fn openFind(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        var initial: []const u8 = ui.last_query.items;
        const selected = try rt.copyText(gpa);
        defer if (selected) |t| gpa.free(t);
        if (selected) |t| {
            if (t.len <= 200 and std.mem.indexOfScalar(u8, t, '\n') == null) initial = t;
        }
        try ui.prompt.show(gpa, .find, initial);
        if (initial.len > 0) try ui.runSearch(gpa, rt);
    }

    /// Sets the search to what the find bar holds.
    fn runSearch(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        const text = ui.prompt.text();
        ui.last_query.clearRetainingCapacity();
        try ui.last_query.appendSlice(gpa, text);
        try rt.run(.{ .search = .{
            .query = text,
            .case = if (ui.match_case) .sensitive else .smart,
            .whole_word = ui.whole_word,
            .regex = ui.regex,
        } });
    }

    /// Asks what to replace with. There has to be a search whose matches are the ones to replace.
    pub fn openReplace(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, all: bool) !void {
        if (!rt.searchStatus().active) return ui.say(gpa, "nothing to replace: search first (Ctrl+F)", .{});
        try ui.prompt.show(gpa, if (all) .replace_all else .replace, "");
    }

    fn replaceWith(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, text: []const u8, all: bool) !void {
        const before = rt.searchStatus();
        if (all) {
            try rt.run(.{ .replace_all = text });
            try ui.say(gpa, "replaced {d} matches", .{before.count});
        } else if (before.index == 0) {
            try ui.say(gpa, "no match to replace", .{});
        } else {
            try rt.run(.{ .replace_current = text });
            const after = rt.searchStatus();
            try ui.say(gpa, "replaced one; {d} left", .{after.count});
        }
    }

    /// Esc outside a prompt: it leaves a focused dock first (the dock stays open; the panes get the focus back), then dismisses a visible hover
    /// box, then ends a search (and the host leaves the carets alone); false if none applies.
    pub fn escape(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !bool {
        _ = gpa;
        if (ui.leaveDock(rt)) return true;
        if (ui.hover_visible) {
            ui.hoverDismiss();
            rt.clearHover(); // forgotten, not just hidden: asking again must show it again
            return true;
        }
        if (!rt.searchStatus().active) return false;
        try rt.run(.search_clear);
        return true;
    }

    /// What the prompt's title says now: for the find bar, its options and where the search stands ("Find Aa .* 3/12"); for
    /// search in files and the first step of replace in files, the same options without a count ("Search in files .*", "Replace in
    /// files .*"). The options always read case, word, regex.
    pub fn promptTitle(ui: *const Ui, status: editor.SearchStatus, buf: []u8) []const u8 {
        const base = ui.prompt.title();
        const case = if (ui.match_case) " Aa" else "";
        const word = if (ui.whole_word) " word" else "";
        const re = if (ui.regex) " .*" else "";
        if (ui.prompt.kind == .project_search or ui.prompt.kind == .project_replace)
            return std.fmt.bufPrint(buf, "{s}{s}{s}{s}", .{ base, case, word, re }) catch base;
        if (ui.prompt.kind != .find) return base;
        const text = if (ui.prompt.text().len == 0)
            std.fmt.bufPrint(buf, "{s}{s}{s}{s}", .{ base, case, word, re })
        else if (status.invalid)
            std.fmt.bufPrint(buf, "{s}{s}{s}{s} (invalid pattern)", .{ base, case, word, re })
        else if (status.count == 0)
            std.fmt.bufPrint(buf, "{s}{s}{s}{s} (no match)", .{ base, case, word, re })
        else
            std.fmt.bufPrint(buf, "{s}{s}{s}{s} {d}/{d}{s}", .{ base, case, word, re, status.index, status.count, if (status.truncated) "+" else "" });
        return text catch base;
    }

    /// What a host draws between the prompt's title and the text typed into it. A form's title reads with a colon ("Save as:
    /// notes.txt"); the rename prompt's title is a sentence, so it reads with a space ("Rename to notes.txt").
    pub fn promptGap(ui: *const Ui) []const u8 {
        return if (ui.prompt.kind == .rename) " " else ": ";
    }

    /// The file picker: type to filter, Up and Down move, Enter opens or goes into a directory, Backspace goes up.
    fn filesKey(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, nav: Nav) !void {
        const fp = &ui.files;
        switch (nav) {
            .escape => fp.hide(gpa),
            .up => fp.move(-1),
            .down => fp.move(1),
            .page_up => fp.move(-10),
            .page_down => fp.move(10),
            .enter => if (try fp.enter(gpa, rt)) |path| {
                defer gpa.free(path);
                fp.hide(gpa);
                try rt.run(.{ .file = .{ .open = path } });
            },
            .backspace => try fp.backspace(gpa, rt),
            .text => |t| try fp.type_(gpa, t),
            .tab => if (fp.filter.items.len > 0) try fp.tab(gpa, rt),
            .left, .right, .home, .end, .delete, .kill_line, .toggle_case, .toggle_word, .toggle_regex => {},
        }
    }

    /// The buffer picker: Up and Down move, Enter switches to the selected buffer, Esc leaves.
    fn bufferKey(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, nav: Nav) !void {
        switch (nav) {
            .escape => ui.picker.hide(gpa),
            .up => ui.picker.move(-1),
            .down => ui.picker.move(1),
            .enter => {
                if (ui.picker.chosen()) |id| try rt.run(.{ .buffer = .{ .switch_to = id } });
                ui.picker.hide(gpa);
            },
            else => {},
        }
    }

    // ---- completion ----

    /// Whether the completion list is open and so takes keys first.
    pub fn completing(ui: *const Ui, rt: *const editor.Runtime) bool {
        _ = ui;
        return rt.available(.completion_accept);
    }

    /// A key while the completion list is open: Down and Up move in it, Enter and Tab put the selected one in, Esc closes it. Any other
    /// key is not the list's (false): it goes on to the editor, and the list narrows or closes by itself as the text and the caret change.
    pub fn completionKey(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, nav: Nav) !bool {
        _ = .{ ui, gpa };
        switch (nav) {
            .down => try rt.run(.completion_next),
            .up => try rt.run(.completion_previous),
            .enter, .tab => try rt.run(.completion_accept),
            .escape => try rt.run(.completion_dismiss),
            else => return false,
        }
        return true;
    }

    /// Asks for completions at the caret; says so when there is nobody to ask (no language server for this file).
    pub fn complete(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        if (!rt.available(.complete)) return ui.say(gpa, "no completion here: no language server for this file", .{});
        try rt.run(.complete);
    }

    // ---- the language server's navigation ----

    /// What a key for the language server asks for.
    pub const Language = enum { hover, definition, back };

    /// A key for the language server's navigation. Says so when there is nothing to ask (no ready server for this file, nowhere to go back to).
    pub fn language(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, what: Language) !void {
        const cmd: editor.Command = switch (what) {
            .hover => .hover,
            .definition => .definition,
            .back => .definition_back,
        };
        if (!rt.available(cmd)) {
            return ui.say(gpa, "{s}", .{if (what == .back) "nowhere to go back to" else "no language server for this file"});
        }
        try rt.run(cmd);
    }

    // ---- debugging ----

    /// What a debugging key asks for. `run` is F5: start when there is no session, continue when the program is stopped.
    pub const Debug = enum { breakpoint, run, next, step_in, step_out, stop };

    /// A debugging key. The runtime says in its status message when it cannot (not stopped, debugging off, no launch file), so the command is
    /// always run: the host shows `snapshot.debug_message`. `run` (F5) continues a stopped program; otherwise `Runtime.launchPlan` says whether
    /// to start the last or default configuration without asking, or to open the launch picker (`LaunchList.problem` and `no_file`: a bad file
    /// and a `launch_default` other than `ask` let the runtime say why there is nothing to start).
    pub fn debug(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, what: Debug) !void {
        switch (what) {
            .breakpoint => try rt.run(.debug_breakpoint),
            .run => {
                if (rt.available(.debug_continue)) return rt.run(.debug_continue);
                var list = try rt.launchList(gpa);
                defer list.deinit(gpa);
                switch (try rt.launchPlan(gpa)) {
                    .start_last, .start_default => try rt.run(.debug_start),
                    .pick => {
                        // A bad file says its line, and no file with a setting other than `ask` is the runtime's to answer: it does what the
                        // setting says or says there is none. What is left is a choice only the user can make: the picker.
                        if (list.problem.len > 0) return rt.run(.debug_start);
                        if (!list.present and list.no_file != .ask) return rt.run(.debug_start);
                        try ui.showLaunchPicker(gpa, rt);
                    },
                }
            },
            .next => try rt.run(.debug_next),
            .step_in => try rt.run(.debug_step_in),
            .step_out => try rt.run(.debug_step_out),
            .stop => try rt.run(.debug_stop),
        }
    }

    // ---- chords ----

    /// A letter after the leader. The keys that are not letters (Esc, Backspace, the arrows, Enter) are `chordNav`'s.
    pub fn chordLetter(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, letter: u21) !void {
        switch (ui.chord.press(letter)) {
            .pending, .cancelled => {},
            .run => |binding| try ui.runChord(gpa, rt, binding),
        }
    }

    /// Runs a binding a chord settled on, exactly as its letter does: the quit guard is cleared for anything but the leader's own quit.
    fn runChord(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, binding: keymap.Binding) !void {
        try ui.runBinding(gpa, rt, binding);
    }

    /// A key that is not a letter, while a chord is in progress. Esc leaves the chord; Backspace and Left go up one level (out of the chord
    /// from the first menu); Up and Down move the selected row (wrapping), Home and End select the first and the last; Right goes into the
    /// selected menu (and does nothing on an action); Enter goes into a menu or runs the selected action exactly as pressing its letter would
    /// (an action that does not apply right now is not run, and the chord ends). Returns whether the key was the chord's; for any other key
    /// (text, Page Up, ...) it returns false and changes nothing, and the host leaves the chord.
    pub fn chordNav(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, n: Nav) !bool {
        switch (n) {
            .escape => ui.chord.cancel(),
            .backspace, .left => ui.chord.back(),
            .up => ui.chord.move(-1),
            .down => ui.chord.move(1),
            .home => ui.chord.selectEdge(false),
            .end => ui.chord.selectEdge(true),
            .right => switch (ui.chord.activate(true)) {
                .pending, .cancelled => {},
                .run => |binding| try ui.runChord(gpa, rt, binding),
            },
            .enter => switch (ui.chord.activate(false)) {
                .pending, .cancelled => {},
                .run => |binding| try ui.runChord(gpa, rt, binding),
            },
            else => return false,
        }
        return true;
    }

    /// Runs what a chord asked for: an editor action if it applies right now (the file ones are the runtime's), or a
    /// shell action.
    pub fn runBinding(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, binding: keymap.Binding) !void {
        switch (binding) {
            .editor => |id| {
                // A terminal has no view: its `view.close` is the pane close, whether or not the editor's own command applies right now
                // (with one file pane it does not, and the terminal must still close).
                if (std.mem.eql(u8, id, "view.close") and ui.hostPaneFocused())
                    return ui.paneAction(gpa, rt, .close);
                // what could lose work asks first (`guards.zig`)
                if (std.mem.eql(u8, id, "buffer.close")) return guards.closeCurrent(ui, gpa, rt);
                if (std.mem.eql(u8, id, "file.reload")) return guards.reload(ui, gpa, rt);
                if (editor.actions.byId(id)) |action| {
                    if (!rt.available(action.command)) return;
                    if (std.mem.eql(u8, id, "file.save")) return guards.save(ui, gpa, rt);
                    try rt.run(action.command);
                }
            },
            .shell => |s| switch (s) {
                .quit => try ui.requestQuit(gpa, rt),
                .buffer_list => ui.picker.show(gpa, try rt.buffers(gpa)),
                .file_open => try ui.openFilePicker(gpa, rt),
                .recent_files => try recent.show(ui, gpa, rt, .files),
                .changed_files => try changed.show(ui, gpa, rt),
                .marks_list => try keymap.marks.show(ui, gpa, rt),
                .mark_note_prompt => try ui.prompt.show(gpa, .mark_note, ""),
                .recent_dirs => try recent.show(ui, gpa, rt, .dirs),
                .copy_path, .copy_relative_path => if (rt.currentPath()) |path| {
                    try row_actions.copy(ui, gpa, rt, path, s == .copy_relative_path);
                } else try ui.say(gpa, "this buffer has no file", .{}),
                .diagnostics => try ui.showDiagnostics(gpa, rt),
                .last_places => try ui.reopenPlaces(gpa),
                .workspace_symbols => try ui.prompt.show(gpa, .workspace_symbols, ""),
                .changes => try ui.showPlaces(gpa, rt, .changes),
                .breakpoints => try ui.showPlaces(gpa, rt, .breakpoints),
                .file_open_path => {
                    try ui.prompt.show(gpa, .open_path, "");
                    try ui.rebuildPathListing(gpa, rt);
                },
                .file_save_as => {
                    ui.after_save_as = null;
                    try ui.prompt.show(gpa, .save_as, rt.currentPath() orelse "");
                    try ui.rebuildPathListing(gpa, rt);
                },
                .file_set_root => {
                    try ui.prompt.show(gpa, .set_root, rt.root);
                    try ui.rebuildPathListing(gpa, rt);
                },
                .find => try ui.openFind(gpa, rt),
                .replace => try ui.openReplace(gpa, rt, false),
                .replace_all => try ui.openReplace(gpa, rt, true),
                .copy => try ui.copy(gpa, rt),
                .cut => try ui.cut(gpa, rt),
                .paste => try ui.paste(gpa, rt),
                .copy_system => try ui.copySystem(gpa, rt, false),
                .cut_system => try ui.copySystem(gpa, rt, true),
                .paste_system => try ui.pasteSystem(gpa, rt),
                .palette => try ui.openPalette(gpa, rt),
                .quick_open => try ui.openQuickOpen(gpa, rt),
                .goto_line => try ui.prompt.show(gpa, .goto_line, ""),
                .project_search => try ui.prompt.show(gpa, .project_search, ""),
                .project_replace => {
                    ui.clearReplaceQuery(gpa);
                    try ui.prompt.show(gpa, .project_replace, "");
                },
                .rename => {
                    if (!rt.available(.{ .rename = "x" }))
                        return ui.say(gpa, "no rename here: no language server for this file", .{});
                    const word = (try rt.wordAtCaret(gpa)) orelse
                        return ui.say(gpa, "no name under the caret to rename", .{});
                    defer gpa.free(word);
                    try ui.prompt.show(gpa, .rename, word);
                },
                .listen_drop => {
                    var names: [256]u8 = undefined;
                    const l = ui.listen orelse return ui.say(gpa, "not listening here: the terminal editor does, started with --listen", .{});
                    const st = l.status(l.ctx, &names);
                    if (!st.listening) return ui.say(gpa, "not listening", .{});
                    if (st.paused) return ui.say(gpa, "already paused: Alt+K i r lets agents connect again", .{});
                    const n = l.drop(l.ctx);
                    if (n == 0) return ui.say(gpa, "no program is attached; new connections are refused until Alt+K i r", .{});
                    try ui.say(gpa, "disconnected {d} program{s}; new connections are refused until Alt+K i r", .{ n, if (n == 1) "" else "s" });
                },
                .listen_resume => {
                    var names: [256]u8 = undefined;
                    const l = ui.listen orelse return ui.say(gpa, "not listening here: the terminal editor does, started with --listen", .{});
                    const st = l.status(l.ctx, &names);
                    if (!st.listening) return ui.say(gpa, "not listening", .{});
                    if (!st.paused) return ui.say(gpa, "not paused: agents may connect", .{});
                    l.allow(l.ctx);
                    try ui.say(gpa, "agents may connect again", .{});
                },
                .agent_model => try ui.showAgentModels(gpa, rt),
                .agent_program => try ui.showAgents(gpa, rt),
                .proposal_show, .proposal_accept, .proposal_reject => |action| {
                    if (action == .proposal_show) return ui.reviewOpen(gpa, rt);
                    const l = ui.listen orelse return ui.say(gpa, "no proposals here: an editor listens when an agent is set (LCOD_ACP) or with --listen", .{});
                    var out: [400]u8 = undefined;
                    const what: Review = switch (action) {
                        .proposal_show => .show,
                        .proposal_accept => .accept,
                        else => .reject,
                    };
                    try ui.say(gpa, "{s}", .{l.review(l.ctx, rt, what, 0, &out)});
                },
                .listen_stop => {
                    var names: [256]u8 = undefined;
                    const l = ui.listen orelse return ui.say(gpa, "not listening here: the terminal editor does, started with --listen", .{});
                    if (!l.status(l.ctx, &names).listening) return ui.say(gpa, "not listening", .{});
                    l.stop(l.ctx);
                    try ui.say(gpa, "stopped listening: the socket is closed", .{});
                },
                .syntax_next_density => try ui.cycleSyntax(gpa, .density),
                .syntax_next_variant => try ui.cycleSyntax(gpa, .variant),
                .syntax_pick => try ui.openSyntaxPicker(gpa),
                .languages => try ui.showLanguages(gpa, rt),
                .launch_pick => try ui.showLaunchPicker(gpa, rt),
                .theme_pick => try ui.showThemePicker(gpa, rt),
                .theme_reload => try ui.askThemeReload(gpa),
                // The window editor's terminals: the terminal editor has none, and says so.
                .terminal_open => {
                    if (!ui.terminal_supported) return ui.say(gpa, "terminal panes are a window editor feature", .{});
                    ui.terminal_request = .{ .open = .down };
                },
                .terminal_lock => {
                    if (!ui.terminal_supported) return ui.say(gpa, "terminal panes are a window editor feature", .{});
                    if (!ui.hostPaneFocused()) return ui.say(gpa, "no terminal has the focus to lock", .{});
                    ui.terminal_request = .lock;
                },
                .font_bigger => try ui.askFont(gpa, .bigger),
                .font_smaller => try ui.askFont(gpa, .smaller),
                .font_reset => try ui.askFont(gpa, .reset),
                .buffer_mode => try ui.bufferModeBegin(gpa),
                .buffer_close_all => try guards.closeMany(ui, gpa, rt, .all),
                .buffer_close_others => try guards.closeMany(ui, gpa, rt, .others),
                .buffer_close_saved => try guards.closeMany(ui, gpa, rt, .saved),
                .pane_mode => try ui.paneModeBegin(gpa),
                .pane_resize => try ui.paneResizeBegin(gpa),
                .pane_split_left => try ui.paneAction(gpa, rt, .{ .split = .left }),
                .pane_split_right => try ui.paneAction(gpa, rt, .{ .split = .right }),
                .pane_split_up => try ui.paneAction(gpa, rt, .{ .split = .up }),
                .pane_split_down => try ui.paneAction(gpa, rt, .{ .split = .down }),
                .pane_focus_left => try ui.paneAction(gpa, rt, .{ .focus = .left }),
                .pane_focus_right => try ui.paneAction(gpa, rt, .{ .focus = .right }),
                .pane_focus_up => try ui.paneAction(gpa, rt, .{ .focus = .up }),
                .pane_focus_down => try ui.paneAction(gpa, rt, .{ .focus = .down }),
                .pane_exchange_left => try ui.paneAction(gpa, rt, .{ .exchange = .left }),
                .pane_exchange_right => try ui.paneAction(gpa, rt, .{ .exchange = .right }),
                .pane_exchange_up => try ui.paneAction(gpa, rt, .{ .exchange = .up }),
                .pane_exchange_down => try ui.paneAction(gpa, rt, .{ .exchange = .down }),
                .pane_move => try ui.paneMoveBegin(gpa, rt),
                .diff_pane => try ui.togglePanel(gpa, rt, .diff),
                .agent_pane => try ui.togglePanel(gpa, rt, .agent),
                .files_pane => try ui.togglePanel(gpa, rt, .files),
                .dock_tab_next => try ui.paneAction(gpa, rt, .{ .dock_tab = 1 }),
                .dock_tab_previous => try ui.paneAction(gpa, rt, .{ .dock_tab = -1 }),
                .dock_left => try ui.paneAction(gpa, rt, .{ .dock_toggle = .left }),
                .dock_right => try ui.paneAction(gpa, rt, .{ .dock_toggle = .right }),
                .dock_bottom => try ui.paneAction(gpa, rt, .{ .dock_toggle = .bottom }),
                .dock_send_left => try ui.paneAction(gpa, rt, .{ .dock_send = .left }),
                .dock_send_right => try ui.paneAction(gpa, rt, .{ .dock_send = .right }),
                .dock_send_bottom => try ui.paneAction(gpa, rt, .{ .dock_send = .bottom }),
            },
        }
    }

    // ---- panes (split views) ----

    /// What a pane command is, whichever way it came (a chord, the `Alt+W` mode, a key).
    pub const PaneAction = union(enum) {
        /// A new pane on that side of the focused one, showing a copy of its view; it takes the focus. Refused at `keymap.panes.max_panes`.
        split: keymap.panes.Dir,
        /// The focus goes to the neighbouring pane on that side; nothing at the window's edge.
        focus: keymap.panes.Dir,
        /// The focused pane and its neighbour on that side trade places (the focus stays with the same view).
        exchange: keymap.panes.Dir,
        /// Closes the focused pane (its view; the file stays open). Says so, and does nothing, when it is the only pane.
        close,
        /// Shows the dock, or hides it when it is shown; showing it gives it the focus.
        dock_toggle: keymap.panes.Dock,
        /// The focused dock's contents go to that dock (the focus follows them). Says so when no dock has the focus.
        dock_send: keymap.panes.Dock,
        /// The focused dock (or, with the focus in the panes, the open dock on the left, right, then bottom that has tabs to step through) shows its next tab (1) or the previous one (-1).
        dock_tab: i2,
    };

    /// A key while the `Alt+W` mode is on, as the host reads it.
    pub const PaneKey = union(enum) {
        arrow: struct { dir: keymap.panes.Dir, shift: bool },
        letter: u21,
        escape,
        /// Enter: makes the chosen placement in the move mode.
        enter,
        other,
    };

    /// The move mode (`Alt+W m`): the pane being moved and the placement chosen so far.
    pub const Move = struct { pane: u32, spot: ?keymap.panes.Spot = null };

    /// Starts the move mode for the focused pane. Says why not when there is nothing to move it to, or a dock has the focus.
    pub fn paneMoveBegin(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        if (ui.dockFocused() != null)
            return ui.say(gpa, "a dock has the focus: it moves with Alt+Shift+1/2/3", .{});
        const layout = ui.paneBackend();
        const mover = layout.mover orelse return ui.say(gpa, "moving panes is not available here", .{});
        const pane = mover.source(layout.ctx, rt.focusedView()) orelse
            return ui.say(gpa, "only pane: nothing to move", .{});
        var buf: [keymap.panes.max_spots]keymap.panes.Spot = undefined;
        if (mover.spots(layout.ctx, pane, &buf).len == 0)
            return ui.say(gpa, "only pane: nothing to move", .{});
        ui.pane_mode = false;
        ui.pane_resize = false;
        ui.dock_mode = false;
        ui.buffer_mode = false;
        ui.move = .{ .pane = pane };
    }

    /// Where the chosen placement is now (the layout may have changed since it was chosen); null with nothing chosen. Hosts draw it.
    pub fn moveTarget(ui: *Ui) ?keymap.panes.Rect {
        const move = ui.move orelse return null;
        const chosen = move.spot orelse return null;
        const layout = ui.paneBackend();
        const mover = layout.mover orelse {
            ui.move = null;
            return null;
        };
        if (mover.rect(layout.ctx, move.pane) == null) {
            ui.move = null; // the pane itself is gone: there is nothing left to move
            return null;
        }
        var buf: [keymap.panes.max_spots]keymap.panes.Spot = undefined;
        for (mover.spots(layout.ctx, move.pane, &buf)) |spot| {
            if (spot.target == chosen.target and spot.side == chosen.side) return spot.rect;
        }
        ui.move.?.spot = null; // the target is gone (or no longer offers that place): nothing chosen
        return null;
    }

    /// How big the place for the panes is, in the host's units (cells, or pixels), and the gap between panes (where the host draws a seam). Call it
    /// when the window is laid out, before `syncPanes` and `placedPanes`.
    pub fn setPaneArea(ui: *Ui, area: keymap.panes.Rect, gap: u32) void {
        ui.pane_area = area;
        ui.pane_gap = gap;
    }

    /// Makes the pane tree follow the core's views: the first call makes it with one pane for the focused view; a view the tree does not have goes
    /// beside `pane_last_focus` on the side `pane_split_dir` says (then it goes back to `.right`); a pane whose view is gone is closed. When the tree is
    /// full (`max_panes`) a view that has no pane is closed in the core again and the message says so. Call it after every command and each frame.
    pub fn syncPanes(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        const focused = rt.focusedView();
        if (ui.pane_backend == null and ui.panes == null) ui.panes = keymap.panes.Layout.init(gpa, focused) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // `init` appends one leaf: nothing else can fail.
            error.UnknownView, error.DuplicateView, error.TooManyPanes, error.LastPane => unreachable,
        };
        const layout = ui.paneBackend();

        var listed: [keymap.panes.max_panes]editor.ViewId = undefined;
        const have = layout.list(&listed);
        const views = try rt.views(gpa);
        defer gpa.free(views);

        // This runs every frame: when every pane's view is shown and every shown view has a pane, there is nothing to do.
        var same = have.len == views.len;
        if (same) for (views) |v| {
            if (!layout.contains(v.id)) {
                same = false;
                break;
            }
        };
        if (same) {
            ui.pane_last_focus = focused;
            return;
        }

        // A pane whose view is gone goes. Collect them first: closing one moves the nodes of the others.
        var gone: [keymap.panes.max_panes]editor.ViewId = undefined;
        var n_gone: usize = 0;
        for (have) |pane_view| {
            var shown = false;
            for (views) |v| {
                if (v.id == pane_view) {
                    shown = true;
                    break;
                }
            }
            if (!shown) {
                gone[n_gone] = pane_view;
                n_gone += 1;
            }
        }
        for (gone[0..n_gone]) |view| layout.close(view) catch {};

        // Any pane will do when both the last focus and the focused view have no pane (the first sync, or every view replaced).
        var fallback: editor.ViewId = focused;
        if (!layout.contains(fallback)) {
            var again: [keymap.panes.max_panes]editor.ViewId = undefined;
            const left = layout.list(&again);
            if (left.len > 0) fallback = left[0];
        }

        // A shown view the tree does not have goes beside the view that had the focus at the last sync, on the side asked.
        for (views) |v| {
            if (layout.contains(v.id)) continue;
            var target = fallback;
            if (ui.pane_last_focus) |last| {
                if (layout.contains(last)) target = last;
            }
            if (!layout.contains(target)) target = fallback;
            layout.split(target, ui.pane_split_dir, v.id) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooManyPanes => {
                    // The tree is full: the new view (it has the focus) goes from the core again.
                    try rt.run(.{ .view = .close });
                    try ui.say(gpa, "at most {d} panes", .{layout.limit()});
                    break;
                },
                // `target` and `v.id` were checked just above: these cannot happen.
                error.UnknownView, error.DuplicateView, error.LastPane => continue,
            };
            ui.pane_split_dir = .right;
        }
        ui.pane_last_focus = rt.focusedView();
    }

    /// The layout the pane actions go through: the host's (`pane_backend`), or the terminal's cell tree kept in `panes`.
    pub fn paneBackend(ui: *Ui) keymap.panes.Backend {
        return ui.pane_backend orelse .{ .ctx = ui, .vt = &cell_backend, .docks = &cell_docks, .mover = &cell_mover };
    }

    /// Where each pane is, in the order of the tree, for the area `setPaneArea` gave less what the docks take: what a host draws. Empty before the first `syncPanes`.
    pub fn placedPanes(ui: *const Ui, out: *[keymap.panes.max_panes]keymap.panes.Placed) []keymap.panes.Placed {
        if (ui.panes) |*layout| return layout.place(ui.paneArea(), ui.pane_gap, out);
        return out[0..0];
    }

    /// The part of the pane area the panes themselves get: the whole of it, less the open docks.
    fn paneArea(ui: *const Ui) keymap.panes.Rect {
        if (ui.pane_backend != null) return ui.pane_area; // the host's own layout places its own
        return ui.docks.room(ui.pane_area, ui.pane_gap).panes;
    }

    /// One open dock, placed: where it is, and whether it holds the focus. What a dock shows is the host's (an empty dock shows its name and that it is empty).
    pub const PlacedDock = struct { dock: keymap.panes.Dock, rect: keymap.panes.Rect, focused: bool };

    /// The open docks, left, right, bottom, with their rectangles in the pane area (`setPaneArea`); the panes of `placedPanes` lie in what they leave. For a host
    /// with its own layout (`pane_backend`) this is empty: it places its own.
    pub fn placedDocks(ui: *const Ui, out: *[3]PlacedDock) []PlacedDock {
        if (ui.pane_backend != null) return out[0..0]; // the host places its own
        const room = ui.docks.room(ui.pane_area, ui.pane_gap);
        var n: usize = 0;
        for (keymap.panes.Dock.all) |d| {
            const rect = room.docks[d.index()] orelse continue;
            out[n] = .{ .dock = d, .rect = rect, .focused = ui.docks.focus == d };
            n += 1;
        }
        return out[0..n];
    }

    /// How many rows of a dock's contents there are (its rectangle less the title row); 0 when it is closed. For the page keys of the debug pane.
    pub fn dockRows(ui: *Ui, d: keymap.panes.Dock) usize {
        var buf: [3]PlacedDock = undefined;
        for (ui.placedDocks(&buf)) |p| if (p.dock == d) return if (p.rect.h > 1) p.rect.h - 1 else 0;
        return 0;
    }

    pub const TerminalRequest = union(enum) {
        /// A new terminal on that side of the focused pane, with the focus.
        open: keymap.panes.Dir,
        /// Lock the focused terminal.
        lock,
        /// The clipboard's text to the focused terminal.
        paste,
        /// The focused terminal's selection to the clipboard.
        copy,
    };

    pub fn takeTerminalRequest(ui: *Ui) ?TerminalRequest {
        const request = ui.terminal_request;
        ui.terminal_request = null;
        return request;
    }

    /// A pane without a view (a terminal) has the focus.
    pub fn hostPaneFocused(ui: *Ui) bool {
        const host = ui.paneBackend().host orelse return false;
        return host.vt.focused(host.ctx);
    }

    /// The dock that has the focus (so typing must not reach a buffer: an empty dock takes no text), for either kind of layout.
    pub fn dockFocused(ui: *Ui) ?keymap.panes.Dock {
        const docks = ui.paneBackend().docks orelse return null;
        return docks.focused(ui.paneBackend().ctx);
    }

    /// Whether the dock is shown.
    pub fn dockOpen(ui: *Ui, d: keymap.panes.Dock) bool {
        const docks = ui.paneBackend().docks orelse return false;
        return docks.is_open(ui.paneBackend().ctx, d);
    }

    /// Gives the focus back to the panes from the focused dock (the dock stays open; the core's focus never left the pane it had).
    /// False when no dock has the focus. Esc uses it; a click in a pane does the same by itself.
    pub fn leaveDock(ui: *Ui, rt: *const editor.Runtime) bool {
        const d = ui.dockFocused() orelse return false;
        const layout = ui.paneBackend();
        const docks = layout.docks orelse return false;
        const toward: keymap.panes.Dir = switch (d) {
            .left => .right,
            .right => .left,
            .bottom => .up,
        };
        return docks.focus_toward(layout.ctx, rt.focusedView(), toward);
    }

    /// After a focus move inside the host's layout: when it landed on another view's pane the core is told, or the next frame would take the
    /// focus back to the core's view.
    fn focusLanded(_: *Ui, rt: *editor.Runtime, layout: keymap.panes.Backend) !void {
        const host = layout.host orelse return;
        const view_at = host.vt.view orelse return;
        const view = view_at(host.ctx) orelse return;
        if (view != rt.focusedView()) try rt.run(.{ .view = .{ .focus = view } });
    }

    /// Runs a pane command (see `PaneAction`), and keeps the tree following the views (`syncPanes`).
    pub fn paneAction(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, action: PaneAction) !void {
        try ui.syncPanes(gpa, rt); // a tree that has not been made yet is made here
        const layout = ui.paneBackend();
        switch (action) {
            .split => |dir| {
                // A terminal has the focus: the host opens another terminal on that side.
                if (ui.hostPaneFocused()) {
                    ui.terminal_request = .{ .open = dir };
                    return;
                }
                if (layout.count() >= layout.limit())
                    return ui.say(gpa, "at most {d} panes", .{layout.limit()});
                ui.pane_split_dir = dir;
                try rt.run(.{ .view = .split });
                try ui.syncPanes(gpa, rt);
            },
            .focus => |dir| {
                const docks = layout.docks;
                // From a terminal, as from a dock, the focus goes to what lies that way, and never to a pane's neighbour of the core's view.
                if (ui.hostPaneFocused()) {
                    if (docks) |dv| _ = dv.focus_toward(layout.ctx, rt.focusedView(), dir);
                    return ui.focusLanded(rt, layout);
                }
                // From a dock the focus goes to the dock or the panes that lie that way, and never to a pane's neighbour.
                if (docks) |dv| {
                    if (dv.focused(layout.ctx) != null) {
                        _ = dv.focus_toward(layout.ctx, rt.focusedView(), dir);
                        return ui.focusLanded(rt, layout);
                    }
                }
                const here = rt.focusedView();
                if (layout.neighbour(here, dir)) |next| {
                    if (next == here) return;
                    try rt.run(.{ .view = .{ .focus = next } });
                    return;
                }
                // No pane that way: an open dock beyond the pane area's edge, when there is one.
                if (docks) |dv| _ = dv.focus_toward(layout.ctx, here, dir);
            },
            .exchange => |dir| {
                // A terminal has the focus: its pane is the one that moves.
                if (ui.hostPaneFocused()) {
                    if (layout.host) |h| _ = h.vt.exchange(h.ctx, dir);
                    return;
                }
                // The focus stays with the same view: it is the pane that moves.
                _ = layout.exchange(rt.focusedView(), dir);
            },
            .dock_toggle => |d| {
                const docks = layout.docks orelse return ui.say(gpa, "docks are not available here", .{});
                docks.toggle(layout.ctx, d);
            },
            .dock_send => |to| {
                const docks = layout.docks orelse return ui.say(gpa, "docks are not available here", .{});
                const from = docks.focused(layout.ctx);
                if (docks.send(layout.ctx, to)) {
                    if (from) |f| ui.dock_tabs.swap(f, to);
                    return;
                }
                if (docks.focused(layout.ctx) == null)
                    return ui.say(gpa, "no dock has the focus: nothing to send", .{});
            },
            .dock_tab => |delta| {
                const d = ui.dockFocused() orelse {
                    for (keymap.panes.Dock.all) |c| {
                        if (ui.dockOpen(c) and ui.dock_tabs.step(c, delta)) return;
                    }
                    return ui.say(gpa, "no open dock has another tab to show", .{});
                };
                if (!ui.dock_tabs.step(d, delta)) return ui.say(gpa, "this dock has one tab only", .{});
            },
            .close => {
                // A terminal has the focus: the host ends it and takes its pane out; never `view.close`.
                if (ui.hostPaneFocused()) {
                    if (layout.host) |h| h.vt.close(h.ctx);
                    return;
                }
                if (layout.count() <= 1) return ui.say(gpa, "only pane: nothing to close", .{});
                try rt.run(.{ .view = .close });
                try ui.syncPanes(gpa, rt);
            },
        }
    }

    /// Turns the `Alt+W` mode on (the message line says what the keys are: it starts with `pane:`).
    pub fn paneModeBegin(ui: *Ui, gpa: std.mem.Allocator) !void {
        _ = gpa;
        ui.buffer_mode = false;
        ui.pane_mode = true; // the list of its keys is `paneOverlay`
    }

    /// A key in the `Alt+W` mode: an arrow splits that way, `w` closes the pane, `s` turns the resize mode on, Shift+arrow exchanges it with its neighbour,
    /// Esc cancels, and any other key ends the mode and does nothing else. In the resize mode an arrow moves the focused pane's edge that way by 50 thousandths
    /// (the opposite edge when it has no split on that side), Esc ends it, and every other key is swallowed and the mode stays on. Returns whether the key was
    /// the modes': true for every key while either is on (the host must not also type it: fcod had that bug), false when both are off.
    pub fn paneKey(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, key: PaneKey) !bool {
        if (ui.move) |*move| {
            const layout = ui.paneBackend();
            switch (key) {
                .arrow => |a| {
                    if (layout.mover) |mover| {
                        var buf: [keymap.panes.max_spots]keymap.panes.Spot = undefined;
                        const spots = mover.spots(layout.ctx, move.pane, &buf);
                        const from = if (move.spot) |chosen| chosen.rect else mover.rect(layout.ctx, move.pane) orelse return true;
                        if (keymap.panes.nextSpot(spots, from, a.dir)) |i| move.spot = spots[i];
                    }
                },
                .enter => {
                    if (layout.mover) |mover| {
                        if (move.spot) |spot| _ = mover.apply(layout.ctx, move.pane, spot);
                    }
                    ui.move = null;
                    ui.message.clearRetainingCapacity();
                },
                .escape => {
                    ui.move = null;
                    ui.message.clearRetainingCapacity();
                },
                // everything else is swallowed: the mode has the keys until Enter or Esc
                .letter, .other => {},
            }
            return true;
        }
        if (ui.pane_resize) {
            switch (key) {
                .escape => {
                    ui.pane_resize = false;
                    ui.message.clearRetainingCapacity();
                },
                .arrow => |a| {
                    const layout = ui.paneBackend();
                    if (ui.hostPaneFocused()) {
                        // A terminal's pane: the edge on that side moves outward; without one there, the opposite edge moves this way (shrinks).
                        if (layout.host) |h| {
                            if (!h.vt.resize(h.ctx, a.dir, true)) _ = h.vt.resize(h.ctx, keymap.panes.Backend.opposite(a.dir), false);
                        }
                    } else if (ui.dockFocused()) |d| {
                        // The dock's inner edge: the arrow from it toward the panes grows it, the opposite one shrinks it, the other axis does nothing.
                        const toward: keymap.panes.Dir = switch (d) {
                            .left => .right,
                            .right => .left,
                            .bottom => .up,
                        };
                        if (a.dir == toward) {
                            _ = if (layout.docks) |dv| dv.resize(layout.ctx, d, true) else false;
                        } else if (a.dir == keymap.panes.Backend.opposite(toward)) {
                            _ = if (layout.docks) |dv| dv.resize(layout.ctx, d, false) else false;
                        }
                    } else {
                        const focused = rt.focusedView();
                        // the edge on that side moves outward; without one there, the opposite edge moves this way (the pane shrinks)
                        if (!layout.resize(focused, a.dir, true)) _ = layout.resize(focused, keymap.panes.Backend.opposite(a.dir), false);
                    }
                },
                .letter, .enter, .other => {},
            }
            return true;
        }
        if (ui.dock_mode) {
            if (ui.dock_list) {
                // the list of panels: a letter shows that panel (its dock opens with the focus) and ends the mode; Esc goes back
                ui.dock_list = false;
                switch (key) {
                    .letter => |ch| if (keymap.dock_tabs.Panel.ofKey(ch)) |p| {
                        ui.dock_mode = false;
                        try ui.showPanel(gpa, rt, p);
                    } else {
                        ui.dock_list = true; // not a panel's letter: the list stays
                    },
                    .escape => {},
                    else => ui.dock_list = true,
                }
                return true;
            }
            switch (key) {
                .escape => {
                    // the first Esc backs out of a send that waits for its side, the next ends the mode
                    if (ui.dock_send) ui.dock_send = false else ui.dock_mode = false;
                },
                .arrow => |a| {
                    ui.dock_send = false;
                    try ui.paneAction(gpa, rt, .{ .focus = a.dir });
                },
                .letter => |ch| {
                    const side: ?keymap.panes.Dock = switch (ch) {
                        '1' => .left,
                        '2' => .right,
                        '3' => .bottom,
                        else => null,
                    };
                    const sending = ui.dock_send;
                    ui.dock_send = false;
                    if (side) |d| {
                        try ui.paneAction(gpa, rt, if (sending) .{ .dock_send = d } else .{ .dock_toggle = d });
                    } else if (ch == 'n') {
                        try ui.paneAction(gpa, rt, .{ .dock_tab = 1 });
                    } else if (ch == 'p') {
                        try ui.paneAction(gpa, rt, .{ .dock_tab = -1 });
                    } else if (ch == 'o') {
                        ui.dock_send = true;
                    } else if (ch == 'l') {
                        ui.dock_list = true;
                    }
                },
                .enter, .other => ui.dock_send = false,
            }
            return true;
        }
        if (ui.buffer_mode) {
            try ui.bufferModeKey(gpa, rt, key);
            return true;
        }
        if (!ui.pane_mode) return false;
        ui.pane_mode = false;
        ui.message.clearRetainingCapacity();
        switch (key) {
            .arrow => |a| {
                if (a.shift) {
                    try ui.paneAction(gpa, rt, .{ .exchange = a.dir });
                } else {
                    try ui.paneAction(gpa, rt, .{ .split = a.dir });
                }
            },
            .letter => |ch| {
                if (ch == 'w') {
                    try ui.paneAction(gpa, rt, .close);
                } else if (ch == 's') {
                    try ui.paneResizeBegin(gpa);
                } else if (ch == 'm') {
                    try ui.paneMoveBegin(gpa, rt);
                } else if (ch == 'd') {
                    ui.dock_mode = true;
                    ui.dock_send = false;
                    ui.dock_list = false;
                }
            },
            .escape, .enter, .other => {},
        }
        return true;
    }

    /// True while a pane mode is on (the `Alt+W` mode or the resize mode): the host gives every key to `paneKey`.
    pub fn paneModal(ui: *const Ui) bool {
        return ui.pane_mode or ui.pane_resize or ui.dock_mode or ui.buffer_mode or ui.move != null;
    }

    /// Turns the `Alt+B` mode on: the host gives every key to `paneKey` while it is (`paneModal`), and the list is `paneOverlay`'s.
    pub fn bufferModeBegin(ui: *Ui, gpa: std.mem.Allocator) !void {
        _ = gpa;
        ui.pane_mode = false;
        ui.pane_resize = false;
        ui.dock_mode = false;
        ui.move = null;
        ui.buffer_mode = true;
    }

    /// A key in the `Alt+B` mode: `n` and `p` step through the buffers and the mode stays; any other key ends it, and one of
    /// the letters in the list does its command first.
    fn bufferModeKey(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, key: PaneKey) !void {
        const ch: u21 = switch (key) {
            .letter => |c| c,
            else => 0,
        };
        // every letter runs what the leader's menus run (`runBinding`), so it asks and refuses the same way
        const binding: ?keymap.Binding = switch (ch) {
            'd' => .{ .editor = "buffer.close" },
            'a' => .{ .shell = .buffer_close_all },
            'o' => .{ .shell = .buffer_close_others },
            'u' => .{ .shell = .buffer_close_saved },
            's' => .{ .editor = "file.save" },
            'w' => .{ .editor = "file.save_all" },
            'c' => .{ .editor = "buffer.new" },
            'l' => .{ .shell = .buffer_list },
            'n' => .{ .editor = "buffer.next" },
            'p' => .{ .editor = "buffer.previous" },
            else => null,
        };
        if (ch != 'n' and ch != 'p') {
            ui.buffer_mode = false;
            ui.message.clearRetainingCapacity();
        }
        if (binding) |b| try ui.runBinding(gpa, rt, b);
    }

    /// Turns the resize mode on, from the `Alt+W` mode's `s` or the leader: the message starts with `resize:` and names the keys (arrows, Esc). In it `paneKey` takes an arrow as
    /// "move the focused pane's edge that way by 50 thousandths": the edge on that side when the pane has a split there, else the opposite edge moves that way (the pane shrinks).
    /// Esc ends the mode; any other key is swallowed and the mode stays.
    pub fn paneResizeBegin(ui: *Ui, gpa: std.mem.Allocator) !void {
        _ = gpa;
        ui.pane_resize = true;
        ui.pane_mode = false;
        ui.dock_mode = false;
        ui.buffer_mode = false;
    }

    /// A mouse press at (`x`, `y`): true, and the seam is held, when the point is a seam (a gap between panes); false for anything else (the host goes on as for a click).
    pub fn seamPress(ui: *Ui, x: u32, y: u32) bool {
        const layout = if (ui.panes) |*l| l else return false;
        ui.pane_seam = layout.seamAt(ui.paneArea(), ui.pane_gap, x, y) orelse return false;
        return true;
    }

    /// The pointer moved with the button down: the held seam follows it (nothing when none is held).
    pub fn seamDrag(ui: *Ui, x: u32, y: u32) void {
        const seam = ui.pane_seam orelse return;
        const layout = if (ui.panes) |*l| l else return;
        layout.dragSeam(seam, ui.paneArea(), ui.pane_gap, x, y);
    }

    /// The button went up: the seam is let go. True when one was held.
    pub fn seamRelease(ui: *Ui) bool {
        const held = ui.pane_seam != null;
        ui.pane_seam = null;
        return held;
    }

    /// A click at (`x`, `y`) in the host's units: the focus goes to the pane there (nothing when it is on a gap, outside, or on the pane that has it).
    /// Returns the pane's rectangle when the point is in a pane, so the host can make the click local to it.
    pub fn focusPaneAt(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, x: u32, y: u32) !?keymap.panes.Rect {
        _ = gpa; // nothing is allocated: the focus is the core's
        const layout = if (ui.panes) |*l| l else return null;
        var buf: [keymap.panes.max_panes]keymap.panes.Placed = undefined;
        for (layout.place(ui.paneArea(), ui.pane_gap, &buf)) |p| {
            const r = p.rect;
            if (x >= r.x and x < r.x +| r.w and y >= r.y and y < r.y +| r.h) {
                // A click in a pane takes the focus back from a dock, even when the core's focused view is already this pane's.
                if (ui.pane_backend == null) ui.docks.focus = null;
                if (p.view != rt.focusedView()) try rt.run(.{ .view = .{ .focus = p.view } });
                return r;
            }
        }
        return null;
    }

    /// The syntax style's next density or variant, and the message that says what it is now (`syntax colours: rich:2`). With `none` a next
    /// variant changes nothing and the message says `syntax colours: none has no variants`. A host without syntax styles
    /// (`syntax_supported` false) changes nothing and says `syntax colours are a terminal editor setting`.
    pub fn cycleSyntax(ui: *Ui, gpa: std.mem.Allocator, which: enum { density, variant }) !void {
        if (!ui.syntax_supported) return ui.say(gpa, "syntax colours are a terminal editor setting", .{});
        switch (which) {
            .density => ui.syntax_style = ui.syntax_style.nextDensity(),
            .variant => {
                // `none` colours only the comment, so it has no variant to go to
                if (ui.syntax_style.density == .none) return ui.say(gpa, "syntax colours: none has no variants", .{});
                ui.syntax_style = ui.syntax_style.nextVariant();
            },
        }
        var buf: [16]u8 = undefined;
        try ui.say(gpa, "syntax colours: {s}", .{ui.syntax_style.format(&buf)});
    }

    /// Opens the list of syntax styles (`keymap.syntax_choices`): each row's label is the style as `LCOD_SYNTAX` writes it, its detail what it
    /// colours (`Style.describe`), and the one in use has `(current)` as its keys. Enter makes the highlighted style the current one and says
    /// `syntax colours: {style}`. A host without syntax styles changes nothing and says `syntax colours are a terminal editor setting`.
    pub fn openSyntaxPicker(ui: *Ui, gpa: std.mem.Allocator) !void {
        if (!ui.syntax_supported) return ui.say(gpa, "syntax colours are a terminal editor setting", .{});
        ui.hideFinder(gpa);
        errdefer ui.hideFinder(gpa);

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var items: std.ArrayList(keymap.FinderItem) = .empty;
        defer items.deinit(gpa);

        for (keymap.syntax_choices, 0..) |choice, i| {
            var label_buf: [16]u8 = undefined;
            var detail_buf: [128]u8 = undefined;
            try items.append(gpa, .{
                .label = try arena.dupe(u8, choice.format(&label_buf)),
                .detail = try arena.dupe(u8, choice.describe(&detail_buf)),
                .keys = if (std.meta.eql(choice, ui.syntax_style)) "(current)" else "",
                .value = i,
            });
        }

        ui.finder_kind = .syntax_style;
        try ui.finder.show(gpa, "Syntax", items.items);
    }

    // ---- the fuzzy list: palette and quick open ----

    /// Opens the command palette: the actions that apply now (the editor's catalog, then the shell's), each with its description in the
    /// item's `detail` and its keys in a column of their own: the direct key (`ui.shortcuts`) and the chord as `{keys}, {chord}`, with
    /// whichever there is (empty when there is neither). An editor action's description is the catalog's, a shell action's
    /// `keymap.shellDescription`.
    pub fn openPalette(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        ui.hideFinder(gpa);
        errdefer ui.hideFinder(gpa);

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var items: std.ArrayList(keymap.FinderItem) = .empty;
        defer items.deinit(gpa);

        for (&editor.actions.catalog) |*action| {
            if (!guards.applies(rt, action)) continue;
            const binding = keymap.Binding{ .editor = action.id };
            var hint_buf: [64]u8 = undefined;
            const hint = keymap.chordHint(&hint_buf, binding);
            const direct = keymap.shortcuts.lookup(ui.shortcuts, binding);
            const value = ui.finder_bindings.items.len;
            try ui.finder_bindings.append(gpa, binding);
            try items.append(gpa, .{
                .label = action.label,
                .detail = action.description,
                .keys = try paletteKeys(arena, direct, hint),
                .value = value,
            });
        }

        inline for (std.meta.tags(keymap.Shell)) |s| {
            // the syntax colours are the terminal editor's: a host without them does not offer the actions; likewise the terminal panes are the
            // window editor's
            const hidden = ((s == .syntax_next_density or s == .syntax_next_variant or s == .syntax_pick) and !ui.syntax_supported) or
                ((s == .font_bigger or s == .font_smaller or s == .font_reset) and !ui.font_supported) or
                ((s == .theme_pick or s == .theme_reload) and !ui.theme_supported) or
                ((s == .terminal_open or s == .terminal_lock) and !ui.terminal_supported);
            if (s != .palette and !hidden) {
                const binding = keymap.Binding{ .shell = s };
                var hint_buf: [64]u8 = undefined;
                const hint = keymap.chordHint(&hint_buf, binding);
                const direct = keymap.shortcuts.lookup(ui.shortcuts, binding);
                const value = ui.finder_bindings.items.len;
                try ui.finder_bindings.append(gpa, binding);
                try items.append(gpa, .{
                    .label = keymap.shellLabel(s),
                    .detail = keymap.shellDescription(s),
                    .keys = try paletteKeys(arena, direct, hint),
                    .value = value,
                });
            }
        }

        ui.finder_kind = .palette;
        try ui.finder.show(gpa, "Run", items.items);
    }

    /// Opens quick open: every file of the project (`Runtime.projectFiles`) by its path relative to the root.
    pub fn openQuickOpen(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        ui.hideFinder(gpa);
        const paths = try rt.projectFiles(gpa);
        if (paths.len == 0) {
            editor.Runtime.freeFiles(gpa, paths);
            return ui.say(gpa, "no files under the root", .{});
        }
        ui.finder_paths = paths;
        errdefer ui.hideFinder(gpa);

        var items: std.ArrayList(keymap.FinderItem) = .empty;
        defer items.deinit(gpa);
        try items.ensureTotalCapacity(gpa, paths.len);
        for (paths, 0..) |path, i| items.appendAssumeCapacity(.{ .label = path, .value = i });

        ui.finder_kind = .quick_open;
        try ui.finder.show(gpa, "Open", items.items);
    }

    /// Searches the project's files and shows the matching lines in the fuzzy list. An invalid pattern: a message and no list.
    /// No match: a message and no list.
    fn runProjectSearch(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, query: []const u8) !void {
        const spec = projectSpec(ui, query);
        if (!try rt.patternValid(spec)) return ui.say(gpa, "invalid pattern: {s}", .{query});
        const hits = try rt.searchProject(gpa, spec);
        if (hits.items.len == 0) {
            editor.Runtime.freeHits(gpa, hits);
            return ui.say(gpa, "no matches for \"{s}\"", .{query});
        }
        try ui.showHits(gpa, hits, "Search"); // takes the hits: freed with the list, or at once when it fails
    }

    /// Replace in files, after both prompts: the matches of `query` (with the bar's options) in the project's files are replaced by `with`, in
    /// buffers left unsaved. An invalid pattern, more files than `Runtime.replace_files_max`, or no match at all: a message and nothing done.
    fn replaceInProject(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, query: []const u8, with: []const u8) !void {
        const spec = projectSpec(ui, query);
        if (!try rt.patternValid(spec)) return ui.say(gpa, "invalid pattern: {s}", .{query});
        const report = try rt.replaceInProject(gpa, spec, with);
        if (report.invalid) return ui.say(gpa, "invalid pattern: {s}", .{query});
        if (report.too_many)
            return ui.say(gpa, "more than {d} files have matches: narrow the search", .{editor.Runtime.replace_files_max});
        if (report.matches == 0) return ui.say(gpa, "no matches for \"{s}\"", .{query});
        try ui.say(gpa, "replaced {d} matches in {d} files (unsaved: Alt+K f l saves them all)", .{ report.matches, report.files });
    }

    /// Shows `hits` (places in files: search in files, the references of a name) in the fuzzy list under `title` ("Search", "References"; "<title> (first N)" when
    /// `hits.truncated`): a row is `path:line` (1-based) with the line's text, Enter opens the file with the caret at the place. Takes ownership of `hits`: they are
    /// freed with the list, or at once when there is nothing to show (no items) or when this fails. With items to show, a list that was open is closed first,
    /// and its hits freed.
    pub fn showHits(ui: *Ui, gpa: std.mem.Allocator, hits: editor.SearchHits, title: []const u8) !void {
        if (hits.items.len == 0) {
            editor.Runtime.freeHits(gpa, hits);
            return;
        }
        errdefer editor.Runtime.freeHits(gpa, hits);

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var items: std.ArrayList(keymap.FinderItem) = .empty;
        defer items.deinit(gpa);
        for (hits.items, 0..) |hit, i| {
            const label = try std.fmt.allocPrint(arena, "{s}:{d}", .{ hit.path, hit.line + 1 });
            try items.append(gpa, .{ .label = label, .detail = hit.text, .value = i });
        }

        try ui.rememberPlaces(gpa, hits, title);
        ui.hideFinder(gpa); // the list that was open, and what it stood for
        ui.finder_kind = .project_hits;
        const shown_title = if (hits.truncated) try std.fmt.allocPrint(arena, "{s} (first {d})", .{ title, editor.SearchHits.hits_max }) else title;
        try ui.finder.show(gpa, shown_title, items.items); // copies the title and the rows: the arena may go
        ui.finder.match_details = true; // a list of places narrows by the text of its lines too
        ui.finder_hits = hits.items;
    }

    /// Shows the code actions the runtime handed over (`Runtime.takeCodeActions`) in the fuzzy list under "Code actions": a row is the action's title, its kind (when it has one)
    /// dimmed after it as the detail, and the word `preferred` in the keys column for the one the server marks as the one to take. The rows keep the server's order and each row's
    /// `value` is the action's index in the runtime's list, whatever narrowing the user does. Enter closes the list and runs `.code_action` with that index. Nothing to show (no
    /// items) does nothing. A list must not throw away what the user is typing: while a prompt or a picker has the keys it is dropped and the status bar says
    /// `code actions: close the prompt first`.
    pub fn showCodeActions(ui: *Ui, gpa: std.mem.Allocator, items: []const editor.CodeActionItem) !void {
        if (items.len == 0) return;
        // what the user is typing keeps the keys: the list is dropped, not shown over it
        if (ui.modal()) return ui.say(gpa, "code actions: close the prompt first", .{});

        var rows: std.ArrayList(keymap.FinderItem) = .empty;
        defer rows.deinit(gpa);
        try rows.ensureTotalCapacity(gpa, items.len);
        for (items, 0..) |item, i| {
            rows.appendAssumeCapacity(.{
                .label = item.title,
                .detail = item.kind,
                .keys = if (item.preferred) "preferred" else "",
                .value = i,
            });
        }

        ui.hideFinder(gpa); // the list that was open, and what it stood for
        ui.finder_kind = .code_actions;
        try ui.finder.show(gpa, "Code actions", rows.items); // copies the title and the rows
    }

    /// The diagnostics of every open file as a list of places (`Runtime.diagnosticHits`, errors first), shown like search in files under the title `Diagnostics`: it stays open
    /// until Esc. None: no list, and the message `no diagnostics`. Dropped like the references while a prompt or a picker has the keys (`diagnostics: close the prompt first`).
    fn showDiagnostics(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        if (ui.modal()) return ui.say(gpa, "diagnostics: close the prompt first", .{});
        const hits = try rt.diagnosticHits(gpa);
        if (hits.items.len == 0) {
            editor.Runtime.freeHits(gpa, hits);
            return ui.say(gpa, "no diagnostics", .{});
        }
        try ui.showHits(gpa, hits, "Diagnostics");
    }

    /// The list of languages (`Runtime.languageHealth` and `Runtime.toolHealth`), through `showLanguagesFrom`. Dropped while a prompt or a picker has the keys.
    fn showLanguages(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        if (ui.modal()) return ui.say(gpa, "languages: close the prompt first", .{});
        const items = try rt.languageHealth(gpa);
        defer gpa.free(items);
        try ui.showLanguagesFrom(gpa, items, rt.toolHealth());
    }

    /// The list of languages from data: a fuzzy list (`finder_kind == .languages`, title `Languages`) with one row per item, the row's label `languages.rowText`, in the
    /// order given, the row's `value` the item's index. The Ui keeps its own copy of the items and the tools (every string copied; the list outlives the caller's
    /// data) until the list is closed. Enter on a row shows the health check of that language (`languages.report`) as a list of its own (`finder_kind == .language_report`,
    /// title `{title}: health`, one row per line, the tone in the row's `detail`); Esc there goes back to the languages list on the same row, Esc in the list closes it.
    /// Tab on a row opens the row's menu (`row_actions.zig`). Public so a test can feed it.
    pub fn showLanguagesFrom(ui: *Ui, gpa: std.mem.Allocator, items: []const editor.LanguageHealth, tools: editor.ToolHealth) !void {
        ui.hideFinder(gpa); // the list that was open, and the languages copy that went with it
        errdefer ui.hideFinder(gpa);

        var tools_copy = try copyTools(gpa, tools);
        errdefer freeTools(gpa, &tools_copy);
        const copies = try gpa.alloc(editor.LanguageHealth, items.len);
        var made: usize = 0;
        errdefer {
            for (copies[0..made]) |h| freeLanguage(gpa, h);
            gpa.free(copies);
        }
        for (items, copies) |h, *c| {
            c.* = try copyLanguage(gpa, h);
            made += 1;
        }

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var rows: std.ArrayList(keymap.FinderItem) = .empty;
        defer rows.deinit(gpa);
        try rows.ensureTotalCapacity(gpa, copies.len);
        for (copies, 0..) |h, i| {
            rows.appendAssumeCapacity(.{ .label = try keymap.languages.rowText(arena, h), .value = i });
        }

        ui.finder_kind = .languages;
        try ui.finder.show(gpa, "Languages", rows.items); // copies the title and the rows

        // Handed over: from here the Ui owns the copies (and `hideFinder` frees them).
        ui.language_items = copies;
        ui.language_tools = tools_copy;
        ui.language_row = 0;
    }

    /// Shows the health check of the language at `index` of the kept copy as a list of its own (`finder_kind == .language_report`, title
    /// `{title}: health`, a row per line with its tone in the detail), closing the rows of the list but keeping the copy (Esc goes back).
    pub fn showLanguageReport(ui: *Ui, gpa: std.mem.Allocator, index: usize) !void {
        if (index >= ui.language_items.len) return;
        const h = ui.language_items[index];
        ui.language_row = index;

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const lines = try keymap.languages.report(arena, h, ui.language_tools);
        var rows: std.ArrayList(keymap.FinderItem) = .empty;
        defer rows.deinit(gpa);
        try rows.ensureTotalCapacity(gpa, lines.len);
        for (lines, 0..) |l, i| {
            rows.appendAssumeCapacity(.{ .label = l.text, .detail = @tagName(l.tone), .value = i });
        }
        const title = try std.fmt.allocPrint(arena, "{s}: health", .{h.title});

        ui.finder.hide(gpa); // the rows only: the copy stays for the list to come back to
        ui.finder_kind = .language_report;
        try ui.finder.show(gpa, title, rows.items); // copies the title and the rows
    }

    /// Shows the list of languages again from the kept copy, with the row it was left on selected (after its health check).
    fn restoreLanguages(ui: *Ui, gpa: std.mem.Allocator) !void {
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var rows: std.ArrayList(keymap.FinderItem) = .empty;
        defer rows.deinit(gpa);
        try rows.ensureTotalCapacity(gpa, ui.language_items.len);
        for (ui.language_items, 0..) |h, i| {
            rows.appendAssumeCapacity(.{ .label = try keymap.languages.rowText(arena, h), .value = i });
        }

        ui.finder.hide(gpa);
        ui.finder_kind = .languages;
        try ui.finder.show(gpa, "Languages", rows.items);
        ui.finder.selected = @min(ui.language_row, ui.finder.shown.items.len -| 1);
    }

    /// Frees the list of languages' copy (and the tools that came with it).
    fn freeLanguages(ui: *Ui, gpa: std.mem.Allocator) void {
        for (ui.language_items) |h| freeLanguage(gpa, h);
        if (ui.language_items.len > 0) gpa.free(ui.language_items);
        ui.language_items = &.{};
        freeTools(gpa, &ui.language_tools);
        ui.language_tools = .{};
        ui.language_row = 0;
    }

    /// A deep copy of one language: every string the list keeps is its own.
    fn copyLanguage(gpa: std.mem.Allocator, h: editor.LanguageHealth) !editor.LanguageHealth {
        const title = try gpa.dupe(u8, h.title);
        errdefer gpa.free(title);
        const variable = try gpa.dupe(u8, h.variable);
        errdefer gpa.free(variable);
        const extensions = try copyWords(gpa, h.extensions);
        errdefer freeWords(gpa, extensions);
        const command = try copyWords(gpa, h.command);
        errdefer freeWords(gpa, command);
        const hint = try gpa.dupe(u8, h.hint);
        errdefer gpa.free(hint);
        const path = try gpa.dupe(u8, h.path);
        errdefer gpa.free(path);
        const said = try gpa.dupe(u8, h.said);
        errdefer gpa.free(said);
        return .{
            .title = title,
            .variable = variable,
            .extensions = extensions,
            .syntax = h.syntax,
            .command = command,
            .source = h.source,
            .found = h.found,
            .state = h.state,
            .features = h.features,
            .open_buffers = h.open_buffers,
            .hint = hint,
            .path = path,
            .also_on_path = h.also_on_path,
            .said = said,
        };
    }

    fn copyTools(gpa: std.mem.Allocator, t: editor.ToolHealth) !editor.ToolHealth {
        var out = t;
        out.debugger_command = try copyWords(gpa, t.debugger_command);
        errdefer freeWords(gpa, out.debugger_command);
        return out;
    }

    /// The launch picker, from `Runtime.launchList`: see `showLaunchPickerFrom`. Dropped while a prompt or a picker has the keys.
    pub fn showLaunchPicker(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        if (ui.modal()) return ui.say(gpa, "launch: close the prompt first", .{});
        var list = try rt.launchList(gpa);
        defer list.deinit(gpa);
        try ui.showLaunchPickerFrom(gpa, &list);
    }

    /// The launch picker from data: a fuzzy list (`finder_kind == .launch`, title `Launch`). One row per entry of `list.entries`, in order: the label `{name}  {language or any}  {program}`
    /// (`main  zig  ${workspaceFolder}/prog`), the detail `default` for `list.default_entry`, `last used` for `list.last_entry` (both when they are the same: `default, last used`), the
    /// row's `value` the index into `entries`. Then, when `list.can_default`: a row `Run the built-in default for {language_title}` and, when the file is not there, a row `Create .lcod/launch.zon
    /// for {language_title}` (values past the entries: the Ui knows which is which). The selected row at first is the last-used entry's, else the default's, else the first. With no rows
    /// at all (no file and no default for the language) nothing opens and the message is `no .lcod/launch.zon, and no default launch configuration for {language_title or this file}`. The Ui keeps its
    /// own copy of the list (strings owned, freed when the list closes, when another list replaces it and in `deinit`). Enter on an entry runs `Command.debug_start_with` with its file `index` and closes the
    /// picker; on the built-in row `debug_start_builtin`, closing it; on the create row `debug_create_launch` and then the picker opens again from the runtime's new list (the file is there now, so
    /// its entry is a row; it needs the runtime: `showLaunchPicker`). Tab on an entry opens its menu (`row_actions.zig`: `Start`, `Copy program path`, `Open launch.zon`). Esc closes. Public so a test can feed it.
    pub fn showLaunchPickerFrom(ui: *Ui, gpa: std.mem.Allocator, list: *const editor.LaunchList) !void {
        ui.hideFinder(gpa); // the list that was open, and the launch copy that went with it
        errdefer ui.hideFinder(gpa);

        var kept = try copyLaunchList(gpa, list.*);
        var handed_over = false;
        defer if (!handed_over) kept.deinit(gpa);

        const entries_len = kept.entries.len;
        const extra: usize = if (!kept.can_default) 0 else if (kept.present) 1 else 2; // the built-in row, and the create row with no file
        if (entries_len + extra == 0) {
            const who = if (kept.language_title.len > 0) kept.language_title else "this file";
            return ui.say(gpa, "no .lcod/launch.zon, and no default launch configuration for {s}", .{who});
        }

        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var rows: std.ArrayList(keymap.FinderItem) = .empty;
        defer rows.deinit(gpa);
        try rows.ensureTotalCapacity(gpa, entries_len + extra);
        for (kept.entries, 0..) |entry, i| {
            const is_default = if (kept.default_entry) |d| d == i else false;
            const is_last = if (kept.last_entry) |l| l == i else false;
            const detail: []const u8 = if (is_default and is_last)
                "default, last used"
            else if (is_default)
                "default"
            else if (is_last)
                "last used"
            else
                "";
            rows.appendAssumeCapacity(.{
                .label = try std.fmt.allocPrint(arena, "{s}  {s}  {s}", .{
                    entry.name,
                    if (entry.language.len > 0) entry.language else "any",
                    entry.program,
                }),
                .detail = detail,
                .value = i,
            });
        }
        if (kept.can_default) {
            rows.appendAssumeCapacity(.{
                .label = try std.fmt.allocPrint(arena, "Run the built-in default for {s}", .{kept.language_title}),
                .value = entries_len,
            });
            if (!kept.present) rows.appendAssumeCapacity(.{
                .label = try std.fmt.allocPrint(arena, "Create .lcod/launch.zon for {s}", .{kept.language_title}),
                .value = entries_len + 1,
            });
        }

        ui.finder_kind = .launch;
        try ui.finder.show(gpa, "Launch", rows.items); // copies the title and the rows
        ui.finder.selected = @min(kept.last_entry orelse kept.default_entry orelse 0, ui.finder.shown.items.len -| 1);

        // Handed over: from here the Ui owns the copy (and `hideFinder` frees it).
        ui.launch_items = kept;
        handed_over = true;
    }

    /// A deep copy of a launch list: every string the picker keeps is its own.
    fn copyLaunchList(gpa: std.mem.Allocator, list: editor.LaunchList) !editor.LaunchList {
        var out: editor.LaunchList = .{};
        errdefer out.deinit(gpa);
        out.present = list.present;
        out.problem = try gpa.dupe(u8, list.problem);
        out.entries = try gpa.alloc(editor.LaunchEntry, list.entries.len);
        for (out.entries) |*e| e.* = .{ .index = 0, .name = &.{}, .language = &.{}, .program = &.{} };
        for (list.entries, out.entries) |src, *dst| {
            const name = try gpa.dupe(u8, src.name);
            errdefer gpa.free(name);
            const lang = try gpa.dupe(u8, src.language);
            errdefer gpa.free(lang);
            dst.* = .{
                .index = src.index,
                .name = name,
                .language = lang,
                .program = try gpa.dupe(u8, src.program),
            };
        }
        out.default_entry = list.default_entry;
        out.last_entry = list.last_entry;
        out.language = try gpa.dupe(u8, list.language);
        out.language_title = try gpa.dupe(u8, list.language_title);
        out.no_file = list.no_file;
        out.can_default = list.can_default;
        return out;
    }

    /// A text size chord or palette entry. In a host with `font_supported` it keeps the request for the host (`takeFontRequest`) and says nothing; in one without (the terminal) it changes nothing and says
    /// `the terminal's font is the terminal's`.
    fn askFont(ui: *Ui, gpa: std.mem.Allocator, what: keymap.FontAction) !void {
        if (!ui.font_supported) return ui.say(gpa, "the terminal's font is the terminal's", .{});
        // The last request wins: a chord or a held key asks for the size from where the last one left it.
        ui.font_request = what;
    }

    /// The text size change a chord or the palette asked for since the last call, and forgets it; null for none. The window calls it every update.
    pub fn takeFontRequest(ui: *Ui) ?keymap.FontAction {
        const request = ui.font_request;
        ui.font_request = null;
        return request;
    }

    /// Tells the Ui which theme is in force (a copy is kept; the picker marks it and a reload asks for it).
    pub fn setThemeCurrent(ui: *Ui, gpa: std.mem.Allocator, name: []const u8) !void {
        const kept = try gpa.dupe(u8, name);
        gpa.free(ui.theme_current);
        ui.theme_current = kept;
    }

    /// Keeps `name` as the theme the host is asked to switch to (a pick, or a reload); the request it replaces goes. Copies first, so a
    /// failed allocation leaves the old request in place.
    fn setThemeRequest(ui: *Ui, gpa: std.mem.Allocator, name: []const u8) !void {
        const kept = try gpa.dupe(u8, name);
        if (ui.theme_request) |old| gpa.free(old);
        ui.theme_request = kept;
    }

    /// The list of themes: a fuzzy list (`finder_kind == .themes`, title `Themes`) with a row per built-in (`theme_builtins`, in order, detail `built-in`) and then per theme file (`Runtime.themeNames`, in its order, detail `file`);
    /// the one in force has `, current` added to its detail; the selected row at first is the current one's. Enter closes the list and keeps the name as the request (`takeThemeRequest`); Esc closes it. In the terminal (`theme_supported`
    /// false) nothing opens and the message is `themes are a window editor feature`; while a prompt or a picker has the keys, `themes: close the prompt first`. A file named like a built-in is listed once, as the built-in.
    pub fn showThemePicker(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        if (!ui.theme_supported) return ui.say(gpa, "themes are a window editor feature", .{});
        if (ui.modal()) return ui.say(gpa, "themes: close the prompt first", .{});
        const names = try rt.themeNames(gpa);
        defer editor.Runtime.freeNames(gpa, names);

        ui.hideFinder(gpa);
        errdefer ui.hideFinder(gpa);

        var rows: std.ArrayList(keymap.FinderItem) = .empty;
        defer rows.deinit(gpa);
        var current_row: usize = 0;
        for (ui.theme_builtins) |name| {
            const current = std.mem.eql(u8, name, ui.theme_current);
            if (current) current_row = rows.items.len;
            try rows.append(gpa, .{
                .label = name,
                .detail = if (current) "built-in, current" else "built-in",
                .value = rows.items.len,
            });
        }
        for (names) |name| {
            var is_builtin = false;
            for (ui.theme_builtins) |builtin| {
                if (std.mem.eql(u8, name, builtin)) {
                    is_builtin = true;
                    break;
                }
            }
            if (is_builtin) continue; // the built-in wins
            const current = std.mem.eql(u8, name, ui.theme_current);
            if (current) current_row = rows.items.len;
            try rows.append(gpa, .{
                .label = name,
                .detail = if (current) "file, current" else "file",
                .value = rows.items.len,
            });
        }

        ui.finder_kind = .themes;
        try ui.finder.show(gpa, "Themes", rows.items); // copies the title and the rows
        ui.finder.selected = @min(current_row, ui.finder.shown.items.len -| 1);
    }

    /// The agents the list offers besides the one running: a name and the command line that starts it.
    pub const agent_presets = [_]struct { name: []const u8, command: []const u8 }{
        .{ .name = "opencode", .command = "opencode acp" },
        .{ .name = "Gemini CLI", .command = "gemini --experimental-acp" },
        .{ .name = "Claude Code (Zed's adapter)", .command = "claude-code-acp" },
    };

    /// `Alt+K i a`: the agents to choose from (the running one first, then the presets) and a row to type any command line. Enter makes the choice the agent.
    pub fn showAgents(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        if (ui.modal()) return ui.say(gpa, "agent: close the prompt first", .{});
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const current = try rt.agentCommandLine(a);
        ui.hideFinder(gpa);
        errdefer ui.hideFinder(gpa);
        var rows: std.ArrayList(keymap.FinderItem) = .empty;
        if (current.len > 0) try rows.append(a, .{ .label = current, .detail = "current", .value = 0 });
        for (agent_presets, 0..) |p, i| {
            if (std.mem.eql(u8, p.command, current)) continue;
            try rows.append(a, .{ .label = p.command, .detail = p.name, .value = i + 1 });
        }
        try rows.append(a, .{ .label = "another command...", .detail = "type a command line", .value = std.math.maxInt(usize) });
        ui.finder_kind = .agents;
        try ui.finder.show(gpa, "Agent", rows.items);
    }

    /// `Alt+K i m`: the models the agent offers, as a list (the one in use is selected) with a row to type an id. The list comes from the agent's session: when none is open
    /// the agent is started (nothing is sent) and the list shows when it has answered (`agentSync`). Pressed again while waiting, or for an agent that lists none, it asks for the id.
    pub fn showAgentModels(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        if (ui.modal()) return ui.say(gpa, "agent: close the prompt first", .{});
        ui.hideFinder(gpa);
        switch (rt.agentModelState()) {
            .listed => try ui.openModelPicker(gpa, rt),
            .none => try ui.prompt.show(gpa, .agent_model, ""),
            .loading => {
                if (ui.models_wait) {
                    ui.models_wait = false;
                    return ui.prompt.show(gpa, .agent_model, "");
                }
                ui.models_wait = true;
                try ui.say(gpa, "asking the agent for its models... (Alt+K i m again to type one)", .{});
            },
            .idle => {
                try rt.run(.agent_connect);
                if (rt.agentModelState() == .loading) {
                    ui.models_wait = true;
                    try ui.say(gpa, "asking the agent for its models... (Alt+K i m again to type one)", .{});
                } else if (rt.agent.command.len > 0) {
                    try ui.prompt.show(gpa, .agent_model, ""); // it did not start (the thread says why)
                }
            },
        }
    }

    /// The waiting for the agent's models (`showAgentModels`) ends here, once a frame: the list opens when it is in, the prompt when the agent has none.
    fn modelsArrived(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        if (ui.modal()) {
            ui.models_wait = false; // the person went on to something else
            return;
        }
        switch (rt.agentModelState()) {
            .loading => {},
            .listed => {
                ui.models_wait = false;
                try ui.openModelPicker(gpa, rt);
            },
            .none => {
                ui.models_wait = false;
                try ui.prompt.show(gpa, .agent_model, "");
            },
            .idle => {
                ui.models_wait = false;
                try ui.say(gpa, "the agent stopped before it listed its models", .{});
            },
        }
    }

    fn openModelPicker(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const models = try rt.agentModels(a);
        var rows: std.ArrayList(keymap.FinderItem) = .empty;
        var current_row: usize = 0;
        for (models, 0..) |m, i| {
            if (m.current) current_row = i;
            try rows.append(a, .{ .label = m.id, .detail = if (m.current) try std.fmt.allocPrint(a, "{s} (current)", .{m.name}) else m.name, .value = i });
        }
        try rows.append(a, .{ .label = "another model...", .detail = "type a model id", .value = std.math.maxInt(usize) });
        ui.finder_kind = .agent_models;
        try ui.finder.show(gpa, "Agent model", rows.items);
        ui.finder.selected = @min(current_row, ui.finder.shown.items.len -| 1);
    }

    /// Whether the agent's thread or models are being waited for: the host draws again when the core's `agentVersion` moves.
    pub fn agentWatching(ui: *Ui) bool {
        return ui.models_wait or ui.agentDockShown();
    }

    /// `Alt+K a l`: asks the host to read the theme in force again (the request is its name). In the terminal: `themes are a window editor feature`. With no theme in force yet: `no theme to reload`.
    fn askThemeReload(ui: *Ui, gpa: std.mem.Allocator) !void {
        if (!ui.theme_supported) return ui.say(gpa, "themes are a window editor feature", .{});
        if (ui.theme_current.len == 0) return ui.say(gpa, "no theme to reload", .{});
        try ui.setThemeRequest(gpa, ui.theme_current);
    }

    /// A request for a theme by name as the picker makes it, for tests of the host.
    pub fn askThemeForTest(ui: *Ui, gpa: std.mem.Allocator, name: []const u8) !void {
        try ui.setThemeRequest(gpa, name);
    }

    /// The theme the host is asked to switch to (a pick, or a reload), and forgets it; null for none. The caller frees it with the allocator it gave the Ui's methods.
    pub fn takeThemeRequest(ui: *Ui) ?[]u8 {
        const request = ui.theme_request;
        ui.theme_request = null;
        return request;
    }

    fn forgetLastPlaces(ui: *Ui, gpa: std.mem.Allocator) void {
        if (ui.last_hits) |h| editor.Runtime.freeHits(gpa, h);
        ui.last_hits = null;
        gpa.free(ui.last_title);
        ui.last_title = &.{};
    }

    /// Keeps a copy of the list of places now shown, and its title, for `reopenPlaces`; the one kept before goes. Out of memory keeps nothing (the list is shown anyway).
    fn rememberPlaces(ui: *Ui, gpa: std.mem.Allocator, hits: editor.SearchHits, title: []const u8) !void {
        ui.forgetLastPlaces(gpa);
        const items = try gpa.alloc(editor.SearchHit, hits.items.len);
        var made: usize = 0;
        errdefer {
            for (items[0..made]) |h| {
                gpa.free(h.path);
                gpa.free(h.text);
            }
            gpa.free(items);
        }
        for (hits.items, items) |h, *c| {
            const path = try gpa.dupe(u8, h.path);
            errdefer gpa.free(path);
            c.* = .{ .path = path, .line = h.line, .col = h.col, .text = try gpa.dupe(u8, h.text) };
            made += 1;
        }
        const kept_title = try gpa.dupe(u8, title);
        ui.last_hits = .{ .items = items, .truncated = hits.truncated };
        ui.last_title = kept_title;
    }

    /// Shows the last list of places again, as it was shown (title, rows, truncation), with the first row selected and no filter. None yet: the message `no list to show again`.
    /// Dropped while a prompt or a picker has the keys.
    fn reopenPlaces(ui: *Ui, gpa: std.mem.Allocator) !void {
        const kept = ui.last_hits orelse return ui.say(gpa, "no list to show again", .{});
        if (ui.modal()) return ui.say(gpa, "last list: close the prompt first", .{});
        // a copy goes to `showHits`, which owns what it is given and remembers it again
        const items = try gpa.alloc(editor.SearchHit, kept.items.len);
        var made: usize = 0;
        errdefer {
            for (items[0..made]) |h| {
                gpa.free(h.path);
                gpa.free(h.text);
            }
            gpa.free(items);
        }
        for (kept.items, items) |h, *c| {
            const path = try gpa.dupe(u8, h.path);
            errdefer gpa.free(path);
            c.* = .{ .path = path, .line = h.line, .col = h.col, .text = try gpa.dupe(u8, h.text) };
            made += 1;
        }
        const title = try gpa.dupe(u8, ui.last_title);
        defer gpa.free(title);
        try ui.showHits(gpa, .{ .items = items, .truncated = kept.truncated }, title);
    }

    /// Which list of places `showPlaces` makes.
    const Places = enum { changes, breakpoints };

    /// The changed hunks (`Runtime.changeHits`, title `Changes`) or the breakpoints (`Runtime.breakpointHits`, title `Breakpoints`) of the open files as a list of places, like
    /// the diagnostics: it stays open until Esc. None: no list, and the message `no changes` or `no breakpoints`. Dropped while a prompt or a picker has the keys.
    fn showPlaces(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, which: Places) !void {
        const title: []const u8 = if (which == .changes) "Changes" else "Breakpoints";
        if (ui.modal()) return ui.say(gpa, "{s}: close the prompt first", .{title});
        const hits = if (which == .changes) try rt.changeHits(gpa) else try rt.breakpointHits(gpa);
        if (hits.items.len == 0) {
            editor.Runtime.freeHits(gpa, hits);
            return ui.say(gpa, "no {s}", .{if (which == .changes) "changes" else "breakpoints"});
        }
        try ui.showHits(gpa, hits, title);
    }

    /// A list of places the runtime handed over, under `title`: shown like the references, or dropped with a word while a prompt or a picker has the keys.
    fn showHitsOrDrop(ui: *Ui, gpa: std.mem.Allocator, hits: editor.SearchHits, title: []const u8) !void {
        if (ui.modal()) {
            editor.Runtime.freeHits(gpa, hits);
            return ui.say(gpa, "{s}: close the prompt first", .{title});
        }
        try ui.showHits(gpa, hits, title);
    }

    /// The symbols list the runtime handed over, shown like the references under the title `Symbols`.
    fn showSymbols(ui: *Ui, gpa: std.mem.Allocator, hits: editor.SearchHits) !void {
        if (ui.modal()) {
            editor.Runtime.freeHits(gpa, hits);
            return ui.say(gpa, "symbols: close the prompt first", .{});
        }
        try ui.showHits(gpa, hits, "Symbols");
    }

    /// The references list the runtime handed over. A list must not throw away what the user is typing: while a prompt or a picker has
    /// the keys it is dropped and the status bar says so.
    fn showReferences(ui: *Ui, gpa: std.mem.Allocator, hits: editor.SearchHits) !void {
        if (ui.modal()) {
            editor.Runtime.freeHits(gpa, hits);
            return ui.say(gpa, "references: close the prompt first", .{});
        }
        try ui.showHits(gpa, hits, "References");
    }

    /// Closes the fuzzy list and frees what it stood for.
    pub fn hideFinder(ui: *Ui, gpa: std.mem.Allocator) void {
        ui.finder.hide(gpa);
        ui.finder_bindings.clearRetainingCapacity();
        for (ui.finder_paths) |p| gpa.free(p);
        if (ui.finder_paths.len > 0) gpa.free(ui.finder_paths);
        ui.finder_paths = &.{};
        for (ui.finder_hits) |h| {
            gpa.free(h.path);
            gpa.free(h.text);
        }
        if (ui.finder_hits.len > 0) gpa.free(ui.finder_hits);
        ui.finder_hits = &.{};
        ui.freeLanguages(gpa);
        ui.launch_items.deinit(gpa);
    }

    /// A key in the fuzzy list: type to narrow, Backspace to widen, Up, Down, PageUp and PageDown to move, Enter to choose (the palette runs the
    /// action, quick open opens the file), Esc to close.
    fn finderKey(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, nav: Nav) !void {
        const f = &ui.finder;
        switch (nav) {
            .escape => if (ui.finder_kind == .language_report)
                try ui.restoreLanguages(gpa) // back to the list, which keeps its copy
            else
                ui.hideFinder(gpa),
            .up => f.move(-1),
            .down => f.move(1),
            .page_up => f.move(-10),
            .page_down => f.move(10),
            .text => |t| try f.typeText(gpa, t),
            .backspace => try f.backspace(gpa),
            .kill_line => try f.clearQuery(gpa),
            .enter => {
                const item = f.chosen() orelse return;
                switch (ui.finder_kind) {
                    .palette => {
                        const binding = ui.finder_bindings.items[item.value];
                        ui.hideFinder(gpa); // first: an action that opens a prompt or a picker must find the way clear
                        try ui.runBinding(gpa, rt, binding);
                    },
                    .quick_open => {
                        const path = try gpa.dupe(u8, ui.finder_paths[item.value]);
                        defer gpa.free(path);
                        ui.hideFinder(gpa);
                        _ = try rt.open(path);
                    },
                    .code_actions => {
                        const index = item.value;
                        ui.hideFinder(gpa); // first: the runtime frees the list when it applies the action
                        try rt.run(.{ .code_action = index });
                    },
                    .recent_files => try recent.choose(ui, gpa, rt, .files, item.value),
                    .changed_files => try changed.choose(ui, gpa, rt, item.value),
                    .marks => try keymap.marks.choose(ui, gpa, rt, item.value),
                    .recent_dirs => try recent.choose(ui, gpa, rt, .dirs, item.value),
                    .syntax_style => {
                        const style = keymap.syntax_choices[item.value];
                        ui.syntax_style = style;
                        ui.hideFinder(gpa);
                        var buf: [16]u8 = undefined;
                        try ui.say(gpa, "syntax colours: {s}", .{style.format(&buf)});
                    },
                    .languages => try ui.showLanguageReport(gpa, item.value),
                    .themes => {
                        try ui.setThemeRequest(gpa, item.label); // copies it before the list's rows go
                        ui.hideFinder(gpa);
                    },
                    .launch => {
                        const value = item.value;
                        const entries_len = ui.launch_items.entries.len;
                        if (value < entries_len) {
                            const index = ui.launch_items.entries[value].index;
                            ui.hideFinder(gpa); // first: a command may open a prompt or a list of its own
                            try rt.run(.{ .debug_start_with = index });
                        } else if (value == entries_len) {
                            ui.hideFinder(gpa);
                            try rt.run(.debug_start_builtin);
                        } else {
                            ui.hideFinder(gpa);
                            try rt.run(.debug_create_launch);
                            try ui.showLaunchPicker(gpa, rt); // the file is there now: the picker of its new list
                        }
                    },
                    .agent_models, .agents => {
                        const other = item.value == std.math.maxInt(usize);
                        const kind = ui.finder_kind;
                        const text = try gpa.dupe(u8, item.label);
                        defer gpa.free(text);
                        ui.hideFinder(gpa);
                        if (other) {
                            const command = try rt.agentCommandLine(gpa);
                            defer gpa.free(command);
                            try ui.prompt.show(gpa, if (kind == .agents) .agent_command else .agent_model, if (kind == .agents) command else "");
                        } else {
                            try rt.run(if (kind == .agents) .{ .agent_set_command = text } else .{ .agent_set_model = text });
                        }
                    },
                    .language_report => {}, // a report is read, not chosen from: Esc goes back
                    .project_hits => {
                        const hit = ui.finder_hits[item.value];
                        const path = try gpa.dupe(u8, hit.path);
                        defer gpa.free(path);
                        const line = hit.line;
                        const col = hit.col;
                        if (!keepsOpen(.project_hits)) ui.hideFinder(gpa); // a place the user looks through stays open
                        _ = try rt.open(path);
                        try rt.run(.{ .move = .{ .to_line_col = .{ .line = line, .col = col } } });
                    },
                }
            },
            else => {},
        }
    }

    /// Opens the file picker on the directory of the current file, or the root.
    pub fn openFilePicker(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        const here = if (rt.currentPath()) |path| std.fs.path.dirname(path) orelse rt.root else rt.root;
        ui.files.zone = if (ui.zone) |*z| z else null;
        _ = try ui.files.show(gpa, rt, here);
    }

    // ---- the clipboard ----

    /// Puts the selected text on the clipboard.
    pub fn copy(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        if (ui.hostPaneFocused()) {
            ui.terminal_request = .copy;
            return;
        }
        const text = (try rt.copyText(gpa)) orelse return ui.say(gpa, "nothing selected to copy", .{});
        defer gpa.free(text);
        try ui.took(gpa, "copied", text);
    }

    /// Puts the selected text on the clipboard and deletes it (one undo step).
    pub fn cut(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        if (ui.hostPaneFocused()) return ui.say(gpa, "a terminal's text cannot be cut", .{});
        const text = (try rt.cut(gpa)) orelse return ui.say(gpa, "nothing selected to cut", .{});
        defer gpa.free(text);
        try ui.took(gpa, "cut", text);
    }

    fn took(ui: *Ui, gpa: std.mem.Allocator, verb: []const u8, text: []const u8) !void {
        if (!ui.clipboard.set(text)) return ui.say(gpa, "{s}: there is no clipboard to put it on", .{verb});
        const chars = std.unicode.utf8CountCodepoints(text) catch text.len;
        try ui.say(gpa, "{s} {d} characters", .{ verb, chars });
    }

    /// Pastes what is on the clipboard at the carets (see `Command.paste` for how it is spread over several).
    pub fn paste(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        if (ui.hostPaneFocused()) {
            ui.terminal_request = .paste;
            return;
        }
        const text = ui.clipboard.get(gpa) orelse return ui.say(gpa, "the clipboard is empty", .{});
        defer gpa.free(text);
        try rt.run(.{ .paste = text });
    }

    /// Copy or cut to the system clipboard. Where that is the ordinary clipboard this is the same as `copy` and `cut`;
    /// otherwise the text goes to both, so Ctrl+V still has it.
    pub fn copySystem(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, delete: bool) !void {
        if (ui.hostPaneFocused()) {
            if (delete) return ui.say(gpa, "a terminal's text cannot be cut", .{});
            ui.terminal_request = .copy;
            return;
        }
        if (!ui.clipboard.hasSystem()) return if (delete) ui.cut(gpa, rt) else ui.copy(gpa, rt);
        const text = (if (delete) try rt.cut(gpa) else try rt.copyText(gpa)) orelse
            return ui.say(gpa, "nothing selected to {s}", .{if (delete) "cut" else "copy"});
        defer gpa.free(text);
        _ = ui.clipboard.set(text);
        _ = ui.clipboard.setSystem(text);
        const chars = std.unicode.utf8CountCodepoints(text) catch text.len;
        try ui.say(gpa, "{s} {d} characters to the system clipboard", .{ if (delete) "cut" else "copied", chars });
    }

    /// Paste from the system clipboard. Where that is the ordinary clipboard this is `paste`; otherwise it asks, and the text
    /// arrives later as a paste (`pasted`), if the system answers.
    pub fn pasteSystem(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        if (ui.hostPaneFocused()) {
            ui.terminal_request = .paste;
            return;
        }
        if (!ui.clipboard.hasSystem() and ui.clipboard.requestSystemFn == null) return ui.paste(gpa, rt);
        if (ui.clipboard.requestSystem()) {
            try ui.say(gpa, "asked for the system clipboard (the terminal may not allow it)", .{});
        } else {
            try ui.say(gpa, "cannot ask for the system clipboard here", .{});
        }
    }

    /// Text that arrived from outside as one piece (a terminal's bracketed paste): into the prompt, the file picker's filter or the
    /// fuzzy list's query when one is open (the first line only, those are one line), else into the buffer as one paste.
    pub fn pasted(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, text: []const u8) !void {
        const first = text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len];
        if (ui.question != null) return; // a paste answers nothing
        if (ui.prompt.open) {
            try ui.prompt.insert(gpa, std.mem.trimEnd(u8, first, "\r"));
        } else if (ui.files.open) {
            try ui.files.type_(gpa, std.mem.trimEnd(u8, first, "\r"));
        } else if (ui.finder.open) {
            try ui.finder.typeText(gpa, std.mem.trimEnd(u8, first, "\r"));
        } else if (!ui.modal() and !ui.chord.active() and ui.dockFocused() == null and !ui.hostPaneFocused()) {
            try rt.run(.{ .paste = text });
        }
    }

    // ---- what the runtime says ----

    /// What the runtime reported, as one line for the status bar, and the references list when one has come. Clears the events.
    pub fn reportEvents(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime) !void {
        defer rt.clearEvents();
        if (rt.takeNote()) |note| try ui.say(gpa, "{s}", .{note}); // a word the runtime has for the user: no definition found, ...
        if (rt.takeSymbols()) |hits| try ui.showSymbols(gpa, hits);
        if (rt.takeWorkspaceSymbols()) |hits| try ui.showHitsOrDrop(gpa, hits, "Workspace symbols");
        if (rt.takeImplementations()) |hits| try ui.showHitsOrDrop(gpa, hits, "Implementations");
        if (rt.takeReferences()) |hits| try ui.showReferences(gpa, hits); // the places of a name: no places is the note above
        if (rt.takeCodeActions()) |items| try ui.showCodeActions(gpa, items); // what the server can do here: no actions is the note above
        if (rt.events().len == 0) return;
        const infos = try rt.buffers(gpa);
        defer gpa.free(infos);
        ui.message.clearRetainingCapacity();
        for (rt.events()) |event| {
            if (ui.message.items.len > 0) try ui.message.appendSlice(gpa, "  |  ");
            switch (event) {
                .saved => |id| try ui.message.print(gpa, "saved {s}", .{nameOf(infos, id)}),
                .reloaded => |id| try ui.message.print(gpa, "{s} reloaded from disk", .{nameOf(infos, id)}),
                .conflict => |id| try ui.message.print(gpa, "{s} changed on disk: Alt+K f o saves over it, f v discards your changes", .{nameOf(infos, id)}),
                .deleted => |id| try ui.message.print(gpa, "{s} was deleted on disk (saving writes it again)", .{nameOf(infos, id)}),
                .failed => |f| try ui.message.print(gpa, "{s} failed: {s}", .{ @tagName(f.op), reasonText(f.reason) }),
            }
        }
    }
};

// ---- the terminal's cell tree as the panes' backend ----

fn cellUi(ctx: *anyopaque) *Ui {
    return @ptrCast(@alignCast(ctx));
}

fn cellLimit(ctx: *anyopaque) usize {
    _ = ctx;
    return keymap.panes.max_panes;
}

fn cellList(ctx: *anyopaque, out: *[keymap.panes.max_panes]editor.ViewId) []const editor.ViewId {
    const ui = cellUi(ctx);
    const layout = if (ui.panes) |*l| l else return out[0..0];
    var buf: [keymap.panes.max_panes]keymap.panes.Placed = undefined;
    const placed = layout.place(ui.paneArea(), ui.pane_gap, &buf);
    for (placed, 0..) |p, n| out[n] = p.view;
    return out[0..placed.len];
}

fn cellSplit(ctx: *anyopaque, target: editor.ViewId, dir: keymap.panes.Dir, new: editor.ViewId) keymap.panes.Error!void {
    const layout = if (cellUi(ctx).panes) |*l| l else return error.UnknownView;
    return layout.split(target, dir, new);
}

fn cellClose(ctx: *anyopaque, view: editor.ViewId) keymap.panes.Error!void {
    const layout = if (cellUi(ctx).panes) |*l| l else return error.UnknownView;
    return layout.close(view);
}

fn cellNeighbour(ctx: *anyopaque, view: editor.ViewId, dir: keymap.panes.Dir) ?editor.ViewId {
    const ui = cellUi(ctx);
    const layout = if (ui.panes) |*l| l else return null;
    return layout.neighbour(view, dir, ui.paneArea(), ui.pane_gap);
}

fn cellExchange(ctx: *anyopaque, view: editor.ViewId, dir: keymap.panes.Dir) bool {
    const ui = cellUi(ctx);
    const layout = if (ui.panes) |*l| l else return false;
    return layout.exchange(view, dir, ui.paneArea(), ui.pane_gap);
}

/// One step of the cell tree is 50 thousandths of the split.
fn cellResize(ctx: *anyopaque, view: editor.ViewId, dir: keymap.panes.Dir, grow: bool) bool {
    const layout = if (cellUi(ctx).panes) |*l| l else return false;
    return layout.resize(view, dir, if (grow) 50 else -50);
}

const cell_docks: keymap.panes.Backend.DockVTable = .{
    .is_open = cellDockOpen,
    .toggle = cellDockToggle,
    .focused = cellDockFocused,
    .focus_toward = cellDockFocusToward,
    .send = cellDockSend,
    .resize = cellDockResize,
};

fn cellDockOpen(ctx: *anyopaque, d: keymap.panes.Dock) bool {
    const ui = cellUi(ctx);
    return ui.docks.open[d.index()];
}

fn cellDockToggle(ctx: *anyopaque, d: keymap.panes.Dock) void {
    const s = &cellUi(ctx).docks;
    const i = d.index();
    if (s.open[i]) {
        s.open[i] = false;
        if (s.focus == d) s.focus = null;
    } else {
        s.open[i] = true;
        s.focus = d;
    }
}

fn cellDockFocused(ctx: *anyopaque) ?keymap.panes.Dock {
    return cellUi(ctx).docks.focus;
}

fn cellDockFocusToward(ctx: *anyopaque, view: editor.ViewId, dir: keymap.panes.Dir) bool {
    _ = view; // a dock has the focus only for the panes' side of it; the core's focused view is untouched
    const s = &cellUi(ctx).docks;
    if (s.focus) |from| {
        return switch (from) {
            .left => if (dir == .right) blk: {
                s.focus = null;
                break :blk true;
            } else false,
            .right => if (dir == .left) blk: {
                s.focus = null;
                break :blk true;
            } else false,
            .bottom => switch (dir) {
                .up => blk: {
                    s.focus = null;
                    break :blk true;
                },
                // The bottom dock lies between the side docks: sideways is to one of them, when it is open.
                .left, .right => blk: {
                    const to: keymap.panes.Dock = if (dir == .left) .left else .right;
                    if (!s.open[to.index()]) break :blk false;
                    s.focus = to;
                    break :blk true;
                },
                .down => false,
            },
        };
    }
    // In the panes: an open dock beyond the edge the movement asks for. There is no dock above.
    const to: keymap.panes.Dock = switch (dir) {
        .left => .left,
        .right => .right,
        .down => .bottom,
        .up => return false,
    };
    if (!s.open[to.index()]) return false;
    s.focus = to;
    return true;
}

fn cellDockSend(ctx: *anyopaque, to: keymap.panes.Dock) bool {
    const s = &cellUi(ctx).docks;
    const from = s.focus orelse return false;
    if (from == to) return false;
    // What each dock shows moves with its open flag; a size stays with its edge (as `tiles.State.moveDock` does).
    std.mem.swap(bool, &s.open[from.index()], &s.open[to.index()]);
    s.focus = to;
    return true;
}

fn cellDockResize(ctx: *anyopaque, d: keymap.panes.Dock, grow: bool) bool {
    const ui = cellUi(ctx);
    const i = d.index();
    if (!ui.docks.open[i]) return false;
    // One step is one cell: the size the dock is drawn at now, one more or one less, clamped by the room it is cut from.
    var probe = ui.docks;
    const before = probe.room(ui.pane_area, ui.pane_gap).docks[i] orelse return false;
    const current: u32 = if (d == .bottom) before.h else before.w;
    probe.size[i] = if (grow) current +| 1 else current -| 1;
    const after = probe.room(ui.pane_area, ui.pane_gap).docks[i] orelse return false;
    const got: u32 = if (d == .bottom) after.h else after.w;
    if (got == current) return false; // already at its smallest or largest
    ui.docks.size[i] = probe.size[i];
    return true;
}

const cell_mover: keymap.panes.Backend.MoverVTable = .{
    .source = cellMoverSource,
    .rect = cellMoverRect,
    .spots = cellMoverSpots,
    .apply = cellMoverApply,
};

/// A pane's key in the cell tree is its view's id as a number.
fn cellMoverSource(ctx: *anyopaque, focused: editor.ViewId) ?u32 {
    const ui = cellUi(ctx);
    if (ui.docks.focus != null) return null; // a dock has the focus: a pane is not what moves
    const layout = if (ui.panes) |*l| l else return null;
    if (!layout.contains(focused)) return null;
    return @backingInt(focused);
}

fn cellMoverRect(ctx: *anyopaque, pane: u32) ?keymap.panes.Rect {
    const ui = cellUi(ctx);
    const layout = if (ui.panes) |*l| l else return null;
    const view: editor.ViewId = @fromBackingInt(pane);
    var buf: [keymap.panes.max_panes]keymap.panes.Placed = undefined;
    for (layout.place(ui.paneArea(), ui.pane_gap, &buf)) |p| if (p.view == view) return p.rect;
    return null;
}

fn cellMoverSpots(ctx: *anyopaque, pane: u32, out: []keymap.panes.Spot) []keymap.panes.Spot {
    const ui = cellUi(ctx);
    const layout = if (ui.panes) |*l| l else return out[0..0];
    const source: editor.ViewId = @fromBackingInt(pane);
    const sides = [_]?keymap.panes.Dir{ .left, null, .right, .up, .down };
    var buf: [keymap.panes.max_panes]keymap.panes.Placed = undefined;
    var n: usize = 0;
    for (layout.place(ui.paneArea(), ui.pane_gap, &buf)) |p| {
        if (p.view == source) continue;
        for (sides) |side| {
            if (n >= out.len) return out[0..n];
            out[n] = .{ .target = @backingInt(p.view), .side = side, .rect = keymap.panes.spotRect(p.rect, side) };
            n += 1;
        }
    }
    return out[0..n];
}

fn cellMoverApply(ctx: *anyopaque, pane: u32, spot: keymap.panes.Spot) bool {
    const ui = cellUi(ctx);
    const layout = if (ui.panes) |*l| l else return false;
    layout.move(@fromBackingInt(pane), @fromBackingInt(spot.target), spot.side) catch return false;
    return true;
}

const cell_backend: keymap.panes.Backend.VTable = .{
    .limit = cellLimit,
    .list = cellList,
    .split = cellSplit,
    .close = cellClose,
    .neighbour = cellNeighbour,
    .exchange = cellExchange,
    .resize = cellResize,
};

fn nameOf(infos: []const editor.BufferInfo, id: editor.BufferId) []const u8 {
    for (infos) |info| if (info.id == id) return info.name;
    return "a buffer";
}

/// A deep copy of a command (or of a list of extensions): every word is its own.
fn copyWords(gpa: std.mem.Allocator, words: []const []const u8) ![]const []const u8 {
    const copy = try gpa.alloc([]const u8, words.len);
    var made: usize = 0;
    errdefer {
        for (copy[0..made]) |w| gpa.free(w);
        gpa.free(copy);
    }
    for (words, copy) |w, *c| {
        c.* = try gpa.dupe(u8, w);
        made += 1;
    }
    return copy;
}

fn freeWords(gpa: std.mem.Allocator, words: []const []const u8) void {
    for (words) |w| gpa.free(w);
    if (words.len > 0) gpa.free(words);
}

/// Frees the debugger's command of a tools copy (as `copyTools` made it).
fn freeTools(gpa: std.mem.Allocator, t: *editor.ToolHealth) void {
    freeWords(gpa, t.debugger_command);
    t.debugger_command = &.{};
}

/// Frees one language copy (as `copyLanguage` made it).
fn freeLanguage(gpa: std.mem.Allocator, h: editor.LanguageHealth) void {
    gpa.free(h.title);
    gpa.free(h.variable);
    freeWords(gpa, h.extensions);
    freeWords(gpa, h.command);
    gpa.free(h.hint);
    gpa.free(h.path);
    gpa.free(h.said);
}

/// A palette entry's keys column: `{direct}, {chord}`, with whichever there is; empty when there is neither. Copied into `arena`: a chord
/// hint points at the buffer it was formatted in.
fn paletteKeys(arena: std.mem.Allocator, direct: ?[]const u8, chord: ?[]const u8) ![]const u8 {
    if (direct) |d| return if (chord) |h| std.fmt.allocPrint(arena, "{s}, {s}", .{ d, h }) else arena.dupe(u8, d);
    return if (chord) |h| arena.dupe(u8, h) else "";
}

pub fn reasonText(reason: editor.Event.Reason) []const u8 {
    return switch (reason) {
        .not_found => "no such file or directory",
        .access_denied => "permission denied",
        .is_directory => "it is a directory",
        .not_a_directory => "not a directory",
        .exists => "the file already exists",
        .changed_on_disk => "the file changed on disk (Alt+K f o saves over it)",
        .unsaved_changes => "unsaved changes (Alt+K f v discards them)",
        .no_path => "the buffer has no file (Alt+K f a saves it as one)",
        .too_big => "the file is too big",
        .binary => "the file is binary (it has NUL bytes)",
        .io => "read or write error",
    };
}

fn runtime() !editor.Runtime {
    return editor.Runtime.init(std.testing.allocator, std.testing.io, ".", "t", "");
}

test "copy, cut and paste go through the host's clipboard" {
    const gpa = std.testing.allocator;
    var rt = try runtime();
    defer rt.deinit();
    var mem = keymap.MemoryClipboard.init(gpa);
    defer mem.deinit();
    var ui: Ui = .{ .clipboard = mem.clipboard() };
    defer ui.deinit(gpa);

    try rt.run(.{ .insert = "hello world" });
    try ui.copy(gpa, &rt);
    try std.testing.expectEqualStrings("nothing selected to copy", ui.message.items);
    try rt.run(.{ .move = .{ .to = 0 } });
    for (0..5) |_| try rt.run(.{ .extend = .right });
    try ui.copy(gpa, &rt);
    try std.testing.expectEqualStrings("copied 5 characters", ui.message.items);
    try std.testing.expectEqualStrings("hello", mem.text.items);

    try ui.cut(gpa, &rt); // takes "hello" out
    try std.testing.expectEqualStrings("cut 5 characters", ui.message.items);
    try rt.run(.{ .move = .line_end });
    try ui.paste(gpa, &rt);
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    _ = try rt.snapshot(&snap, 3, 0);
    try std.testing.expectEqualStrings(" worldhello", snap.rows()[0].text);

    var empty: Ui = .{};
    defer empty.deinit(gpa);
    try empty.paste(gpa, &rt);
    try std.testing.expectEqualStrings("the clipboard is empty", empty.message.items);
    try rt.run(.select_all);
    try empty.copy(gpa, &rt);
    try std.testing.expect(std.mem.indexOf(u8, empty.message.items, "no clipboard") != null);
}

test "the system clipboard menu falls back to the ordinary one where they are the same" {
    const gpa = std.testing.allocator;
    var rt = try runtime();
    defer rt.deinit();
    var mem = keymap.MemoryClipboard.init(gpa);
    defer mem.deinit();
    var ui: Ui = .{ .clipboard = mem.clipboard() };
    defer ui.deinit(gpa);
    try rt.run(.{ .insert = "abc" });
    try rt.run(.select_all);
    try ui.copySystem(gpa, &rt, false); // no separate system clipboard: a plain copy
    try std.testing.expectEqualStrings("copied 3 characters", ui.message.items);
    try rt.run(.{ .move = .line_end });
    try ui.pasteSystem(gpa, &rt); // and a plain paste
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    _ = try rt.snapshot(&snap, 2, 0);
    try std.testing.expectEqualStrings("abcabc", snap.rows()[0].text);
}

const FakeSystem = struct {
    wrote: std.ArrayList(u8) = .empty,
    asked: bool = false,

    fn setSystem(ctx: ?*anyopaque, text: []const u8) void {
        const f: *FakeSystem = @ptrCast(@alignCast(ctx.?));
        f.wrote.appendSlice(std.testing.allocator, text) catch unreachable;
    }

    fn request(ctx: ?*anyopaque) bool {
        const f: *FakeSystem = @ptrCast(@alignCast(ctx.?));
        f.asked = true;
        return true;
    }
};

test "with a separate system clipboard, copy and cut write it and paste asks for it" {
    const gpa = std.testing.allocator;
    var rt = try runtime();
    defer rt.deinit();
    var fake: FakeSystem = .{};
    defer fake.wrote.deinit(gpa);
    var ui: Ui = .{ .clipboard = .{ .ctx = &fake, .setSystemFn = FakeSystem.setSystem, .requestSystemFn = FakeSystem.request } };
    defer ui.deinit(gpa);
    try rt.run(.{ .insert = "hello" });
    try rt.run(.select_all);
    try ui.copySystem(gpa, &rt, true); // a cut: it also deletes
    try std.testing.expectEqualStrings("hello", fake.wrote.items);
    try std.testing.expect(std.mem.indexOf(u8, ui.message.items, "system clipboard") != null);
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    _ = try rt.snapshot(&snap, 2, 0);
    try std.testing.expectEqualStrings("", snap.rows()[0].text);
    try ui.pasteSystem(gpa, &rt);
    try std.testing.expect(fake.asked);
    try ui.pasted(gpa, &rt, "back"); // the answer arrives as a paste
    _ = try rt.snapshot(&snap, 2, 0);
    try std.testing.expectEqualStrings("back", snap.rows()[0].text);
}

fn typeInto(ui: *Ui, rt: *editor.Runtime, s: []const u8) !void {
    for (0..s.len) |i| _ = try ui.modalKey(std.testing.allocator, rt, .{ .text = s[i .. i + 1] });
}

test "the find bar searches as it is typed, Enter steps through the matches, and Esc leaves the search in place" {
    const gpa = std.testing.allocator;
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try rt.run(.{ .insert = "cat dog Cat dog cat" });
    try rt.run(.{ .move = .{ .to = 0 } });

    try ui.openFind(gpa, &rt);
    try std.testing.expect(ui.prompt.open and ui.prompt.kind == .find);
    try std.testing.expect(!rt.searchStatus().active); // nothing typed yet
    try typeInto(&ui, &rt, "ca");
    try std.testing.expectEqual(@as(usize, 3), rt.searchStatus().count); // smart case: Cat counts
    try typeInto(&ui, &rt, "t");
    try std.testing.expectEqual(@as(usize, 1), rt.searchStatus().index);
    _ = try ui.modalKey(gpa, &rt, .enter); // the bar stays, the next match is selected
    try std.testing.expect(ui.prompt.open);
    try std.testing.expectEqual(@as(usize, 2), rt.searchStatus().index);

    _ = try ui.modalKey(gpa, &rt, .toggle_case); // match case: only the two lower case ones
    try std.testing.expectEqual(@as(usize, 2), rt.searchStatus().count);
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("Find Aa 2/2", ui.promptTitle(rt.searchStatus(), &buf)[0..11]);
    _ = try ui.modalKey(gpa, &rt, .backspace);
    _ = try ui.modalKey(gpa, &rt, .backspace);
    try std.testing.expectEqual(@as(usize, 2), rt.searchStatus().count); // "c", matching case: the lower case ones
    _ = try ui.modalKey(gpa, &rt, .escape);
    try std.testing.expect(!ui.prompt.open);
    try std.testing.expect(rt.searchStatus().active); // the matches stay highlighted
    try std.testing.expectEqualStrings("c", ui.last_query.items);

    try std.testing.expect(try ui.escape(gpa, &rt)); // Esc outside a prompt clears the search first
    try std.testing.expect(!rt.searchStatus().active);
    try std.testing.expect(!try ui.escape(gpa, &rt)); // and then it is the editor's
}

test "Esc dismisses a visible hover box before it ends the search" {
    const gpa = std.testing.allocator;
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    try rt.run(.{ .insert = "cat dog" });
    try rt.run(.{ .search = .{ .query = "cat", .case = .smart, .whole_word = false } });

    try std.testing.expect((try ui.hoverView(arena_state.allocator(), "hover text", 0, 0, 40, 10)) != null);
    try std.testing.expect(ui.hover_visible);
    try std.testing.expect(try ui.escape(gpa, &rt)); // the box goes first
    try std.testing.expect(!ui.hover_visible);
    try std.testing.expect(rt.searchStatus().active); // the search is still there
    try std.testing.expect(try ui.escape(gpa, &rt)); // the next Esc ends it
    try std.testing.expect(!rt.searchStatus().active);
    try std.testing.expect(!try ui.escape(gpa, &rt)); // and then it is the editor's
}

test "replace and replace all take their text from a prompt, and need a search" {
    const gpa = std.testing.allocator;
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try rt.run(.{ .insert = "a cat and a cat" });
    try rt.run(.{ .move = .{ .to = 0 } });
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();

    try ui.openReplace(gpa, &rt, false); // no search yet
    try std.testing.expect(!ui.prompt.open);
    try std.testing.expect(std.mem.indexOf(u8, ui.message.items, "search first") != null);

    try ui.openFind(gpa, &rt);
    try typeInto(&ui, &rt, "cat");
    _ = try ui.modalKey(gpa, &rt, .escape);
    try ui.openReplace(gpa, &rt, false);
    try std.testing.expect(ui.prompt.open and ui.prompt.kind == .replace);
    try typeInto(&ui, &rt, "dog");
    _ = try ui.modalKey(gpa, &rt, .enter);
    try std.testing.expect(!ui.prompt.open);
    try std.testing.expectEqualStrings("replaced one; 1 left", ui.message.items);
    _ = try rt.snapshot(&snap, 2, 0);
    try std.testing.expectEqualStrings("a dog and a cat", snap.rows()[0].text);

    try ui.openReplace(gpa, &rt, true);
    try std.testing.expect(ui.prompt.kind == .replace_all);
    _ = try ui.modalKey(gpa, &rt, .enter); // an empty replacement is allowed: it deletes
    try std.testing.expectEqualStrings("replaced 1 matches", ui.message.items);
    _ = try rt.snapshot(&snap, 2, 0);
    try std.testing.expectEqualStrings("a dog and a ", snap.rows()[0].text);
}

test "the search chords are in the leader's search menu" {
    var c: keymap.Chord = .{};
    c.begin();
    try std.testing.expectEqual(keymap.Chord.Result.pending, c.press('s'));
    try std.testing.expectEqual(keymap.Shell.find, c.press('f').run.shell);
    c.begin();
    _ = c.press('s');
    try std.testing.expectEqualStrings("search.next", c.press('n').run.editor);
}

fn selectRow(ui: *Ui, gpa: std.mem.Allocator, rt: *editor.Runtime, key: u8) !void {
    for (0..keymap.root.len + 8) |_| { // more rows than any menu has
        if (ui.chord.entries()[ui.chord.selection()].key == key) return;
        _ = try ui.chordNav(gpa, rt, .down);
    }
    return error.TestUnexpectedResult;
}

test "chord keys: Up and Down select, Right goes in, Left and Backspace go up, Esc leaves, other keys are not the chord's" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, ".", "t", "hello");
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);

    ui.chord.begin();
    try std.testing.expect(try ui.chordNav(gpa, &rt, .down));
    try std.testing.expectEqual(@as(usize, 1), ui.chord.selection());
    try std.testing.expect(try ui.chordNav(gpa, &rt, .up));
    try std.testing.expectEqual(@as(usize, 0), ui.chord.selection());
    try std.testing.expect(try ui.chordNav(gpa, &rt, .end));
    try std.testing.expectEqual(keymap.root.len - 1, ui.chord.selection());
    try std.testing.expect(try ui.chordNav(gpa, &rt, .home));
    try std.testing.expectEqual(@as(usize, 0), ui.chord.selection());

    try selectRow(&ui, gpa, &rt, 't');
    try std.testing.expect(try ui.chordNav(gpa, &rt, .right)); // into the text menu
    try std.testing.expectEqualStrings("t", ui.chord.path());
    try std.testing.expect(try ui.chordNav(gpa, &rt, .left)); // and up again: on the row it came from
    try std.testing.expectEqualStrings("", ui.chord.path());
    try std.testing.expect(ui.chord.active());
    try std.testing.expect(try ui.chordNav(gpa, &rt, .right));
    try std.testing.expect(try ui.chordNav(gpa, &rt, .backspace));
    try std.testing.expectEqualStrings("", ui.chord.path());
    try std.testing.expect(try ui.chordNav(gpa, &rt, .left)); // from the first menu: out of the chord
    try std.testing.expect(!ui.chord.active());

    ui.chord.begin();
    try std.testing.expect(try ui.chordNav(gpa, &rt, .escape));
    try std.testing.expect(!ui.chord.active());

    ui.chord.begin();
    try std.testing.expect(!(try ui.chordNav(gpa, &rt, .{ .text = "x" })));
    try std.testing.expect(!(try ui.chordNav(gpa, &rt, .page_up)));
    try std.testing.expect(!(try ui.chordNav(gpa, &rt, .tab)));
    try std.testing.expect(ui.chord.active()); // nothing changed: the host decides
    try std.testing.expectEqual(@as(usize, 0), ui.chord.selection());
}

test "Enter runs the selected action as its letter would: only where it applies" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, ".", "t", "hello");
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();

    // text, case, upper case, with nothing selected: it does not apply, nothing happens and the chord ends
    ui.chord.begin();
    for ("tcu") |key| {
        try selectRow(&ui, gpa, &rt, key);
        try std.testing.expect(try ui.chordNav(gpa, &rt, .enter));
    }
    try std.testing.expect(!ui.chord.active());
    _ = try rt.snapshot(&snap, 4, 0);
    try std.testing.expectEqualStrings("hello", snap.rows()[0].text);

    // with the text selected it does
    try rt.run(.select_all);
    ui.chord.begin();
    for ("tcu") |key| {
        try selectRow(&ui, gpa, &rt, key);
        try std.testing.expect(try ui.chordNav(gpa, &rt, .enter));
    }
    _ = try rt.snapshot(&snap, 4, 0);
    try std.testing.expectEqualStrings("HELLO", snap.rows()[0].text);

    // a top-level action: selection mode
    try rt.run(.collapse);
    ui.chord.begin();
    try selectRow(&ui, gpa, &rt, 'v');
    try std.testing.expect(try ui.chordNav(gpa, &rt, .enter));
    _ = try rt.snapshot(&snap, 4, 0);
    try std.testing.expect(snap.selecting);
}

test "the palette shows an action's direct key before its chord" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, ".", "t", "hello\nworld");
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    ui.shortcuts = &.{
        .{ .binding = .{ .editor = "select.all" }, .keys = "Ctrl+A" },
        .{ .binding = .{ .shell = .file_open }, .keys = "Ctrl+O" },
    };
    try ui.openPalette(gpa, &rt);
    var seen_editor = false;
    var seen_shell = false;
    for (0..ui.finder.count()) |i| {
        const item = ui.finder.at(i).?;
        if (std.mem.eql(u8, item.label, "Select all")) {
            seen_editor = true;
            try std.testing.expectEqualStrings("Ctrl+A, Alt+K e a", item.keys); // the keys have a column of their own
            try std.testing.expectEqualStrings("Select the whole text.", item.detail); // and the detail is only the description
        }
        if (std.mem.eql(u8, item.label, keymap.shellLabel(.file_open))) {
            seen_shell = true;
            try std.testing.expectEqualStrings("Ctrl+O, Alt+K f b", item.keys);
            try std.testing.expectEqualStrings(keymap.shellDescription(.file_open), item.detail); // a shell action has a description too
        }
    }
    try std.testing.expect(seen_editor and seen_shell);

    // with no shortcuts the details are what they were
    ui.hideFinder(gpa);
    ui.shortcuts = &.{};
    try ui.openPalette(gpa, &rt);
    for (0..ui.finder.count()) |i| {
        const item = ui.finder.at(i).?;
        if (std.mem.eql(u8, item.label, "Select all")) try std.testing.expectEqualStrings("Alt+K e a", item.keys);
        if (std.mem.eql(u8, item.label, keymap.shellLabel(.file_open))) try std.testing.expectEqualStrings("Alt+K f b", item.keys);
    }
}

test "the palette lists what applies, narrows by typing, and runs the chosen action" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, ".", "t", "hello\nworld");
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);

    try ui.openPalette(gpa, &rt);
    try std.testing.expect(ui.finder.open);
    try std.testing.expect(ui.modal());
    try std.testing.expect(ui.finder.count() > 20); // the catalog, and the shell's own
    // an action that does not apply is not listed: with one caret there is nothing to collapse
    try ui.finder.typeText(gpa, "collapse");
    try std.testing.expectEqual(@as(usize, 0), ui.finder.count());
    try ui.finder.clearQuery(gpa);

    _ = try ui.modalKey(gpa, &rt, .{ .text = "select all" });
    try std.testing.expectEqualStrings("Select all", ui.finder.chosen().?.label);
    try std.testing.expect(std.mem.indexOf(u8, ui.finder.chosen().?.keys, "Alt+K e a") != null); // its chord is shown
    _ = try ui.modalKey(gpa, &rt, .enter);
    try std.testing.expect(!ui.finder.open); // closed, and it ran
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    _ = try rt.snapshot(&snap, 4, 0);
    try std.testing.expect(snap.rows()[0].ranges.len > 0);

    // the shell's actions are in it too, and run through the same path
    try ui.openPalette(gpa, &rt);
    _ = try ui.modalKey(gpa, &rt, .{ .text = "go to line" });
    _ = try ui.modalKey(gpa, &rt, .enter);
    try std.testing.expect(ui.prompt.open);
    try std.testing.expectEqual(keymap.Prompt.Kind.goto_line, ui.prompt.kind);
    // Esc closes the palette and runs nothing
    ui.prompt.hide(gpa);
    try ui.openPalette(gpa, &rt);
    _ = try ui.modalKey(gpa, &rt, .escape);
    try std.testing.expect(!ui.finder.open);
}

test "the syntax actions cycle the style and say what it is now, in a host that has syntax styles" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, ".", "t", "hello");
    defer rt.deinit();
    var ui: Ui = .{ .syntax_supported = true };
    defer ui.deinit(gpa);

    try ui.runBinding(gpa, &rt, .{ .shell = .syntax_next_density });
    try std.testing.expectEqual(keymap.SyntaxStyle{ .density = .rich, .variant = 1 }, ui.syntax_style);
    try std.testing.expectEqualStrings("syntax colours: rich:1", ui.message.items);
    try ui.runBinding(gpa, &rt, .{ .shell = .syntax_next_variant });
    try std.testing.expectEqual(keymap.SyntaxStyle{ .density = .rich, .variant = 2 }, ui.syntax_style);
    try std.testing.expectEqualStrings("syntax colours: rich:2", ui.message.items);
    try ui.runBinding(gpa, &rt, .{ .shell = .syntax_next_density });
    try std.testing.expectEqualStrings("syntax colours: none", ui.message.items);
    // with none there is no variant to go to
    try ui.runBinding(gpa, &rt, .{ .shell = .syntax_next_variant });
    try std.testing.expectEqual(keymap.SyntaxDensity.none, ui.syntax_style.density);
    try std.testing.expectEqualStrings("syntax colours: none has no variants", ui.message.items);
    try ui.runBinding(gpa, &rt, .{ .shell = .syntax_next_density });
    try std.testing.expectEqualStrings("syntax colours: quiet:2", ui.message.items); // the variant was kept
}

test "a host without syntax styles changes nothing and says where they are" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, ".", "t", "hello");
    defer rt.deinit();
    var ui: Ui = .{}; // syntax_supported is false: the window's colours are its own
    defer ui.deinit(gpa);
    try ui.runBinding(gpa, &rt, .{ .shell = .syntax_next_density });
    try ui.runBinding(gpa, &rt, .{ .shell = .syntax_next_variant });
    try std.testing.expectEqual(keymap.SyntaxStyle{}, ui.syntax_style);
    try std.testing.expectEqualStrings("syntax colours are a terminal editor setting", ui.message.items);
}

test "the palette lists the syntax actions only in a host that has syntax styles" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, ".", "t", "hello");
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);

    try ui.openPalette(gpa, &rt);
    try ui.finder.typeText(gpa, "syntax colours");
    try std.testing.expectEqual(@as(usize, 0), ui.finder.count());

    ui.syntax_supported = true;
    try ui.openPalette(gpa, &rt);
    try ui.finder.typeText(gpa, "syntax colours");
    try std.testing.expectEqual(@as(usize, 3), ui.finder.count()); // next density, next variant, and the picker
    _ = try ui.modalKey(gpa, &rt, .{ .text = "next variant" });
    try std.testing.expectEqualStrings("Syntax colours: next variant", ui.finder.chosen().?.label);
    _ = try ui.modalKey(gpa, &rt, .enter); // chosen from the palette, it runs like any other
    try std.testing.expect(!ui.finder.open);
    try std.testing.expectEqual(@as(u8, 2), ui.syntax_style.variant);
}

test "the syntax picker lists every style with what it colours, marks the current one, and applies the one chosen" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, ".", "t", "hello");
    defer rt.deinit();
    var ui: Ui = .{ .syntax_supported = true };
    defer ui.deinit(gpa);

    try ui.runBinding(gpa, &rt, .{ .shell = .syntax_pick });
    try std.testing.expect(ui.finder.open);
    try std.testing.expect(ui.modal());
    try std.testing.expectEqual(keymap.syntax_choices.len, ui.finder.count());
    try std.testing.expectEqualStrings("quiet:1", ui.finder.chosen().?.label);
    try std.testing.expectEqualStrings("(current)", ui.finder.chosen().?.keys);
    try std.testing.expectEqualStrings("keyword red, string green, number magenta", ui.finder.chosen().?.detail);

    // narrowing by typing: the row for rich:2 says what it is, and is not the current one
    _ = try ui.modalKey(gpa, &rt, .{ .text = "rich:2" });
    try std.testing.expectEqualStrings("rich:2", ui.finder.chosen().?.label);
    try std.testing.expectEqualStrings("", ui.finder.chosen().?.keys);
    try std.testing.expect(std.mem.indexOf(u8, ui.finder.chosen().?.detail, "keyword blue") != null);
    _ = try ui.modalKey(gpa, &rt, .enter);
    try std.testing.expect(!ui.finder.open);
    try std.testing.expectEqual(keymap.SyntaxStyle{ .density = .rich, .variant = 2 }, ui.syntax_style);
    try std.testing.expectEqualStrings("syntax colours: rich:2", ui.message.items);

    // opened again, the current style is the one marked; Esc leaves it as it is
    try ui.openSyntaxPicker(gpa);
    _ = try ui.modalKey(gpa, &rt, .{ .text = "rich:2" });
    try std.testing.expectEqualStrings("(current)", ui.finder.chosen().?.keys);
    _ = try ui.modalKey(gpa, &rt, .escape);
    try std.testing.expect(!ui.finder.open);
    try std.testing.expectEqual(keymap.SyntaxStyle{ .density = .rich, .variant = 2 }, ui.syntax_style);

    // none is a row of its own
    try ui.openSyntaxPicker(gpa);
    _ = try ui.modalKey(gpa, &rt, .{ .text = "none" });
    try std.testing.expectEqualStrings("comments only", ui.finder.chosen().?.detail);
    _ = try ui.modalKey(gpa, &rt, .enter);
    try std.testing.expectEqualStrings("syntax colours: none", ui.message.items);
}

test "a host without syntax styles opens no syntax picker and says where they are" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, ".", "t", "hello");
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ui.runBinding(gpa, &rt, .{ .shell = .syntax_pick });
    try std.testing.expect(!ui.finder.open);
    try std.testing.expectEqualStrings("syntax colours are a terminal editor setting", ui.message.items);
    // and the palette does not offer it
    try ui.openPalette(gpa, &rt);
    try ui.finder.typeText(gpa, "syntax colours");
    try std.testing.expectEqual(@as(usize, 0), ui.finder.count());
}

test "the syntax picker is Alt+K l s" {
    var c: keymap.Chord = .{};
    c.begin();
    try std.testing.expectEqual(keymap.Chord.Result.pending, c.press('l'));
    try std.testing.expectEqual(keymap.Shell.syntax_pick, c.press('s').run.shell);
}

test "a paste goes into the fuzzy list's query: its first line, without a trailing carriage return" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, ".", "t", "hello");
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);

    try ui.openPalette(gpa, &rt);
    try std.testing.expect(ui.finder.open);
    try ui.pasted(gpa, &rt, "select all\r\nUndo");
    try std.testing.expect(ui.finder.open);
    try std.testing.expectEqualStrings("select all", ui.finder.query.items);
    try std.testing.expectEqual(@as(usize, 1), ui.finder.count());
    try std.testing.expectEqualStrings("Select all", ui.finder.chosen().?.label);
}

test "quick open lists the project's files and opens the chosen one" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "src");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "src/main.zig", .data = "main" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "build.zig", .data = "build" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    var rt = try editor.Runtime.init(gpa, std.testing.io, root, "t", "");
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);

    try ui.openQuickOpen(gpa, &rt);
    try std.testing.expectEqual(@as(usize, 2), ui.finder.count());
    _ = try ui.modalKey(gpa, &rt, .{ .text = "smn" }); // s, m, n in src/main.zig
    try std.testing.expectEqual(@as(usize, 1), ui.finder.count());
    _ = try ui.modalKey(gpa, &rt, .enter);
    try std.testing.expect(!ui.finder.open);
    try std.testing.expect(std.mem.endsWith(u8, rt.currentPath().?, "src" ++ std.fs.path.sep_str ++ "main.zig"));
}

test "go to line moves the caret, 1-based, and refuses what is not a line" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, ".", "t", "one\ntwo\nthree\nfour");
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();

    try ui.runBinding(gpa, &rt, .{ .shell = .goto_line });
    try std.testing.expect(ui.prompt.open);
    _ = try ui.modalKey(gpa, &rt, .{ .text = "3:2" });
    _ = try ui.modalKey(gpa, &rt, .enter);
    try std.testing.expect(!ui.prompt.open);
    _ = try rt.snapshot(&snap, 4, 0);
    try std.testing.expectEqual(@as(usize, 2), snap.position.line);
    try std.testing.expectEqual(@as(usize, 1), snap.position.col);

    try ui.runBinding(gpa, &rt, .{ .shell = .goto_line });
    _ = try ui.modalKey(gpa, &rt, .{ .text = "nope" });
    _ = try ui.modalKey(gpa, &rt, .enter);
    try std.testing.expect(!ui.prompt.open);
    try std.testing.expect(std.mem.indexOf(u8, ui.message.items, "not a line") != null);
    _ = try rt.snapshot(&snap, 4, 0);
    try std.testing.expectEqual(@as(usize, 2), snap.position.line); // stayed
}

test "search in files lists the matching lines, and the chosen one opens its file at its line" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "sub");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "one\nfind me\nthree" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sub/b.txt", .data = "x\ny\n  and find me too" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    var rt = try editor.Runtime.init(gpa, std.testing.io, root, "t", "");
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();

    // the chord: leader, s, s
    var c: keymap.Chord = .{};
    c.begin();
    try std.testing.expectEqual(keymap.Chord.Result.pending, c.press('s'));
    try std.testing.expectEqual(keymap.Shell.project_search, c.press('s').run.shell);

    try ui.runBinding(gpa, &rt, .{ .shell = .project_search });
    try std.testing.expect(ui.prompt.open);
    try std.testing.expectEqual(keymap.Prompt.Kind.project_search, ui.prompt.kind);
    _ = try ui.modalKey(gpa, &rt, .{ .text = "find me" });
    _ = try ui.modalKey(gpa, &rt, .enter);
    try std.testing.expect(!ui.prompt.open);
    try std.testing.expect(ui.finder.open);
    try std.testing.expectEqual(@as(usize, 2), ui.finder.count());
    try std.testing.expectEqualStrings("a.txt:2", ui.finder.at(0).?.label); // 1-based line
    try std.testing.expectEqualStrings("find me", ui.finder.at(0).?.detail);
    try std.testing.expectEqualStrings("sub/b.txt:3", ui.finder.at(1).?.label);
    try std.testing.expectEqualStrings("and find me too", ui.finder.at(1).?.detail);

    // the list can be narrowed like any other, and Enter opens the file with the caret on the match
    _ = try ui.modalKey(gpa, &rt, .{ .text = "sub" });
    try std.testing.expectEqual(@as(usize, 1), ui.finder.count());
    _ = try ui.modalKey(gpa, &rt, .enter);
    try std.testing.expect(ui.finder.open); // a list of places stays open until Esc
    try std.testing.expect(std.mem.endsWith(u8, rt.currentPath().?, "sub" ++ std.fs.path.sep_str ++ "b.txt"));
    _ = try rt.snapshot(&snap, 4, 0);
    try std.testing.expectEqual(@as(usize, 2), snap.position.line);
    try std.testing.expectEqual(@as(usize, 6), snap.position.col); // at "find me too": after "  and "
    _ = try ui.modalKey(gpa, &rt, .escape);

    // no match: a message, no list; an empty query does nothing
    try ui.runBinding(gpa, &rt, .{ .shell = .project_search });
    _ = try ui.modalKey(gpa, &rt, .{ .text = "zzzzzz" });
    _ = try ui.modalKey(gpa, &rt, .enter);
    try std.testing.expect(!ui.finder.open);
    try std.testing.expect(std.mem.indexOf(u8, ui.message.items, "no match") != null);
    try ui.runBinding(gpa, &rt, .{ .shell = .project_search });
    _ = try ui.modalKey(gpa, &rt, .enter);
    try std.testing.expect(!ui.finder.open);
    try std.testing.expect(!ui.prompt.open);
}

test "search in files says in the title that it stopped at the cap, and the title outlives the search's own arena" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    // One matching line more than the cap: the search stops at `hits_max` and reports that it truncated.
    var many: std.ArrayList(u8) = .empty;
    defer many.deinit(gpa);
    for (0..editor.SearchHits.hits_max + 1) |_| try many.appendSlice(gpa, "needle\n");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "many.txt", .data = many.items });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    var rt = try editor.Runtime.init(gpa, std.testing.io, root, "t", "");
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);

    try ui.runBinding(gpa, &rt, .{ .shell = .project_search });
    _ = try ui.modalKey(gpa, &rt, .{ .text = "needle" });
    _ = try ui.modalKey(gpa, &rt, .enter);

    // Both are still right after the call that ran the search: the title was built in an arena the search freed, and the
    // rows' labels in it too, so the finder must have copies of both.
    try std.testing.expect(ui.finder.open);
    var want: [64]u8 = undefined;
    const expected = try std.fmt.bufPrint(&want, "Search (first {d})", .{editor.SearchHits.hits_max});
    try std.testing.expectEqualStrings(expected, ui.finder.title);
    try std.testing.expectEqual(editor.SearchHits.hits_max, ui.finder.count());
    try std.testing.expectEqualStrings("many.txt:1", ui.finder.at(0).?.label);
    try std.testing.expectEqualStrings("needle", ui.finder.at(0).?.detail);
}

test "the hover box: wrapped and placed, scrolled by the user, dismissed, and shown again for a new text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var ui: Ui = .{};
    var text: std.ArrayList(u8) = .empty;
    for (0..20) |i| try text.print(a, "line {d}\n", .{i});

    const v = (try ui.hoverView(a, text.items, 5, 3, 80, 24)).?;
    try std.testing.expectEqual(@as(usize, 20), v.total);
    try std.testing.expectEqual(@as(usize, 0), v.first);
    try std.testing.expectEqual(@as(usize, Ui.hover_max_height), v.lines.len);
    try std.testing.expectEqualStrings("line 0", v.lines[0]);
    try std.testing.expectEqual(keymap.hover.Spot{ .x = 5, .y = 4, .w = 9, .h = 12, .above = false }, v.spot); // "line 10" is the widest: 7 cells and a cell of padding on each side
    try std.testing.expect(ui.hover_visible);
    try std.testing.expectEqual(v.spot, ui.hover_spot);

    ui.hoverScroll(5);
    try std.testing.expectEqual(@as(usize, 5), (try ui.hoverView(a, text.items, 5, 3, 80, 24)).?.first);
    ui.hoverScroll(100);
    const bottom = (try ui.hoverView(a, text.items, 5, 3, 80, 24)).?;
    try std.testing.expectEqual(@as(usize, 8), bottom.first); // 20 lines, 12 at a time
    try std.testing.expectEqualStrings("line 19", bottom.lines[bottom.lines.len - 1]);
    ui.hoverScroll(-100);
    try std.testing.expectEqual(@as(usize, 0), (try ui.hoverView(a, text.items, 5, 3, 80, 24)).?.first);

    ui.hoverDismiss();
    try std.testing.expect((try ui.hoverView(a, text.items, 5, 3, 80, 24)) == null);
    try std.testing.expect(!ui.hover_visible);
    ui.hoverScroll(3);
    const fresh = (try ui.hoverView(a, "another text", 5, 3, 80, 24)).?; // a new text: shown again, from the top
    try std.testing.expectEqual(@as(usize, 0), fresh.first);
    try std.testing.expectEqual(@as(usize, 1), fresh.total);
    try std.testing.expectEqual(@as(usize, 14), fresh.spot.w); // "another text" is 12 cells, and a cell of padding on each side
    try std.testing.expectEqual(@as(usize, 1), fresh.spot.h);

    // no text: nothing, and the text that was there is forgotten, so the same text comes back
    try std.testing.expect((try ui.hoverView(a, "", 5, 3, 80, 24)) == null);
    try std.testing.expect(!ui.hover_visible);
    ui.hoverDismiss();
    try std.testing.expect((try ui.hoverView(a, "another text", 5, 3, 80, 24)) == null);
    try std.testing.expect((try ui.hoverView(a, "", 5, 3, 80, 24)) == null);
    try std.testing.expect((try ui.hoverView(a, "another text", 5, 3, 80, 24)) != null);
}

test "the hover box is wrapped to the window, and has no room in a window with no rows" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var ui: Ui = .{};
    var text: std.ArrayList(u8) = .empty;
    for (0..60) |_| try text.appendSlice(a, "word ");
    const wide = (try ui.hoverView(a, text.items, 0, 0, 200, 24)).?;
    for (wide.lines) |l| try std.testing.expect(l.len <= Ui.hover_max_width - 2);
    try std.testing.expect(wide.spot.w <= Ui.hover_max_width);
    const narrow = (try ui.hoverView(a, text.items, 0, 0, 30, 24)).?;
    for (narrow.lines) |l| try std.testing.expect(l.len <= 28);
    try std.testing.expect(narrow.spot.w <= 30);
    try std.testing.expect((try ui.hoverView(a, text.items, 0, 0, 30, 1)) == null); // the caret's row is all there is
}

test "the find bar can take its query as a regular expression: Alt+R, the title says so, an invalid pattern says so, and the matches follow" {
    const gpa = std.testing.allocator;
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try rt.run(.{ .insert = "cat dog Cat dog cat1 cat22" });
    try rt.run(.{ .move = .{ .to = 0 } });
    var buf: [96]u8 = undefined;

    try ui.openFind(gpa, &rt);
    try typeInto(&ui, &rt, "cat\\d+");
    try std.testing.expectEqual(@as(usize, 0), rt.searchStatus().count); // a literal: the text has no backslash
    _ = try ui.modalKey(gpa, &rt, .toggle_regex); // the search runs again with the new option
    try std.testing.expectEqual(@as(usize, 2), rt.searchStatus().count);
    try std.testing.expect(std.mem.startsWith(u8, ui.promptTitle(rt.searchStatus(), &buf), "Find .* 1/2"));
    _ = try ui.modalKey(gpa, &rt, .toggle_case);
    try std.testing.expect(std.mem.startsWith(u8, ui.promptTitle(rt.searchStatus(), &buf), "Find Aa .* 1/2")); // options in a fixed order: case, word, regex
    _ = try ui.modalKey(gpa, &rt, .toggle_case);

    // an unfinished pattern: no matches, and the bar says why instead of "no match"
    _ = try ui.modalKey(gpa, &rt, .kill_line);
    try typeInto(&ui, &rt, "cat(");
    try std.testing.expect(rt.searchStatus().invalid);
    const title = ui.promptTitle(rt.searchStatus(), &buf);
    try std.testing.expect(std.mem.indexOf(u8, title, "invalid pattern") != null);
    try std.testing.expect(std.mem.indexOf(u8, title, "no match") == null);
    try typeInto(&ui, &rt, "\\d)");
    try std.testing.expect(!rt.searchStatus().invalid);
    try std.testing.expectEqual(@as(usize, 2), rt.searchStatus().count);

    // off again: the same text is a literal and (being invalid as a pattern only) not invalid
    _ = try ui.modalKey(gpa, &rt, .toggle_regex);
    try std.testing.expect(!rt.searchStatus().invalid);
    try std.testing.expect(std.mem.indexOf(u8, ui.promptTitle(rt.searchStatus(), &buf), ".*") == null);
    try std.testing.expect(!ui.regex);
}

test "replace all with a regex search takes $1 from the groups, and says how many" {
    const gpa = std.testing.allocator;
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try rt.run(.{ .insert = "a-1 b-2" });
    try rt.run(.{ .move = .{ .to = 0 } });
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();
    try ui.openFind(gpa, &rt);
    _ = try ui.modalKey(gpa, &rt, .toggle_regex);
    try typeInto(&ui, &rt, "(\\w)-(\\d)");
    _ = try ui.modalKey(gpa, &rt, .escape);
    try ui.openReplace(gpa, &rt, true);
    try typeInto(&ui, &rt, "$2$1");
    _ = try ui.modalKey(gpa, &rt, .enter);
    try std.testing.expectEqualStrings("replaced 2 matches", ui.message.items);
    _ = try rt.snapshot(&snap, 2, 0);
    try std.testing.expectEqualStrings("1a 2b", snap.rows()[0].text);
}

test "search in files follows the bar's options: regex, and an invalid pattern is a message, not a list" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "one\nfind   me\nFind me\n" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    var rt = try editor.Runtime.init(gpa, std.testing.io, root, "t", "");
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    var buf: [96]u8 = undefined;

    // a literal: the spaces count
    try ui.runBinding(gpa, &rt, .{ .shell = .project_search });
    try typeInto(&ui, &rt, "find\\s+me");
    _ = try ui.modalKey(gpa, &rt, .enter);
    try std.testing.expect(!ui.finder.open);

    // as a regex, with the option shown in the prompt's title; smart case: the lower case query finds both lines
    try ui.runBinding(gpa, &rt, .{ .shell = .project_search });
    _ = try ui.modalKey(gpa, &rt, .toggle_regex);
    try std.testing.expect(std.mem.indexOf(u8, ui.promptTitle(rt.searchStatus(), &buf), ".*") != null);
    try typeInto(&ui, &rt, "find\\s+me");
    _ = try ui.modalKey(gpa, &rt, .enter);
    try std.testing.expect(ui.finder.open);
    try std.testing.expectEqual(@as(usize, 2), ui.finder.count());
    ui.hideFinder(gpa);

    // match case applies too
    try ui.runBinding(gpa, &rt, .{ .shell = .project_search });
    _ = try ui.modalKey(gpa, &rt, .toggle_case);
    try typeInto(&ui, &rt, "find\\s+me");
    _ = try ui.modalKey(gpa, &rt, .enter);
    try std.testing.expectEqual(@as(usize, 1), ui.finder.count());
    ui.hideFinder(gpa);

    // an invalid pattern
    try ui.runBinding(gpa, &rt, .{ .shell = .project_search });
    _ = try ui.modalKey(gpa, &rt, .kill_line);
    try typeInto(&ui, &rt, "find(");
    _ = try ui.modalKey(gpa, &rt, .enter);
    try std.testing.expect(!ui.finder.open);
    try std.testing.expect(std.mem.indexOf(u8, ui.message.items, "invalid pattern") != null);
}

/// `n` places in `file` (lines 0, 1, ... at column 2), owned as `Runtime.freeHits` expects.
fn fakeHits(gpa: std.mem.Allocator, file: []const u8, n: usize, truncated: bool) !editor.SearchHits {
    const items = try gpa.alloc(editor.SearchHit, n);
    var made: usize = 0;
    errdefer {
        editor.Runtime.freeHits(gpa, .{ .items = items[0..made], .truncated = false });
        gpa.free(items);
    }
    for (items, 0..) |*h, i| {
        h.* = .{ .path = try gpa.dupe(u8, file), .line = i, .col = 2, .text = try std.fmt.allocPrint(gpa, "line {d}", .{i}) };
        made += 1;
    }
    return .{ .items = items, .truncated = truncated };
}

test "the places of a name are shown in the list like search in files, and Enter opens the place" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "zero\n  one\n  two\n" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    var rt = try editor.Runtime.init(gpa, std.testing.io, root, "t", "");
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();

    try ui.showHits(gpa, try fakeHits(gpa, "a.txt", 3, false), "References");
    try std.testing.expect(ui.finder.open);
    try std.testing.expectEqualStrings("References", ui.finder.title);
    try std.testing.expectEqual(@as(usize, 3), ui.finder.count());
    try std.testing.expectEqualStrings("a.txt:1", ui.finder.at(0).?.label); // 1-based line
    try std.testing.expectEqualStrings("line 2", ui.finder.at(2).?.detail);
    _ = try ui.modalKey(gpa, &rt, .down);
    _ = try ui.modalKey(gpa, &rt, .enter);
    try std.testing.expect(ui.finder.open); // a list of places stays open until Esc
    try std.testing.expect(std.mem.endsWith(u8, rt.currentPath().?, "a.txt"));
    _ = try rt.snapshot(&snap, 4, 0);
    try std.testing.expectEqual(@as(usize, 1), snap.position.line);
    try std.testing.expectEqual(@as(usize, 2), snap.position.col);
    _ = try ui.modalKey(gpa, &rt, .escape);
    try std.testing.expect(!ui.finder.open);
}

test "the last list of places can be shown again, as it was, after it was closed or replaced" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, "/", "t", "");
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);

    try ui.runBinding(gpa, &rt, .{ .shell = .last_places }); // nothing shown yet
    try std.testing.expect(!ui.finder.open);
    try std.testing.expectEqualStrings("no list to show again", ui.message.items);

    try ui.showHits(gpa, try fakeHits(gpa, "a.txt", 3, false), "References");
    _ = try ui.modalKey(gpa, &rt, .down);
    _ = try ui.modalKey(gpa, &rt, .{ .text = "line" });
    _ = try ui.modalKey(gpa, &rt, .escape);
    try std.testing.expect(!ui.finder.open);

    try ui.runBinding(gpa, &rt, .{ .shell = .last_places });
    try std.testing.expect(ui.finder.open);
    try std.testing.expectEqualStrings("References", ui.finder.title);
    try std.testing.expectEqual(@as(usize, 3), ui.finder.count()); // all the rows: the filter is not kept
    try std.testing.expectEqual(@as(usize, 0), ui.finder.selected);
    try std.testing.expectEqualStrings("line 2", ui.finder.at(2).?.detail);

    // a newer list replaces what is kept; showing the old one again keeps working (the testing allocator checks every copy is freed)
    try ui.showHits(gpa, try fakeHits(gpa, "b.txt", 1, true), "Search");
    _ = try ui.modalKey(gpa, &rt, .escape);
    try ui.runBinding(gpa, &rt, .{ .shell = .last_places });
    var want: [64]u8 = undefined;
    try std.testing.expectEqualStrings(try std.fmt.bufPrint(&want, "Search (first {d})", .{editor.SearchHits.hits_max}), ui.finder.title); // a cut list says so again
    try std.testing.expectEqualStrings("b.txt:1", ui.finder.at(0).?.label);
}

test "which lists keep the keys after Enter: the lists of places, not the choices" {
    try std.testing.expect(Ui.keepsOpen(.project_hits));
    try std.testing.expect(!Ui.keepsOpen(.palette));
    try std.testing.expect(!Ui.keepsOpen(.quick_open));
    try std.testing.expect(!Ui.keepsOpen(.syntax_style));
    try std.testing.expect(!Ui.keepsOpen(.code_actions));
}

test "a list of places stays open through Enter: another place opens, the selection and the filter stay, and Esc frees the hits" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "zero\n  one\n  two\n" });
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    var rt = try editor.Runtime.init(gpa, std.testing.io, root, "t", "");
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    var snap = editor.Snapshot.init(gpa);
    defer snap.deinit();

    try ui.showHits(gpa, try fakeHits(gpa, "a.txt", 3, false), "References");
    _ = try ui.modalKey(gpa, &rt, .down); // row 1
    _ = try ui.modalKey(gpa, &rt, .enter);
    _ = try rt.snapshot(&snap, 4, 0);
    try std.testing.expectEqual(@as(usize, 1), snap.position.line);
    try std.testing.expect(ui.finder.open);
    try std.testing.expectEqual(@as(usize, 3), ui.finder.count()); // the rows are all there
    try std.testing.expectEqual(@as(usize, 1), ui.finder.selected); // and the same one is selected

    _ = try ui.modalKey(gpa, &rt, .down); // row 2, check it, then Enter again: no search to redo
    _ = try ui.modalKey(gpa, &rt, .enter);
    _ = try rt.snapshot(&snap, 4, 0);
    try std.testing.expectEqual(@as(usize, 2), snap.position.line);
    try std.testing.expect(ui.finder.open);

    // typing narrows the list as before, and Enter on the narrowed row still opens its place
    _ = try ui.modalKey(gpa, &rt, .{ .text = "line 0" });
    try std.testing.expectEqual(@as(usize, 1), ui.finder.count());
    _ = try ui.modalKey(gpa, &rt, .enter);
    _ = try rt.snapshot(&snap, 4, 0);
    try std.testing.expectEqual(@as(usize, 0), snap.position.line);
    try std.testing.expect(ui.finder.open);

    _ = try ui.modalKey(gpa, &rt, .escape); // Esc closes it (the testing allocator checks the hits are freed)
    try std.testing.expect(!ui.finder.open);
}

test "the lists that are a choice still close on Enter" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, "/", "t", "");
    defer rt.deinit();
    var ui: Ui = .{ .syntax_supported = true };
    defer ui.deinit(gpa);
    try ui.openSyntaxPicker(gpa);
    try std.testing.expect(ui.finder.open);
    _ = try ui.modalKey(gpa, &rt, .enter);
    try std.testing.expect(!ui.finder.open);
}

test "a list that is cut says so in its title, a list with nothing in it shows nothing, and a new list replaces the old" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, "/", "t", "");
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);

    try ui.showHits(gpa, try fakeHits(gpa, "a.txt", 2, true), "References");
    var want: [64]u8 = undefined;
    const expected = try std.fmt.bufPrint(&want, "References (first {d})", .{editor.SearchHits.hits_max});
    try std.testing.expectEqualStrings(expected, ui.finder.title);

    try ui.showHits(gpa, try fakeHits(gpa, "b.txt", 1, false), "References"); // replaces: the old hits are freed (the testing allocator checks)
    try std.testing.expectEqual(@as(usize, 1), ui.finder.count());
    try std.testing.expectEqualStrings("b.txt:1", ui.finder.at(0).?.label);

    ui.hideFinder(gpa);
    try ui.showHits(gpa, try fakeHits(gpa, "a.txt", 0, false), "References");
    try std.testing.expect(!ui.finder.open);
}

test "a references list that arrives while a prompt is open is dropped with a word, and the prompt keeps the keys" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, "/", "t", "");
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);

    try ui.prompt.show(gpa, .open_path, "");
    try std.testing.expect(ui.modal());
    try ui.showReferences(gpa, try fakeHits(gpa, "a.txt", 2, false)); // the hits are freed here (the testing allocator checks)
    try std.testing.expect(!ui.finder.open);
    try std.testing.expect(ui.prompt.open); // what the user was typing is still there
    try std.testing.expectEqualStrings("references: close the prompt first", ui.message.items);

    // with nothing in the way the list is shown as usual
    ui.prompt.hide(gpa);
    try ui.showReferences(gpa, try fakeHits(gpa, "a.txt", 2, false));
    try std.testing.expect(ui.finder.open);
    try std.testing.expectEqualStrings("References", ui.finder.title);
    try std.testing.expectEqual(@as(usize, 2), ui.finder.count());
}

test "Alt+K l n is the rename chord, and the prompt for it is titled Rename to" {
    var c: keymap.Chord = .{};
    c.begin();
    try std.testing.expectEqual(keymap.Chord.Result.pending, c.press('l'));
    try std.testing.expectEqual(keymap.Shell.rename, c.press('n').run.shell);
    var p: keymap.Prompt = .{};
    defer p.hide(std.testing.allocator);
    try p.show(std.testing.allocator, .rename, "old");
    try std.testing.expectEqualStrings("Rename to", p.title());
}

test "rename without a language server says so and opens no prompt" {
    const gpa = std.testing.allocator;
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try rt.run(.{ .insert = "foo bar" });
    try rt.run(.{ .move = .{ .to = 1 } });
    try ui.runBinding(gpa, &rt, .{ .shell = .rename });
    try std.testing.expect(!ui.prompt.open);
    try std.testing.expect(std.mem.indexOf(u8, ui.message.items, "language server") != null);
}

test "Enter in the rename prompt closes it, and an empty name does nothing; the text of the buffer is not touched by the host" {
    const gpa = std.testing.allocator;
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try rt.run(.{ .insert = "foo bar" });
    try ui.prompt.show(gpa, .rename, "foo");
    _ = try ui.modalKey(gpa, &rt, .enter); // no server: the runtime ignores the command; the prompt is closed all the same
    try std.testing.expect(!ui.prompt.open);
    try ui.prompt.show(gpa, .rename, "");
    _ = try ui.modalKey(gpa, &rt, .enter);
    try std.testing.expect(!ui.prompt.open);
    const text = try rt.documentText(gpa);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("foo bar", text);
}

test "the prompt's title is followed by a colon, but the rename sentence by a space" {
    const gpa = std.testing.allocator;
    var ui: Ui = .{};
    defer ui.deinit(gpa);

    try ui.prompt.show(gpa, .save_as, "notes.txt");
    try std.testing.expectEqualStrings(": ", ui.promptGap());
    ui.prompt.hide(gpa);
    try ui.prompt.show(gpa, .rename, "old");
    try std.testing.expectEqualStrings(" ", ui.promptGap());
}

/// A project with `a.txt` ("foo" on two lines), `sub/b.txt` ("x foo") and `c.txt` (no match), and a runtime on it.
const ReplaceFx = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    rt: editor.Runtime,
    ui: Ui = .{},

    fn init(fx: *ReplaceFx) !void {
        const gpa = std.testing.allocator;
        fx.tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer fx.tmp.cleanup();
        try fx.tmp.dir.createDirPath(std.testing.io, "sub");
        try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "a.txt", .data = "foo\nfoo\n" });
        try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sub/b.txt", .data = "x foo" });
        try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "c.txt", .data = "nothing\n" });
        fx.root = try fx.tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
        errdefer gpa.free(fx.root);
        fx.rt = try editor.Runtime.init(gpa, std.testing.io, fx.root, "t", "");
        fx.ui = .{};
    }

    fn deinit(fx: *ReplaceFx) void {
        fx.ui.deinit(std.testing.allocator);
        fx.rt.deinit();
        std.testing.allocator.free(fx.root);
        fx.tmp.cleanup();
    }

    /// The two prompts: the text to find, then the replacement.
    fn ask(fx: *ReplaceFx, find: []const u8, with: []const u8) !void {
        const gpa = std.testing.allocator;
        try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .project_replace });
        try std.testing.expect(fx.ui.prompt.open);
        try std.testing.expectEqual(keymap.Prompt.Kind.project_replace, fx.ui.prompt.kind);
        try typeInto(&fx.ui, &fx.rt, find);
        _ = try fx.ui.modalKey(gpa, &fx.rt, .enter);
        try std.testing.expect(fx.ui.prompt.open);
        try std.testing.expectEqual(keymap.Prompt.Kind.project_replace_with, fx.ui.prompt.kind);
        try typeInto(&fx.ui, &fx.rt, with);
        _ = try fx.ui.modalKey(gpa, &fx.rt, .enter);
        try std.testing.expect(!fx.ui.prompt.open);
    }

    /// How many buffers have unsaved changes.
    fn dirtyCount(fx: *ReplaceFx) !usize {
        const infos = try fx.rt.buffers(std.testing.allocator);
        defer std.testing.allocator.free(infos);
        var n: usize = 0;
        for (infos) |info| {
            if (info.dirty) n += 1;
        }
        return n;
    }

    fn expectBuffer(fx: *ReplaceFx, path: []const u8, want: []const u8) !void {
        _ = try fx.rt.open(path);
        const got = try fx.rt.documentText(std.testing.allocator);
        defer std.testing.allocator.free(got);
        try std.testing.expectEqualStrings(want, got);
    }
};

test "Alt+K s e is the replace in files chord" {
    var c: keymap.Chord = .{};
    c.begin();
    try std.testing.expectEqual(keymap.Chord.Result.pending, c.press('s'));
    try std.testing.expectEqual(keymap.Shell.project_replace, c.press('e').run.shell);
}

test "replace in files: two prompts, the files with matches are edited in buffers and the message says how many" {
    var fx: ReplaceFx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.ask("foo", "bar");
    try std.testing.expectEqualStrings("replaced 3 matches in 2 files (unsaved: Alt+K f l saves them all)", fx.ui.message.items);
    try fx.expectBuffer("a.txt", "bar\nbar\n");
    try std.testing.expectEqual(@as(usize, 2), try fx.dirtyCount()); // a.txt and sub/b.txt, not c.txt
    try fx.expectBuffer("sub/b.txt", "x bar");
    try fx.expectBuffer("c.txt", "nothing\n");
    const disk = try fx.tmp.dir.readFileAlloc(std.testing.io, "a.txt", std.testing.allocator, .limited(1 << 12));
    defer std.testing.allocator.free(disk);
    try std.testing.expectEqualStrings("foo\nfoo\n", disk); // nothing written yet
    try fx.rt.run(.{ .file = .save_all });
    const after = try fx.tmp.dir.readFileAlloc(std.testing.io, "a.txt", std.testing.allocator, .limited(1 << 12));
    defer std.testing.allocator.free(after);
    try std.testing.expectEqualStrings("bar\nbar\n", after);
}

test "replace in files uses the bar's options: a pattern with groups, and the title shows them" {
    var fx: ReplaceFx = undefined;
    try fx.init();
    defer fx.deinit();
    const gpa = std.testing.allocator;
    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .project_replace });
    _ = try fx.ui.modalKey(gpa, &fx.rt, .toggle_regex);
    var buf: [96]u8 = undefined;
    try std.testing.expectEqualStrings("Replace in files .*", fx.ui.promptTitle(fx.rt.searchStatus(), &buf));
    try typeInto(&fx.ui, &fx.rt, "(f)oo");
    _ = try fx.ui.modalKey(gpa, &fx.rt, .enter);
    try typeInto(&fx.ui, &fx.rt, "$1x");
    _ = try fx.ui.modalKey(gpa, &fx.rt, .enter);
    try fx.expectBuffer("a.txt", "fx\nfx\n");
}

test "replace in files with an empty replacement deletes, and says nothing found or invalid in a message" {
    var fx: ReplaceFx = undefined;
    try fx.init();
    defer fx.deinit();
    try fx.ask("foo", "");
    try fx.expectBuffer("sub/b.txt", "x ");

    const gpa = std.testing.allocator;
    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .project_replace });
    try typeInto(&fx.ui, &fx.rt, "zzzz");
    _ = try fx.ui.modalKey(gpa, &fx.rt, .enter);
    try std.testing.expect(!fx.ui.prompt.open); // no second prompt for a text that is nowhere
    try std.testing.expectEqualStrings("no matches for \"zzzz\"", fx.ui.message.items);

    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .project_replace });
    _ = try fx.ui.modalKey(gpa, &fx.rt, .toggle_regex);
    try typeInto(&fx.ui, &fx.rt, "f(");
    _ = try fx.ui.modalKey(gpa, &fx.rt, .enter);
    try std.testing.expect(!fx.ui.prompt.open);
    try std.testing.expect(std.mem.indexOf(u8, fx.ui.message.items, "invalid pattern") != null);
}

test "Esc in either prompt cancels, and an empty find text does nothing" {
    var fx: ReplaceFx = undefined;
    try fx.init();
    defer fx.deinit();
    const gpa = std.testing.allocator;
    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .project_replace });
    try typeInto(&fx.ui, &fx.rt, "foo");
    _ = try fx.ui.modalKey(gpa, &fx.rt, .enter);
    try typeInto(&fx.ui, &fx.rt, "bar");
    _ = try fx.ui.modalKey(gpa, &fx.rt, .escape); // the second prompt: nothing is replaced (the query is freed: the testing allocator checks)
    try std.testing.expect(!fx.ui.prompt.open);
    try fx.expectBuffer("a.txt", "foo\nfoo\n");
    try std.testing.expectEqual(@as(usize, 0), try fx.dirtyCount());

    try fx.ui.runBinding(gpa, &fx.rt, .{ .shell = .project_replace });
    _ = try fx.ui.modalKey(gpa, &fx.rt, .enter); // empty
    try std.testing.expect(!fx.ui.prompt.open);
}

test "replace in files over more files than the limit says so and changes nothing" {
    var fx: ReplaceFx = undefined;
    try fx.init();
    defer fx.deinit();
    for (0..editor.Runtime.replace_files_max + 1) |i| {
        var name: [16]u8 = undefined;
        try fx.tmp.dir.writeFile(std.testing.io, .{ .sub_path = try std.fmt.bufPrint(&name, "m{d}.txt", .{i}), .data = "needle\n" });
    }
    try fx.ask("needle", "x");
    var want: [96]u8 = undefined;
    const expected = try std.fmt.bufPrint(&want, "more than {d} files have matches: narrow the search", .{editor.Runtime.replace_files_max});
    try std.testing.expectEqualStrings(expected, fx.ui.message.items);
    try fx.expectBuffer("m0.txt", "needle\n");
}

const code_action_items = [_]editor.CodeActionItem{
    .{ .title = "Remove trailing whitespace on line 1", .kind = "quickfix", .preferred = true },
    .{ .title = "Remove all trailing whitespace", .kind = "source.fixAll", .preferred = false },
    .{ .title = "Extract", .kind = "", .preferred = false },
};

test "showCodeActions lists the titles in the server's order, with the kind as the detail and the preferred one marked" {
    const gpa = std.testing.allocator;
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ui.showCodeActions(gpa, &code_action_items);
    try std.testing.expect(ui.finder.open);
    try std.testing.expectEqualStrings("Code actions", ui.finder.title);
    try std.testing.expectEqual(@as(usize, 3), ui.finder.count());
    try std.testing.expectEqualStrings("Remove trailing whitespace on line 1", ui.finder.at(0).?.label);
    try std.testing.expectEqualStrings("quickfix", ui.finder.at(0).?.detail);
    try std.testing.expectEqualStrings("preferred", ui.finder.at(0).?.keys);
    try std.testing.expectEqualStrings("", ui.finder.at(1).?.keys);
    try std.testing.expectEqualStrings("", ui.finder.at(2).?.detail);
    for (0..3) |i| try std.testing.expectEqual(i, ui.finder.at(i).?.value);
}

test "typing narrows the code actions, and a row's value is still its index in the runtime's list" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, "/", "t", "");
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ui.showCodeActions(gpa, &code_action_items);
    try ui.finder.typeText(gpa, "extract");
    try std.testing.expectEqual(@as(usize, 1), ui.finder.count());
    try std.testing.expectEqual(@as(usize, 2), ui.finder.chosen().?.value);
    _ = try ui.modalKey(gpa, &rt, .enter); // runs the action (this runtime has no server: nothing happens) and closes the list
    try std.testing.expect(!ui.finder.open);
    try std.testing.expectEqual(@as(usize, 0), ui.finder_bindings.items.len);
}

test "Escape closes the code action list and nothing else" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, "/", "t", "abc");
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ui.showCodeActions(gpa, &code_action_items);
    _ = try ui.modalKey(gpa, &rt, .escape);
    try std.testing.expect(!ui.finder.open);
    const text = try rt.documentText(gpa);
    defer gpa.free(text);
    try std.testing.expectEqualStrings("abc", text);
}

test "no code actions show nothing; a list that arrives while a prompt is open is dropped with a word" {
    const gpa = std.testing.allocator;
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try ui.showCodeActions(gpa, &.{});
    try std.testing.expect(!ui.finder.open);
    try ui.prompt.show(gpa, .open_path, "");
    try ui.showCodeActions(gpa, &code_action_items);
    try std.testing.expect(!ui.finder.open);
    try std.testing.expect(ui.prompt.open); // what the user was typing is still there
    try std.testing.expectEqualStrings("code actions: close the prompt first", ui.message.items);
    ui.prompt.hide(gpa);
    try ui.showCodeActions(gpa, &code_action_items);
    try std.testing.expect(ui.finder.open);
}

test "Alt+K l x is the code actions chord, and the palette has the action" {
    var c: keymap.Chord = .{};
    c.begin();
    try std.testing.expectEqual(keymap.Chord.Result.pending, c.press('l'));
    try std.testing.expectEqualStrings("lsp.code_actions", c.press('x').run.editor);
    try std.testing.expect(editor.actions.byId("lsp.code_actions") != null);
}

test "the text size chords: in the window they ask the host, in the terminal they say the font is the terminal's and the palette does not offer them" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    var rt = try editor.Runtime.init(gpa, std.testing.io, root, "scratch", "");
    defer rt.deinit();

    var term: Ui = .{}; // font_supported is false
    defer term.deinit(gpa);
    try term.runBinding(gpa, &rt, .{ .shell = .font_bigger });
    try std.testing.expectEqualStrings("the terminal's font is the terminal's", term.message.items);
    try std.testing.expect(term.takeFontRequest() == null);
    try term.openPalette(gpa, &rt);
    for (term.finder.items.items) |item| {
        try std.testing.expect(!std.mem.eql(u8, item.label, "Bigger text"));
        try std.testing.expect(!std.mem.eql(u8, item.label, "Smaller text"));
        try std.testing.expect(!std.mem.eql(u8, item.label, "Reset text size"));
    }

    var win: Ui = .{ .font_supported = true };
    defer win.deinit(gpa);
    try win.runBinding(gpa, &rt, .{ .shell = .font_bigger });
    try std.testing.expectEqual(@as(?keymap.FontAction, .bigger), win.takeFontRequest());
    try std.testing.expect(win.takeFontRequest() == null); // taken once
    try win.runBinding(gpa, &rt, .{ .shell = .font_smaller });
    try win.runBinding(gpa, &rt, .{ .shell = .font_reset }); // the last one wins, as a key repeat would
    try std.testing.expectEqual(@as(?keymap.FontAction, .reset), win.takeFontRequest());
    try std.testing.expectEqualStrings("", win.message.items);
    try win.openPalette(gpa, &rt);
    var found = false;
    for (win.finder.items.items) |item| found = found or std.mem.eql(u8, item.label, "Bigger text");
    try std.testing.expect(found);
}

test "themes in the terminal: a message, and the palette does not offer them" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    var rt = try editor.Runtime.init(gpa, std.testing.io, root, "scratch", "");
    defer rt.deinit();
    var term: Ui = .{};
    defer term.deinit(gpa);
    try term.runBinding(gpa, &rt, .{ .shell = .theme_pick });
    try std.testing.expectEqualStrings("themes are a window editor feature", term.message.items);
    try std.testing.expect(!term.finder.open);
    try term.runBinding(gpa, &rt, .{ .shell = .theme_reload });
    try std.testing.expectEqualStrings("themes are a window editor feature", term.message.items);
    try std.testing.expect(term.takeThemeRequest() == null);
    try term.openPalette(gpa, &rt);
    for (term.finder.items.items) |item| {
        try std.testing.expect(!std.mem.eql(u8, item.label, "Themes..."));
        try std.testing.expect(!std.mem.eql(u8, item.label, "Reload theme"));
    }
}

test "the theme picker: the built-ins, then the files; the current one marked and selected; Enter asks the host for it; reload asks for the current one" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "cfg/themes");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "cfg/themes/night.zon", .data = ".{}" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "cfg/themes/Amber.zon", .data = ".{}" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "cfg/themes/light.zon", .data = ".{}" }); // named like a built-in: the built-in wins
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(root);
    var rt = try editor.Runtime.init(gpa, std.testing.io, root, "scratch", "");
    defer rt.deinit();
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const path = try std.fs.path.join(gpa, &.{ root, "cfg", "settings.zon" });
    defer gpa.free(path);
    try env.put("LCOD_CONFIG", path);
    if (try rt.loadSettings(&env)) |problem| gpa.free(problem);

    var ui: Ui = .{ .theme_supported = true, .theme_builtins = &.{ "dark", "light" } };
    defer ui.deinit(gpa);
    try ui.setThemeCurrent(gpa, "light");
    try ui.showThemePicker(gpa, &rt);
    try std.testing.expect(ui.finder.open);
    try std.testing.expectEqual(Ui.FinderKind.themes, ui.finder_kind);
    try std.testing.expectEqualStrings("Themes", ui.finder.title);
    const items = ui.finder.items.items;
    try std.testing.expectEqual(@as(usize, 4), items.len);
    try std.testing.expectEqualStrings("dark", items[0].label);
    try std.testing.expectEqualStrings("built-in", items[0].detail);
    try std.testing.expectEqualStrings("light", items[1].label);
    try std.testing.expectEqualStrings("built-in, current", items[1].detail);
    try std.testing.expectEqualStrings("Amber", items[2].label);
    try std.testing.expectEqualStrings("file", items[2].detail);
    try std.testing.expectEqualStrings("night", items[3].label);
    try std.testing.expectEqual(@as(usize, 1), ui.finder.selected); // the current one

    _ = try ui.modalKey(gpa, &rt, .down);
    _ = try ui.modalKey(gpa, &rt, .down); // night
    _ = try ui.modalKey(gpa, &rt, .enter);
    try std.testing.expect(!ui.finder.open);
    const asked = ui.takeThemeRequest().?;
    defer gpa.free(asked);
    try std.testing.expectEqualStrings("night", asked);
    try std.testing.expect(ui.takeThemeRequest() == null); // taken once

    try ui.showThemePicker(gpa, &rt);
    _ = try ui.modalKey(gpa, &rt, .escape);
    try std.testing.expect(!ui.finder.open);
    try std.testing.expect(ui.takeThemeRequest() == null); // Esc asks for nothing

    try ui.runBinding(gpa, &rt, .{ .shell = .theme_reload });
    const again = ui.takeThemeRequest().?;
    defer gpa.free(again);
    try std.testing.expectEqualStrings("light", again); // the current one

    var fresh: Ui = .{ .theme_supported = true, .theme_builtins = &.{ "dark", "light" } };
    defer fresh.deinit(gpa);
    try fresh.runBinding(gpa, &rt, .{ .shell = .theme_reload });
    try std.testing.expectEqualStrings("no theme to reload", fresh.message.items);
    try std.testing.expect(fresh.takeThemeRequest() == null);
}

test "the wheel moves the selection of whatever lists, and is not the text's while a question is up" {
    const gpa = std.testing.allocator;
    var rt = try runtime();
    defer rt.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    try std.testing.expect(!ui.listWheel(1)); // nothing is listed: the text's

    ui.chord.begin();
    try std.testing.expect(ui.listWheel(1));
    try std.testing.expectEqual(@as(usize, 1), ui.chord.selection());
    try std.testing.expect(ui.listWheel(-5));
    try std.testing.expectEqual(@as(usize, 0), ui.chord.selection()); // it stops at the end
    ui.chord.cancel();

    try ui.openPalette(gpa, &rt);
    try std.testing.expect(ui.listWheel(1) and ui.listWheel(1) and ui.listWheel(-1));
    try std.testing.expectEqual(@as(usize, 1), ui.finder.selected);
    try std.testing.expect(try ui.modalKey(gpa, &rt, .escape));

    ui.picker.show(gpa, try rt.buffers(gpa));
    try std.testing.expect(ui.listWheel(5));
    try std.testing.expectEqual(@as(usize, 0), ui.picker.selected);
    try std.testing.expect(try ui.modalKey(gpa, &rt, .escape));

    try ui.openFilePicker(gpa, &rt);
    try std.testing.expect(ui.listWheel(2));
    try std.testing.expectEqual(@as(usize, 2), ui.files.selected);
    try std.testing.expect(try ui.modalKey(gpa, &rt, .tab)); // the row's actions
    try std.testing.expect(ui.listWheel(1));
    try std.testing.expectEqual(@as(usize, 1), ui.row_menu.selected);
    try std.testing.expectEqual(@as(usize, 2), ui.files.selected); // the list underneath stays

    try rt.run(.{ .insert = "x" });
    try ui.requestQuit(gpa, &rt);
    try std.testing.expect(ui.listWheel(1));
}

test "copy path and copy relative path of the current file; a buffer with no file says so" {
    const gpa = std.testing.allocator;
    var rt = try runtime();
    defer rt.deinit();
    var mem = keymap.MemoryClipboard.init(gpa);
    defer mem.deinit();
    var ui: Ui = .{};
    defer ui.deinit(gpa);
    ui.clipboard = mem.clipboard();
    try ui.runBinding(gpa, &rt, .{ .shell = .copy_path });
    try std.testing.expectEqualStrings("this buffer has no file", ui.message.items);
    _ = try rt.open("src/nowhere.txt");
    try ui.runBinding(gpa, &rt, .{ .shell = .copy_relative_path });
    try std.testing.expectEqualStrings("src" ++ std.fs.path.sep_str ++ "nowhere.txt", mem.text.items);
    try ui.runBinding(gpa, &rt, .{ .shell = .copy_path });
    try std.testing.expectEqualStrings(rt.currentPath().?, mem.text.items);
}

/// A listener for the tests below: what it says, and what was asked of it.
const FakeListener = struct {
    listening: bool = true,
    paused: bool = false,
    peers: usize = 2,
    names: []const u8 = "claude-code, opencode",
    dropped: usize = 0,
    allowed: usize = 0,
    stopped: usize = 0,

    fn control(f: *FakeListener) ListenControl {
        return .{ .ctx = f, .status = status, .drop = drop, .allow = allow, .stop = stop, .review = review, .diff = diff };
    }

    fn status(ctx: *anyopaque, names: []u8) keymap.status.Listener {
        const f: *FakeListener = @ptrCast(@alignCast(ctx));
        const n = @min(names.len, f.names.len);
        @memcpy(names[0..n], f.names[0..n]);
        return .{ .listening = f.listening, .paused = f.paused, .peers = f.peers, .names = names[0..n] };
    }

    fn review(_: *anyopaque, _: *editor.Runtime, what: Review, _: u32, _: []u8) []const u8 {
        return @tagName(what);
    }

    fn diff(_: *anyopaque, _: *editor.Runtime, gpa: std.mem.Allocator) ?Diff {
        const text = gpa.dupe(u8, "@ #7 fake: rename\n-old line\n+new line\n context") catch return null;
        return .{ .id = 7, .text = text };
    }

    fn drop(ctx: *anyopaque) usize {
        const f: *FakeListener = @ptrCast(@alignCast(ctx));
        f.dropped += 1;
        f.paused = true;
        const n = f.peers;
        f.peers = 0;
        return n;
    }

    fn allow(ctx: *anyopaque) void {
        const f: *FakeListener = @ptrCast(@alignCast(ctx));
        f.allowed += 1;
        f.paused = false;
    }

    fn stop(ctx: *anyopaque) void {
        const f: *FakeListener = @ptrCast(@alignCast(ctx));
        f.stopped += 1;
        f.listening = false;
        f.paused = false;
        f.peers = 0;
    }
};

test "the listener's actions: disconnect pauses, resume allows, stop closes; a host that does not listen says so" {
    const gpa = std.testing.allocator;
    var rt = try editor.Runtime.init(gpa, std.testing.io, ".", "x", "");
    defer rt.deinit();

    var plain: Ui = .{};
    defer plain.deinit(gpa);
    for ([_]keymap.Shell{ .listen_drop, .listen_resume, .listen_stop }) |action| {
        try plain.runBinding(gpa, &rt, .{ .shell = action });
        try std.testing.expect(std.mem.indexOf(u8, plain.message.items, "not listening here") != null);
    }
    var buf: [64]u8 = undefined;
    try std.testing.expect(!plain.listenerStatus(&buf).listening);

    var fake: FakeListener = .{};
    var ui: Ui = .{ .listen = fake.control() };
    defer ui.deinit(gpa);
    const before = ui.listenerStatus(&buf);
    try std.testing.expect(before.listening and !before.paused);
    try std.testing.expectEqual(@as(usize, 2), before.peers);
    try std.testing.expectEqualStrings("claude-code, opencode", before.names);

    // resuming what is not paused changes nothing
    try ui.runBinding(gpa, &rt, .{ .shell = .listen_resume });
    try std.testing.expectEqualStrings("not paused: agents may connect", ui.message.items);
    try std.testing.expectEqual(@as(usize, 0), fake.allowed);

    try ui.runBinding(gpa, &rt, .{ .shell = .listen_drop });
    try std.testing.expectEqualStrings("disconnected 2 programs; new connections are refused until Alt+K i r", ui.message.items);
    try std.testing.expect(ui.listenerStatus(&buf).paused);
    try ui.runBinding(gpa, &rt, .{ .shell = .listen_drop });
    try std.testing.expectEqualStrings("already paused: Alt+K i r lets agents connect again", ui.message.items);
    try std.testing.expectEqual(@as(usize, 1), fake.dropped); // the second one asked nothing of the listener

    try ui.runBinding(gpa, &rt, .{ .shell = .listen_resume });
    try std.testing.expectEqualStrings("agents may connect again", ui.message.items);
    try std.testing.expect(!ui.listenerStatus(&buf).paused);

    // with nobody attached, a disconnect still pauses, and says so
    try ui.runBinding(gpa, &rt, .{ .shell = .listen_drop });
    try std.testing.expectEqualStrings("no program is attached; new connections are refused until Alt+K i r", ui.message.items);
    try std.testing.expectEqual(@as(usize, 2), fake.dropped);

    try ui.runBinding(gpa, &rt, .{ .shell = .listen_stop });
    try std.testing.expectEqualStrings("stopped listening: the socket is closed", ui.message.items);
    try std.testing.expectEqual(@as(usize, 1), fake.stopped);
    // it no longer listens: all three say so, and nothing more is asked of it
    for ([_]keymap.Shell{ .listen_drop, .listen_resume, .listen_stop }) |action| {
        try ui.runBinding(gpa, &rt, .{ .shell = action });
        try std.testing.expectEqualStrings("not listening", ui.message.items);
    }
    try std.testing.expectEqual(@as(usize, 1), fake.stopped);
    try std.testing.expectEqual(@as(usize, 2), fake.dropped);
    try std.testing.expect(!ui.listenerStatus(&buf).listening);
}
