# Language servers and the other optional programs

This is the list of optional programs the editor can use for a language: the language server of each language, the debugger adapter, and git.
It says how to install each one on Fedora, with one command per program. It is written for Fedora Linux 45, checked on 2026-11-22. Other systems follow later.

The editor finds a server by itself: it runs the first word of the command in the language table (`src/syntax/highlight.zig`) from the `PATH`, the first
time a file of that language is opened. Nothing has to be configured, and a missing program is not an error: the editor keeps working with syntax
colours and without diagnostics, completion, hover and the rest (`docs/USER_GUIDE.md`, section 8).

Most commands below install into the home directory (`~/.local/bin`, `~/.local/share`, the npm prefix, the .NET tools directory). Those directories
must be on the `PATH`; `~/.local/bin` and `~/.dotnet/tools` usually are. `dnf` commands need `sudo`; the others do not.

## Installers on Fedora

| Installer | On this machine | Gets you |
|---|---|---|
| `dnf` | yes | Fedora packages, installed system-wide (needs `sudo`) |
| `npm` | yes, under nvm (node 24) | JavaScript servers; global installs need no root because nvm's prefix is in the home directory |
| `pip` | yes | Python packages; `pip install --user`, or `pipx` for isolated programs |
| `pipx` | no (`sudo dnf install pipx`) | isolated Python programs, no root |
| `cargo` / `rustup` | yes | Rust tools, including `rust-analyzer` |
| `dotnet` | yes | .NET tools, including `csharp-ls` |
| `gem` | no (`sudo dnf install ruby`; `ruby` provides `gem`) | Ruby gems, including `solargraph` |
| `go` | no (`sudo dnf install golang`) | Go tools; not needed for `gopls`, which Fedora packages |
| `java` | yes (OpenJDK 25) | `jdtls` and `kotlin-language-server` need a Java runtime |
| `luarocks`, `composer` | no | not needed: the Lua and PHP servers install another way |
| `curl`, `tar`, `unzip` | yes | the release archives below |

Fedora's `npm` comes with the `nodejs` package (`nodejs-npm` is pulled in as a recommendation), but on this machine node is from nvm.

## Compiled languages

