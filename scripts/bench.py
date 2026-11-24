#!/usr/bin/env python3
"""Numbers for the terminal editor, measured on the real binary in a pseudo-terminal.

    zig build -Doptimize=ReleaseSafe --prefix /some/dir        # a build to measure (Debug numbers mean little)
    scripts/bench.py --bin /some/dir/bin/fugon [--big] [--runs 3] [--keys 40] [--json]

For each file (20 KB, 200 KB, 1 MB, 2 MB and 20 MB of Zig-like text, a 10 MB single line, and with --big a 1 GiB file) it starts the editor, and reports:
  start     milliseconds from exec until the first line of the file is on screen
  rss       resident memory (MB) once the file is shown, and the peak of the run
  key       milliseconds from a typed character until the editor starts repainting (median, p95)
  page      the same for PageDown (nan: the editor repainted nothing, as at the end of a short file)
  jump      the same for Ctrl+End (to the end of the file)
  idle      CPU use over 5 seconds with nothing happening (percent of one core)
The repaint's first byte is the end of the measurement, not the last: it is the editor's reaction, not the terminal's. The window editor is not
measured here (it needs a display). The files are made in a temporary directory (TMPDIR, else the system's) and removed at the end.
A key is typed on the file itself (the text changes in memory only; nothing is saved).
"""
import argparse, json, os, pty, select, shutil, signal, statistics, struct, sys, tempfile, termios, fcntl, time

LINE = "    const value = std.mem.indexOfScalar(u8, buffer[offset..], '\\n') orelse return error.NotFound; // {}\n"


def make_text(path, size, first):
    """A file of about `size` bytes of Zig-like lines, the first line unique so the screen can be recognised."""
    with open(path, "w") as f:
        f.write(first + "\n")
        written, n, chunk = len(first) + 1, 0, []
        while written < size:
            line = LINE.format(n)
            chunk.append(line)
            written += len(line)
            n += 1
            if len(chunk) == 4096:
                f.write("".join(chunk))
                chunk = []
        f.write("".join(chunk))


def make_long_line(path, size, first):
    with open(path, "w") as f:
        f.write(first)
        f.write("x" * size)
        f.write("\n")


class Run:
    def __init__(self, binary, path, rows=40, cols=120):
        self.t0 = time.monotonic()
        pid, fd = pty.fork()
        if pid == 0:
            os.environ.update(TERM="xterm-256color", FUGON_NO_SESSION="1", FUGON_NO_LSP="1", FUGON_NO_VCS="1", FUGON_CONFIG="/nonexistent/fugon-bench/settings.zon")
            os.environ.pop("NO_COLOR", None)
            os.execv(binary, [binary, path])
        self.pid, self.fd = pid, fd
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
        self.seen = b""

    def read(self, timeout):
        """Reads what is there within `timeout`; returns the bytes (possibly empty)."""
        r, _, _ = select.select([self.fd], [], [], timeout)
        if not r:
            return b""
        try:
            data = os.read(self.fd, 1 << 16)
        except OSError:
            return b""
        self.seen += data
        return data

    def wait_for(self, needle, limit):
        end = time.monotonic() + limit
        while needle not in self.seen:
            if time.monotonic() > end:
                raise TimeoutError(f"{needle!r} not on screen after {limit}s")
            self.read(0.05)
        return time.monotonic() - self.t0

    def drain(self, quiet=0.15):
        while self.read(quiet):
            pass

    def react(self, keys, limit=1.5):
        """Types `keys` and returns the milliseconds until the first byte of the reply, or None when the editor repaints nothing (a PageDown at the end
        of the file, for example)."""
        self.drain(0.05)
        t = time.monotonic()
        os.write(self.fd, keys)
        end = t + limit
        while time.monotonic() < end:
            if self.read(0.002):
                ms = (time.monotonic() - t) * 1000
                self.drain(0.05)
                return ms
        return None

    def status(self):
        out = {}
        with open(f"/proc/{self.pid}/status") as f:
            for l in f:
                if l.startswith(("VmRSS", "VmHWM")):
                    k, v = l.split(":")
                    out[k] = int(v.split()[0]) / 1024
        return out

    def cpu_ticks(self):
        with open(f"/proc/{self.pid}/stat") as f:
            fields = f.read().rsplit(")", 1)[1].split()
        return int(fields[11]) + int(fields[12])  # utime, stime

    def close(self):
        try:
            os.kill(self.pid, signal.SIGKILL)  # our own child, by pid
            os.waitpid(self.pid, 0)
        except OSError:
            pass
        os.close(self.fd)


def pct(values, p):
    s = sorted(values)
    return s[min(len(s) - 1, int(len(s) * p))]


