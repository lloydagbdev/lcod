Fugon @VERSION@ for Windows (@ARCH@)
=====================================

Fugon is a code editor: non-modal, with a leader key for everything that is
not typing, multiple carets, text tools built in, a language-server client and
git awareness. This zip holds two interfaces over the same editor core:

  bin\fugon.exe          the terminal editor (run it in Windows Terminal)
  bin\fugon-desktop.exe  the desktop editor (its own window, OpenGL)

It also holds notes under share\doc\fugon\, the installed version in
share\fugon\VERSION, and the license (LICENSE) and third-party notices
(THIRD_PARTY_NOTICES.md) at the top of the directory.

Requirements
------------

Windows 10 or 11. Nothing else to install: both programs are self-contained
(no Visual C++ runtime). The desktop editor needs an OpenGL driver, which
every graphics driver ships. The terminal editor needs a terminal with
virtual-terminal support (Windows Terminal; the old console host mostly works).
Neither is needed for "fugon --version".

Install
-------

Both ways copy only the files in this directory; neither needs Zig or any
other compiler. From PowerShell, in the unpacked directory:

  powershell -ExecutionPolicy Bypass -File .\install.ps1

  -Prefix DIR     install under DIR (absolute; default
                  %LOCALAPPDATA%\Programs\Fugon, no administrator needed)
  -NoDesktop      leave out the desktop editor and its Start Menu shortcut
  -NoPath         do not add DIR\bin to your user PATH
  -NoShortcut     do not make the Start Menu shortcut

Open a new terminal afterwards so the PATH change shows: "fugon file.txt".

If Windows blocks the scripts because the zip came from the internet, run
"Unblock-File .\install.ps1, .\uninstall.ps1" first (or use the command above,
which skips the policy for that one run).

Uninstall
---------

  powershell -ExecutionPolicy Bypass -File .\uninstall.ps1
  powershell -ExecutionPolicy Bypass -File .\uninstall.ps1 -Prefix DIR

Uninstall removes exactly what the installer wrote (fugon.exe,
fugon-desktop.exe, share\doc\fugon\*, share\fugon\VERSION, the Start Menu
shortcut and the PATH entry) and the directories it made if they are empty.
It does not remove anything else.

Upgrading is the same as installing: unpack the newer zip and run install.ps1
with the same -Prefix. Close running editors first: Windows locks a running
.exe.