| Language | Program | Install on Fedora |
|---|---|---|
| Zig | `zls` | `mkdir -p ~/.local/bin && curl -fLo /tmp/zls.tar.xz https://github.com/zigtools/zls/releases/download/0.17.0/zls-x86_64-linux.tar.xz && tar -xJf /tmp/zls.tar.xz -C ~/.local/bin` |
| C (and C++) | `clangd` | `sudo dnf install clang-tools-extra` |
| Rust | `rust-analyzer` | `rustup component add rust-analyzer` (or `sudo dnf install rust-analyzer`) |
| Go | `gopls` | `sudo dnf install gopls` (or `go install golang.org/x/tools/gopls@latest` with Go installed) |
| Java | `jdtls` | `mkdir -p ~/.local/share/jdtls ~/.local/bin && curl -fLo /tmp/jdtls.tar.gz https://download.eclipse.org/jdtls/snapshots/jdt-language-server-latest.tar.gz && tar -xzf /tmp/jdtls.tar.gz -C ~/.local/share/jdtls && ln -sf ~/.local/share/jdtls/bin/jdtls ~/.local/bin/jdtls` |
| Kotlin | `kotlin-language-server` | `mkdir -p ~/.local/share/kls ~/.local/bin && curl -fLo /tmp/kls.zip https://github.com/fwcd/kotlin-language-server/releases/download/1.3.13/server.zip && unzip -q -o /tmp/kls.zip -d ~/.local/share/kls && ln -sf ~/.local/share/kls/bin/kotlin-language-server ~/.local/bin/kotlin-language-server` |
| C# | `csharp-ls` | `dotnet tool install -g csharp-ls` |
| Swift | `sourcekit-lsp` | comes with the Swift toolchain: download one from https://www.swift.org/install/linux/ and put its `usr/bin` on the `PATH` (not verified here) |
| Haskell | `haskell-language-server-wrapper` | `ghcup install hls` (install ghcup first: https://www.haskell.org/ghcup/) (not verified here) |
| OCaml | `ocamllsp` | `opam install ocaml-lsp-server` (needs opam: `sudo dnf install opam`) (not verified here) |
| Nix | `nil` | `nix profile install nixpkgs#nil`, or a release binary from https://github.com/oxalica/nil/releases (not verified here) |
| Protocol Buffers | `protols` | `cargo install protols` (the crate on crates.io; not verified here) |
| GLSL | none by default | - |

All of these are in the editor's table. C++ files use the same `clangd` as C (each language starts its own copy). OCaml and OCaml interface files (`.ml` and `.mli`) use the same `ocamllsp`, again one copy per language.

- `zls` must match the Zig version closely; Zig 0.17.1 goes with zls 0.17.0. A mismatched pair often refuses to start or reports odd parses.
- `clangd` is in Fedora's `clang-tools-extra` package; the `clang` package is not needed for it, but the project needs a `compile_commands.json` to be
  useful.
- `rustup component add rust-analyzer` is the version that matches the installed toolchain; the Fedora package is a standalone build.
- `gopls` in Fedora is 0.18.1 (from the `fedora` repo, built for f43), older than what `go install` would give.
- `jdtls` and `kotlin-language-server` need a Java runtime; OpenJDK 25 is installed here. Java projects also want a JDK (`javac`), which the headless
  runtime does not have: `sudo dnf install java-25-openjdk-devel`.
- `csharp-ls` needs the .NET SDK; it installs into `~/.dotnet/tools`. It looks for a solution (`.sln`, `.slnx`) under the folder lcod was opened in, so
  open the editor at the solution's folder. With more than one solution there, name one: `LCOD_LSP_C_SHARP="csharp-ls --solution App.sln"`.
- `jdtls` needs `python3` (its launcher is a script) and reads the Maven or Gradle project in the folder lcod was opened in; the first start of a
  project downloads its build plugins, so give it a while. The table starts it with
  `--jvm-arg=-Djava.import.generatesMetadataFilesAtProjectRoot=false`: without it, jdtls writes `.project`, `.classpath` and `.settings/` into the
  project (keep that argument if you set `LCOD_LSP_JAVA`). Its index is kept under `~/.cache/jdtls/`, one folder per project folder *name*, so two
  projects in folders of the same name share it; give one its own with
  `LCOD_LSP_JAVA="jdtls --jvm-arg=-Djava.import.generatesMetadataFilesAtProjectRoot=false -data /some/folder"`.
- Without a full JDK (`javac`) jdtls does not build the project ("Failed to init ct.sym"). It says so about the project folder, which lcod does not show,
  so the only sign is weaker results: install the `-devel` package above.
- Go to definition on a symbol from the JDK or a .NET library answers `no definition found`.
- Debugging is not wired for Java. C# debugs with `netcoredbg` (below).
- The tarball and zip layouts above (`bin/jdtls`, `bin/kotlin-language-server`, a top-level `zls`) are the projects' usual ones. Check what the archive
  actually holds if a link is broken.

## Scripting languages

| Language | Program | Install on Fedora |
|---|---|---|
| Python | `pyright-langserver` | `npm i -g pyright` (or `pipx install pyright`, `pipx` first) |
| Lua | `lua-language-server` | `mkdir -p ~/.local/share ~/.local/bin && curl -fLo /tmp/luals.tar.gz https://github.com/LuaLS/lua-language-server/releases/download/3.19.2/lua-language-server-3.19.2-linux-x64.tar.gz && tar -xzf /tmp/luals.tar.gz -C ~/.local/share && ln -sf ~/.local/share/lua-language-server/bin/lua-language-server ~/.local/bin/lua-language-server` |
| PHP | `intelephense` | `npm i -g intelephense` |
| Ruby | `solargraph` | `gem install solargraph` (after `sudo dnf install ruby`) |
| Elixir | `elixir-ls` | download `elixir-ls.zip` from https://github.com/elixir-lsp/elixir-ls/releases, unzip it under `~/.local/share/elixir-ls`, and link its `language_server.sh` as `~/.local/bin/elixir-ls` (not verified here) |
| PowerShell | none by default | - |

Python, Lua, PHP, Ruby, Elixir and PowerShell are in the table.

- `pyright` is a JavaScript program, so it needs node even when installed from PyPI. The `pyright` and `pyright-langserver` programs are both in the
  npm package. Do not mix interpreters: a `pip --user` install made with one Python does not run under another (see "On this machine").
  If two copies are installed (the pip one and the npm one), the first on the `PATH` runs: `which -a pyright-langserver` lists them in order. A pip copy made for an older Python fails at once with `ModuleNotFoundError: No module named 'pyright'` and the editor says `server failed to start`; remove it (`rm ~/.local/bin/pyright ~/.local/bin/pyright-langserver ~/.local/bin/pyright-python ~/.local/bin/pyright-python-langserver`, or `python3.14 -m pip uninstall pyright` with the Python it was installed for) and the npm one is found.
- `intelephense` has a free tier and asks for a licence key for some features; without one it still answers the requests the editor makes.
- `solargraph` is a Ruby gem and needs Ruby; Fedora's `ruby` package provides both `ruby` and `gem`.

## Web

| Language | Program | Install on Fedora |
|---|---|---|
| JavaScript, TypeScript, TSX | `typescript-language-server` | `npm i -g typescript-language-server typescript` |
| HTML | `vscode-html-language-server` | `npm i -g vscode-langservers-extracted` |
| CSS | `vscode-css-language-server` | `npm i -g vscode-langservers-extracted` |
| SCSS | `some-sass-language-server` | `npm i -g some-sass-language-server` |

All of these are in the table.

- JavaScript, TypeScript and TSX share one program (`typescript-language-server --stdio`). Each language still starts its own copy, so a `.ts` and a
  `.tsx` file open together run two servers.
- `typescript-language-server` needs the `typescript` package next to it; install both.
- `vscode-langservers-extracted` carries the HTML and CSS servers in one package, and also `vscode-json-language-server`,
  `vscode-eslint-language-server` and `vscode-markdown-language-server`. Only the HTML and CSS ones are used by the table; the JSON one can be
  switched on by hand (see "Pointing the editor at another program").

## Config and markup

| Language | Program | Install on Fedora |
|---|---|---|
| YAML | `yaml-language-server` | `npm i -g yaml-language-server` |
| TOML | `taplo` | `npm i -g @taplo/cli` |
| XML | `lemminx` | `mkdir -p ~/.local/share/lemminx ~/.local/bin && curl -fLo ~/.local/share/lemminx/lemminx.jar https://download.eclipse.org/lemminx/releases/0.31.2/org.eclipse.lemminx-0.31.2.jar && printf '#!/bin/sh\nexec java -jar "$HOME/.local/share/lemminx/lemminx.jar" "$@"\n' > ~/.local/bin/lemminx && chmod +x ~/.local/bin/lemminx` |
| Markdown | `marksman` | `mkdir -p ~/.local/bin && curl -fLo ~/.local/bin/marksman https://github.com/artempyanykh/marksman/releases/download/2026-02-08/marksman-linux-x64 && chmod +x ~/.local/bin/marksman` |
| JSON | none by default | - |
| Dockerfile | `docker-langserver` | `npm i -g dockerfile-language-server-nodejs` |
| SQL | none | - |
| Makefile | none | - |

YAML, TOML, XML, Markdown, Dockerfile, JSON, SQL and Makefile are in the table.

- YAML's table command is `yaml-language-server --stdio`; the npm package is `yaml-language-server`.
- TOML's table command is `taplo lsp stdio`; the npm package `@taplo/cli` puts `taplo` on the `PATH`.
- Markdown's table command is `marksman server`. `marksman` is a single static binary, not an archive: download it and make it executable.
- XML's server is a Java jar; the one-line command above writes a small `lemminx` wrapper around it. `lemminx` is a Java program, so it needs a Java
  runtime (OpenJDK 25 is installed here). There is no Fedora package and no GitHub release asset for it today; get the jar from the Eclipse download
  area, at a versioned URL such as the 0.31.2 one above.
- Dockerfile's program is `docker-langserver`, from the npm package `dockerfile-language-server-nodejs`.
- JSON and SQL have a row in the table with no server; SQL highlights only, because dialects differ. Makefile has a row too and no server. JSON can be given a server with `LCOD_LSP_JSON="vscode-json-language-server --stdio"` after installing
  `vscode-langservers-extracted`.
- The `lemminx` and `marksman` commands above were checked as URLs and package names, not run to completion.

## Shell

| Language | Program | Install on Fedora |
|---|---|---|
| Shell (`.sh`, `.bash`, `.zsh`, the shell dotfiles) | `bash-language-server` | `npm i -g bash-language-server` (or `sudo dnf install nodejs-bash-language-server`) |

Shell is in the table; the table command is `bash-language-server start`.

## The debugger and git

| Use | Program | Install on Fedora |
|---|---|---|
| Debugging (`F5`, `F9`) | `lldb-dap` | `sudo dnf install lldb` |
| Version control (branch, change marks) | `git` | `sudo dnf install git` |

- `lldb-dap` ships in the `lldb` package. The editor runs `lldb-dap` from the project root; `LCOD_DAP` replaces the command line and `LCOD_NO_DAP`
  turns debugging off (`docs/USER_GUIDE.md`, section 9).
- `git` is needed for the branch in the status bar and the change marks; without it that part of the editor is simply off. Fedora's package is
  `git-core` for the command itself, pulled in by `git`.

## Debugging Python

The adapter is `debugpy`, run as `python3 -m debugpy.adapter` (`python` on Windows), so it must be installed for that Python: `python3 -m pip install debugpy`, inside the project's virtual environment if it has one (then start lcod from the activated environment). No launch file is needed to run the current file: `Alt+K d s` offers **Start debugging with the language's default**, and `.launch_default = .builtin` in the settings makes `F5` do that. A configuration for something else:

```zig
.{ .configurations = .{
    .{ .language = "python", .program = "${workspaceFolder}/app/main.py", .args = .{ "--verbose" } },
} }
```

`zig build test-dap` covers it (breakpoint, step, output, a child process); it skips when `debugpy` is not there. Tried with `debugpy` 1.8.23.

## Debugging C#

There is no Fedora package: install `netcoredbg`.

```
mkdir -p ~/.local/share ~/.local/bin && curl -fLo /tmp/netcoredbg.tar.gz https://github.com/Samsung/netcoredbg/releases/latest/download/netcoredbg-linux-amd64.tar.gz && tar -xzf /tmp/netcoredbg.tar.gz -C ~/.local/share && ln -sf ~/.local/share/netcoredbg/netcoredbg ~/.local/bin/netcoredbg
```

```
.{ .configurations = .{ .{
    .name = "App",
    .language = "c_sharp",
    .program = "${workspaceFolder}/App/bin/Debug/net10.0/App.dll",
} } }
```

With no `launch.zon`, `F5` offers a built-in default that reads the `.csproj` nearest above the current file (`docs/USER_GUIDE.md`, section 9), so a
file is needed only for arguments or another program.

- Run `dotnet build` first: the editor does not build before it starts the program. Without the built `.dll` the session only says `exited with code 1`.
- Do not point `LCOD_DAP` at it: that replaces the adapter of every language.
- Lines typed into the running program (`.input`) need `lldb-dap`, so they do not work here.
- Tried with `netcoredbg` 3.2.0 on .NET 10: breakpoints in the program and in a referenced library, stepping, variables, watches, program output and a
  stop on an unhandled exception worked. A property of a string (`"abc".Length`) could not be evaluated.

## Pointing the editor at another program

Every language in the table has a variable `LCOD_LSP_<NAME>`, where `<NAME>` is the language's name in capitals. It replaces the program of that
language for the session. It is a command line, split at spaces, tabs and line breaks (a value with no words keeps the default), so the program
and its arguments go in one string:

```
LCOD_LSP_PYTHON="pyright-langserver --stdio" lcod file.py
LCOD_LSP_JSON="vscode-json-language-server --stdio" lcod file.json
```

`LCOD_NO_LSP` (any value) keeps every server off. `lcod --help` lists the variables. The names are `ZIG`, `C`, `JSON`, `MARKDOWN`, `PYTHON`, `C_SHARP`, `SQL`, `JAVASCRIPT`, `TYPESCRIPT`, `TSX`, `HTML`, `CSS`, `YAML`, `TOML`, `BASH`,
`RUST`, `GO`, `CPP`, `JAVA`, `KOTLIN`, `DOCKERFILE`, `MAKE`, `XML`, `LUA`, `PHP`, `RUBY`, `SWIFT`, `HASKELL`, `OCAML`, `OCAML_INTERFACE`, `ELIXIR`, `PROTO`, `NIX`, `POWERSHELL`, `GLSL` and `SCSS`. The rules are in `docs/USER_GUIDE.md`, section 8.

## Checking that it worked

Open a file of the language. If the program is on the `PATH`, the editor starts it in the project root the first time; if it is not, nothing is said
and the file opens with colours only. A server that dies is not restarted.

To see which programs the editor would run, read the table in `docs/USER_GUIDE.md` (section 8) or the variables in `lcod --help`. To see whether a
program itself is there, `command -v <program>`. `Alt+K l l` lists every language with its server, whether it was found, whether it is running and what it
can do; `Enter` on a row opens its health check. For the server, the check says which copy on `PATH` the editor runs (`runs from {path}`) and, when
other copies of the same name are behind it, `{n} more on PATH behind it (which -a {program})`: a stale copy earlier on `PATH` is how a good one stops
being used. A server that failed to start or stopped also has its first line of standard error in the report (`server said: ...`), which is usually the
reason: the pip `pyright-langserver` above says `ModuleNotFoundError: No module named 'pyright'`. There is no exit status in the report, and on Windows
the standard error is not read yet, so there the report stops at `server failed to start`.

## On this machine

As of 2026-11-22, on Fedora Linux 45 (Java and C# rechecked 2026-12-13: `csharp-ls` 0.28.0 and a `jdtls` snapshot gave diagnostics, hover,
definition and completion on small projects; the `jdtls` tried was a snapshot that is not installed, and `javac` is missing):

Found:

- `zls` 0.17.0 in `~/.zvm/bin`, next to Zig 0.17.1 (both from zvm).
- `rust-analyzer` 1.98.0 in `~/.cargo/bin` (a rustup shim; the rust-analyzer component is installed).
- `csharp-ls` 0.28.0 in `~/.dotnet/tools` (installed with `dotnet tool install -g`).
- `lldb-dap` LLVM 23.1.5 in `/usr/bin` (the `lldb` rpm), and `git` 2.56.1 (the `git-core` rpm).
- `pyright-langserver` in `~/.local/bin`, but it does not run: it was installed for Python 3.14, and the default `python3` is now 3.15.

Missing: `clangd` (C), `marksman` (Markdown), `typescript-language-server` (JavaScript, TypeScript, TSX), `vscode-html-language-server`,
`vscode-css-language-server`, `yaml-language-server`, `taplo`, `bash-language-server`, `gopls`, `jdtls`, `kotlin-language-server`,
`docker-langserver`, `lemminx`, `lua-language-server`, `intelephense`, `solargraph`, `sourcekit-lsp`, `haskell-language-server-wrapper`,
`ocamllsp`, `elixir-ls`, `protols`, `nil` and `some-sass-language-server`.

Installers found: `dnf` 5.4.7, `npm` 11.19.0 (node 24.20.0, nvm), `pip` 26.1.2, `cargo` and `rustup` (1.29.0), `opam` 2.6.1, `dotnet` 10.0.113,
`java` 25.0.4.1, `curl`, `tar`, `unzip`. Missing: `pipx` (`sudo dnf install pipx`), `gem` and `ruby` (`sudo dnf install ruby`), `go`
(`sudo dnf install golang`), `ghcup` and `nix`, `luarocks`, `composer`.
