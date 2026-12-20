# cub

A spiritual successor to Emacs built around **simplicity**, **performance**, and **extensibility**.

**cub** pairs a small, fast **C3 core** (text storage, windowing, rendering, IO, search) with a hackable **LuaJIT layer** (keymaps, commands, modes, hooks, config).

> **Status:** Early prototype (pre-0.1). Currently has a working B-tree SumTree text buffer (`TextBuf`) and a basic software-rendered window in C3.

See [DESIGN.md](DESIGN.md) for the architecture, guiding principles, and the `0.1` scope.

## Core Idea
- **Mechanism in C3:** keep memory, `TextBuf` (SumTree), rendering, and hot paths small, fast, and predictable.
- **Policy in LuaJIT:** keep keybindings, commands, modes, and workflows easy to inspect and change without recompiling.
- **Same spirit as Emacs:** buffers, point/mark, commands, keymaps, hooks, and self-documentation—without legacy bloat.

## Build
Requires the C3 compiler (`c3c`):

```sh
c3c build
c3c run
```
