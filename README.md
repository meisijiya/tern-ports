# tern-ports

A [Tern](https://tern.build) plugin that shows every listening TCP port on your
machine and marks the ones an omp process started.

![The Ports block on the `not omp` filter](docs/ports.png)

<!-- The screenshot is the `非 omp` filter, so every row is `系统`; the omp
     rows only appear under `全部` or `omp`. -->

```text
端口   PID   进程              地址          项目 / CWD                启动时间                  来源
80     5748  httpd.exe         0.0.0.0       -（需要管理员权限）     2026-10-17T07:00:00Z      系统
912    6524  vmware-authd.exe  0.0.0.0       -（需要管理员权限）     2026-10-17T07:00:00Z      系统
52800  45748 bsk.exe           127.0.0.1     C:\Users\you\blog         2026-10-17T07:00:00Z      omp
```

## Install

```sh
tern plugin install https://github.com/meisijiya/tern-ports
```

`tern plugin install` copies the package into Tern's plugins directory
(`tern plugin dir`, `%APPDATA%\Tern\plugins` on Windows) and reloads. The
plugin then loads in **every** window, whatever directory that window was
opened in — Tern loads its plugins directory globally, not per project.

Confirm it took:

```sh
tern plugin list      # must end with "ready"
```

To remove it:

```sh
tern plugin remove tern-ports
```

## Working on it

The repository is the source; Tern's plugins directory holds an **installed
copy**. They are two separate trees, and the copy is what actually runs. So a
change needs two steps:

```sh
# 1. edit the repository, then commit
git add -A && git commit -m "fix: ..."

# 2. push the change into Tern's plugins directory
tern plugin install "D:/path/to/tern-ports" --force
```

`--force` replaces an installed copy. Without it the command refuses to touch
one that is already there.

The repository keeps only sources; the shell probe's output is written to a
temporary file at runtime and never lands here.

**Do not develop this with `tern plugin link`.** Linking runs the directory in
place instead of copying it, which makes it ambiguous which tree a running
window is using, and it records an absolute path that breaks the moment the
directory moves or the machine changes. Edit the repository, install the copy.

Then open **New Ports block** from the palette, or **New Ports (omp-launched
only) block** for the filtered view. The status line shows the count of
omp-launched services once a scan has run, and turns into an error segment when
the last one failed, so a broken probe never looks like "nothing is listening".

> `window_start` runs once per plugin per window, so a plugin installed while a
> window is already open needs **Tern itself restarted** — a new tab is not
> enough. `tern plugin reload` re-reads the manifest and the host half but does
> not re-run `window_start`, which is where the palette commands and the status
> segment register.

## Controls

The dock stays visible at the bottom of the block:

- **全部 / omp / 非 omp** segmented filter.
- **刷新** rescans now (the probe takes 1–2 s; it is not instant).
- **自动刷新** toggles the auto-refresh; the **刷新间隔** selector sets its
  interval (default 5 minutes, stored globally; other open blocks adopt it on
  their next render or auto-refresh tick).
- **管理员扫描** (Windows only) asks Windows UAC for an elevated read-only
  probe, so working directories of other users' processes become readable.
  The plugin never sees or stores credentials and does not keep the elevated
  result across reloads; the button clicks again if needed.

Click any column header to sort ascending or descending. Click a row for a
detail overlay with the full command line, working directory, parent chain,
start time and omp PID; close it with the 关闭 button or Esc. The filter, auto
flag, interval and sort order survive closing the block.

## Why the omp column exists

An agent that starts a dev server leaves a process tree behind, and finding it
means walking `ParentProcessId` from each listening socket's owner up to the
first `omp` process. A service started through a shell keeps that chain:

```text
bsk.exe < bash.exe < bash.exe < omp.exe
```

Two caveats the plugin does not paper over:

- **omp's own ports are not services.** omp listens on internal IPC sockets.
  Those rows are marked `omp internal` and hidden by the omp filter rather than
  deleted, so the count stays honest.
- **A lost chain is unattributed, not "not omp".** A process reparented by a
  double spawn, or one whose parent already exited, reports `omp = false`
  because nothing was actually found. The `not omp` filter means "no omp
  ancestor found", not "not launched by omp".

## Columns

The seven columns are ordered by importance from left to right: `Port`, `PID`,
`Process`, `Address`, `Project / CWD`, `Started`, `Source`; every one sorts on
click. When the pane narrows, columns hide from the right first: `Source`, then
`Started`, then `Project / CWD`, then `Address`, then `Process`, then `PID`.
The detail overlay always shows every field.

`-（需要管理员权限）` in `Project / CWD` means the working directory could not
be read: that needs `PROCESS_VM_READ`, so unelevated it works only for processes
you own. Click **管理员扫描** (Windows) to fill it in. A path marked
`（安装目录，推测）` is the executable's folder, not the real CWD. Some
protected system processes (for example `System`, `lsass.exe`) still refuse the
read even elevated; after an elevated attempt their cell shows `（无法读取）`.

## How the scan works

`host.luau` runs one platform probe and parses its JSON.

**Windows** (`scripts/ports.ps1`) takes `netstat -ano` for the sockets and one
`Get-CimInstance Win32_Process` snapshot for the process table, which also
feeds the parent walk. Reading a process's real working directory means walking
its PEB through `NtQueryInformationProcess`, because `Get-Process.Path` returns
the *image* directory and reporting an install path as a project's directory
would be a lie. `scripts/ports-elevated.ps1` re-launches that same read-only
probe through UAC and writes its JSON to a fresh file with `CreateNew`; it
passes no credentials and changes no system configuration. The probe makes a
best-effort attempt to enable `SeDebugPrivilege` so an elevated scan can read
more service working directories; protected system processes still cannot be
read even then.

**Linux and macOS** (`scripts/ports.sh`) take `ss -H -lntp`, or `lsof` on
macOS, and read process details from `ps -A` snapshots. Note the `-A`: on some
WSL images `ps -p` prints a terminal-size notice instead of the row you asked
for.

Both emit the same shape:

```json
{"port":52800,"addr":"127.0.0.1","family":"ipv4","pid":45748,
 "proc":"bsk.exe","cmd":"bsk.exe daemon start",
 "cwd":"C:/Users/you/blog","cwdSource":"process","started":"2026-10-17T07:00:00Z",
 "chain":["bsk.exe","bash.exe","bash.exe","omp.exe"],"omp":true,"ompPid":48332}
```

The ancestry lives in the probe rather than in the block, so the block never
guesses a process tree it was not told about.

## Development

```sh
# 1. edit host.luau / window.luau / plugin.toml

# 2. install the edited tree into Tern's plugins directory, which also reloads
tern plugin install "D:/path/to/tern-ports" --force

# 3. check it against a throwaway window before touching your own
tern --control 8820
tern ctl --control 8820 --file probe.sc
```

Step 2 is what makes the edit visible: Tern runs the copy in its plugins
directory, so editing the repository alone changes nothing. Reloading is not
enough either — `window_start` does not re-run on reload, so a window opened
before the change still holds the old blocks. Restart it, or test in a
throwaway window.

`tern --control PORT` opens a window you can drive without disturbing the one
you are working in. Each window runs its own `window_start`, so the commands
and the status segment register there independently — a feature that does not
work in a throwaway window does not work.

### Tests

```sh
bash test/build.sh /path/to/luau
```

`luau` is the official CLI from
[luau-lang/luau](https://github.com/luau-lang/luau/releases) (`luau-ubuntu.zip`
contains the Linux build). The script also accepts `$TERNS_LUAU`, or a `luau` on
`PATH`; there is no machine-specific fallback baked in, because a path that
silently stops matching reads as a broken script rather than a missing CLI.

The block logic runs outside Tern against a stub that reproduces the rule that
matters most: a `cx` is valid only during the call that produced it, and every
`await` retires it. A stub that kept `cx` alive would hide exactly the bug the
suite is there to catch. The CLI has no `loadfile`, `io` or `os.getenv`, so
`test/build.sh` splices the stub, `host.luau` and the runner into one script
between two anchors in `test/run_tests.luau`.

## Licence

MIT
