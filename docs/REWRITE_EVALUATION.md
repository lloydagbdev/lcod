# Architecture evaluation and realignment

## Scope and status

This document consolidates the read-only evaluation of the current lcod worktree and the requested local `x-gris`
checkout at `/home/lloyd/d/x/x-gris` (`dafcfadbea7945fda8c64442ed45a021d3656e6c`, branch `skeleton`). The currently
pinned `fugon-gris` dependency is revision `1e2b85e8d9e5af50ed90552e1784d51261dc495b`.

It records an evaluation and a proposed direction, not implemented architecture or a commitment to a particular
frontend toolkit. The worktree already contained modifications when the evaluation started.

`lcod` is a temporary name. The intended future name for the project is **fugon**. References to `lcod` below describe
the current codebase and do not commit to keeping that name.

## Development model

Development of **fugon** is intended to be AI/agent-assisted as part of the normal workflow. Agent-generated changes
should remain reviewable through explicit architecture boundaries, tests, and documentation.

## Consolidated verdict

A full rewrite of lcod is technically possible, but it is **not recommended**. The editor core already has useful
boundaries and a substantial test baseline. The appropriate work is architecture realignment and separation of
concerns: extract a pure editing core, define a host runtime, make optional capabilities composable, and let frontends
be independent.

The existing module boundaries, `Runtime` facade, stable IDs, data-oriented commands, snapshots, storage conformance
suites, syntax fuzzing, and protocol/session tests are worth preserving. Large host files and circular imports are
reasons to split code by responsibility, not to discard the editing model.

## Proposed target shape

```text
TUI / GUI / Avalonia / Qt / game editor / other host application
        |
        | direct host-library use for built-in frontends,
        | or a versioned protocol for external frontends
        v
Neutral lcod host runtime
  base runtime + optional build-time modules
        |
Pure editing core
  text, buffers, commands, workspace/views, snapshots
```

The important boundary is dependency direction, not the number of repositories. Separate modules and executables in
one repository can provide most of the independence; separate packages are useful when frontends need independent
release cycles.

### Pure core

The pure core contains text, buffers, commands, workspace/views, selections, history, and snapshots. It has no I/O,
windowing, terminal emulation, agent policy, or frontend types.

### Host runtime

The proposed `lcod-host` runtime contains files, settings, processes, polling, and events. It may compose optional
services, but its execution model must remain explicit: either frontends drive its polling, or a dedicated host process
owns the loop. Hidden threads and clocks do not belong in the pure core.

### Frontends and capabilities

TUI and GUI do **not** need full feature parity. They share editing semantics, while each owns input, rendering,
layout, and capabilities. GUI terminal emulation is a deliberate host capability, not a requirement for TUI.

AI agent integration follows the same rule. The reusable ACP protocol client can remain a library, while agent
sessions, panels, permissions, keybindings, and MCP/listener wiring are host-app composition and optional per frontend.
Shared UI models should be extracted only where they genuinely reduce drift; a monolithic shared `keymap.Ui` is not a
requirement.

## Embed protocol and external frontends

The existing `--embed` design already anticipates external clients, but its current host level still runs TUI code,
including `src/tui` state, drawing, keymap, and vaxis. A manifest or process-launch change alone would not make the TUI
independent. The target is a neutral `lcod-host --embed` or `lcod-embed` process running the host runtime without a
frontend.

One versioned, language-neutral protocol can support two presentation levels:

- **Grid mode:** input and screen pictures for simple clients.
- **Rich mode:** commands, snapshots, events, and stable IDs for native frontends.

The contract needs capability negotiation, lifecycle, stable IDs and DTOs, input and command messages, snapshots with
decorations/selections/carets/viewport state, events, and backpressure. It must not expose Zig buffers, workspaces,
pointers, or other internal types. Built-in TUI and GUI frontends may use the host library in-process; external
frontends only need a protocol client and do not need to compile or link lcod.

### Embedding lcod in an existing application

A game editor or another existing application can own the surrounding UI and rendering while embedding an lcod editor
surface. The host application chooses its toolbars, asset browser, scene viewport, and other features.

A picture-only grid is sufficient for a simple client, but arbitrary rendering needs semantic text and decoration
data as well as geometry. The contract must define UTF-8 and invalid-byte handling, tabs, wide characters, line
endings, and which side owns text layout. Surface focus, resize, input routing, and viewport state also need to be
explicit.

The current embed service is effectively one attached surface (`surface == 0`). One host process per embedded editor
is a simpler initial option; multiple surfaces in one process can be designed later.

## Build-time modularity