def summary(values):
    """(median, p95) of the replies that came; NaN when the editor never repainted."""
    v = [x for x in values if x is not None]
    return (statistics.median(v), pct(v, 0.95)) if v else (float("nan"), float("nan"))


def measure(binary, path, marker, keys, idle_s, start_limit):
    r = Run(binary, path)
    res = {}
    try:
        res["start_ms"] = r.wait_for(marker.encode(), start_limit) * 1000
        r.drain(0.3)
        st = r.status()
        res["rss_mb"] = st.get("VmRSS", 0)
        res["key_ms"] = summary([r.react(b"q") for _ in range(keys)])
        res["page_ms"] = summary([r.react(b"\x1b[6~") for _ in range(keys)])  # PageDown
        res["jump_ms"] = summary([r.react(b"\x1b[1;5F") for _ in range(3)])  # Ctrl+End
        r.drain(0.5)
        ticks0, t0 = r.cpu_ticks(), time.monotonic()
        time.sleep(idle_s)
        r.read(0)
        res["idle_pct"] = (r.cpu_ticks() - ticks0) / os.sysconf("SC_CLK_TCK") / (time.monotonic() - t0) * 100
        st = r.status()
        res["rss_after_mb"], res["peak_mb"] = st.get("VmRSS", 0), st.get("VmHWM", 0)
    finally:
        r.close()
    return res


def best(runs):
    """The median of each number over the runs."""
    out = {}
    for k in runs[0]:
        if isinstance(runs[0][k], tuple):
            out[k] = tuple(statistics.median(x[k][i] for x in runs) for i in range(2))
        else:
            out[k] = statistics.median(x[k] for x in runs)
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--bin", default="zig-out/bin/fugon")
    ap.add_argument("--runs", type=int, default=3)
    ap.add_argument("--keys", type=int, default=40)
    ap.add_argument("--idle", type=float, default=5.0)
    ap.add_argument("--big", action="store_true", help="also a 1 GiB file (needs 1 GiB of disk and a few minutes)")
    ap.add_argument("--json", action="store_true")
    a = ap.parse_args()
    binary = os.path.abspath(a.bin)
    if not os.access(binary, os.X_OK):
        sys.exit(f"{binary} is not an executable: build one with `zig build -Doptimize=ReleaseSafe --prefix DIR`")
    tmp = tempfile.mkdtemp(prefix="fugon-bench-")
    # the syntax colouring stops above `syntax.max_bytes` (2 MiB): the 2 MB case is the dearest one with colour, the 20 MB one has none
    cases = [("20 KB", "small.zig", 20_000, False), ("200 KB", "mid1.zig", 200_000, False), ("1 MB", "one.zig", 1_000_000, False),
             ("2 MB", "two.zig", 2_000_000, False), ("20 MB", "mid.zig", 20_000_000, False),
             ("10 MB, one line", "line.txt", 10_000_000, True)]
    if a.big:
        cases.append(("1 GiB", "big.zig", 1 << 30, False))
    results = {}
    try:
        for label, name, size, single in cases:
            marker = "benchmarker" + name.split(".")[0]
            path = os.path.join(tmp, name)
            (make_long_line if single else make_text)(path, size, "// " + marker if not single else marker)
            limit = 600 if size >= 1 << 30 else 120
            rows = []
            for i in range(1 if size >= 1 << 30 else a.runs):
                try:
                    rows.append(measure(binary, path, marker, a.keys, a.idle, limit))
                except TimeoutError as e:
                    rows.append(None)
                    print(f"{label}: {e}", file=sys.stderr)
                    break
            rows = [r for r in rows if r]
            results[label] = best(rows) if rows else None
            if size >= 1 << 28:
                os.unlink(path)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    if a.json:
        print(json.dumps(results, indent=2))
        return
    print(f"fugon bench: {binary}, {a.runs} runs (median), {a.keys} keys, terminal 120x40, {time.strftime('%Y-%m-%d')}\n")
    print("| file | start ms | rss MB | peak MB | key ms (med / p95) | PageDown ms | Ctrl+End ms | idle CPU % |")
    print("|---|---|---|---|---|---|---|---|")
    for label, r in results.items():
        if r is None:
            print(f"| {label} | did not open in time | | | | | | |")
            continue
        print(f"| {label} | {r['start_ms']:.0f} | {r['rss_mb']:.0f} | {r['peak_mb']:.0f} | {r['key_ms'][0]:.1f} / {r['key_ms'][1]:.1f} | "
              f"{r['page_ms'][0]:.1f} / {r['page_ms'][1]:.1f} | {r['jump_ms'][0]:.1f} | {r['idle_pct']:.1f} |")


if __name__ == "__main__":
    main()