`lcod-host` should be modular at build time so a minimal embedded host need not carry every grammar and service.
Optional modules can include:

- tree-sitter runtime and grammars, individually or in groups;
- language-server clients;
- debug-adapter, agent, version-control, terminal, embed/listen, and platform-specific support.

Grammar support and language-server support are separate choices: highlighting can exist without a server, and a
server can exist without tree-sitter highlighting.

Build options select modules and dependencies. Runtime settings can still enable or disable services without a
rebuild. The protocol schema stays stable; capability negotiation reports what the build contains, and unavailable
commands return a normal unsupported/failed result.

Useful profiles are **minimal** (editing core and base file/runtime support), **editor** (syntax, language servers, and
VCS), and **full** (all optional integrations). At minimum, minimal and full builds should both be compiled and
tested.

## Assessment of `x-gris`

The local `x-gris` checkout is an **experimental project under construction**, not a finished replacement. It is
intended to be renamed simply `gris` when it is more complete and the `fugon-*`/`x-*` prefixes are removed. That
naming and maturity context should be retained in any future evaluation.

A manifest-only switch is not feasible:

- The application contract, `run` signature, events, fonts, canvas, geometry, and headless testing API differ from
  what `src/desktop` uses.
- The existing `src/tiles` algorithms use `Rect` operations that the candidate does not provide unchanged, so they
  need a local geometry adapter or call-site adaptation.
- lcod uses `Canvas`, `Path`, icons, `Font.cell_width`, custom cell drawing, and `gris.testing.Driver`; the candidate
  does not expose the same surface.
- Its documentation describes a draft/proposal. Its `HANDOFF.md` lists no X11, drag-and-drop, primary selection, or
  font fallback, and only one window per context. Those gaps matter to lcod's desktop and Windows goals.

The low-level `Context`/`DrawList` API could support a port in principle, but it would still require a real
desktop-host migration, including a monospace/cell-metric strategy and replacement of the current headless test
driver. It would not require rewriting the editor core or the pure tiling algorithms.

Suggested gap coverage for a future evaluation includes platform and window lifecycle, pointer capture and IME,
clipboard/primary selection, font fallback and cell metrics, multiple windows, device loss, and headless/live test
coverage. These are migration prerequisites, not reasons to reject the project now.

## Correctness and maintainability findings

The review found localized problems that a rewrite would not automatically solve:

- **Agent workspace boundary:** `src/editor/runtime_agent.zig` lexically resolves a path, checks that it is inside the
  root, and then reads it. A symlink can make the read follow a target outside the workspace; canonicalization and a
  symlink regression test are needed.
- **Root-change ownership:** `src/editor/runtime.zig` in `setRoot` has both an `errdefer` free and a manual free on the
  `openDir` error path. An allocation failure in the error-reporting path can therefore double-free the path.
- **LSP URI identity:** `src/lsp/proto.zig` says it compares decoded paths, but compares raw URI suffixes. Equivalent
  percent-encoded file URIs can compare unequal, affecting diagnostics and freshness checks.
- **Transport progress and backpressure:** `src/rpc/transport.zig` acknowledges that Windows writes can stall, and its
  output queue has no byte/message bound. A stopped server can affect the host tick or cause unbounded retention.
- **Width consistency:** `src/protocol/width.zig` and `src/editor/width.zig` have different malformed-UTF-8 and control
  character rules. The implementations should share one contract.
- **Seam enforcement:** `tests/seam_check.zig` scans a hardcoded set of files for a small set of tokens. It is a useful
  spot check, but not an import-level guarantee; many production host files are not covered.

These findings need focused regression tests and, where appropriate, failing-allocator and hostile-input cases. They
do not justify replacing the whole editor.

## Recommended order

1. Fix the high-priority correctness and security findings, with regression tests.
2. Extract pure editor types and remove core/runtime import cycles while preserving the host-facing API.
3. Define the base host runtime and optional module boundaries, including build-time feature selection.
4. Split large host/UI files by actual frontend need rather than forcing full parity or one monolithic shared UI.
5. Put terminal emulation and agent integration behind host capability boundaries.
6. Extract a neutral embed host and stabilize the versioned grid/rich protocol and editor-surface contract.
7. Keep the pinned gris for now. If `x-gris` is the strategic choice, first prove a single-pane desktop host over its
   low-level API, with a local `Rect` adapter, explicit monospace metrics, and headless pixel tests.
8. Reconsider a full rewrite only if new architectural requirements make the existing core unsuitable.

## Verification

The evaluation was based on read-only source and documentation inspection. No builds or tests were run during the
evaluation. This document was written later at the user's request; it does not report new test results.
