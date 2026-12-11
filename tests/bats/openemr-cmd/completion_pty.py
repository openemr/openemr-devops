"""Exercise actual Tab keys; the shell function intercepts every business command."""

import fcntl
import json
import os
import pty
import re
import select
import shlex
import struct
import subprocess
import sys
import tempfile
import termios
import time
from pathlib import Path


class Terminal:
    def __init__(self, script, completion, root, custom_tab=False, vi=False, prompt_hook=None):
        self.master, slave = pty.openpty()
        self.resize(100)
        self.buffer = b""
        self.transcript = []
        env = dict(os.environ, TERM="xterm", INPUTRC="/dev/null")
        self.process = subprocess.Popen(
            ["bash", "--noprofile", "--norc", "-i"],
            stdin=slave, stdout=slave, stderr=slave, env=env,
        )
        os.close(slave)
        setup = (
            "PS1='\\[\\e[32m\\]completion>\\[\\e[0m\\] '; "
            f"export PATH={shlex.quote(str(root))}:"
            f"{shlex.quote(str(Path(script).parent))}:\"$PATH\"; "
            f"export OPENEMR_ROOT={shlex.quote(str(root))}; "
            f"cd {shlex.quote(str(root))}; "
            f"set -o {'vi' if vi else 'emacs'}; "
        )
        if custom_tab:
            setup += "bind '\"\\C-i\": menu-complete'; "
        if prompt_hook == "scalar":
            setup += "PROMPT_COMMAND='printf ORIGINAL-HOOK\\\\n'; "
        elif prompt_hook == "array":
            setup += "PROMPT_COMMAND=('printf ORIGINAL-HOOK\\\\n'); "
        setup += (
            f"source {shlex.quote(completion)}; "
            "openemr-cmd() { if [[ ${1:-} == --completion-data ]]; then "
            "command openemr-cmd \"$@\"; else printf 'EXEC'; "
            "printf '|%s' \"$@\"; printf '\\n'; fi; }; "
            "_capture_line() { printf '\\nSTATE<%s>|%s\\n' \"$READLINE_LINE\" \"$READLINE_POINT\"; }; "
            "bind -x '\"\\e[98~\": _capture_line'; "
            "printf '\\nREADY\\n'\n"
        )
        os.write(self.master, setup.encode())
        self.read_until(rb"\r?\nREADY\r?\n")

    def resize(self, columns):
        fcntl.ioctl(self.master, termios.TIOCSWINSZ, struct.pack("HHHH", 24, columns, 0, 0))

    def read_until(self, pattern):
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            match = re.search(pattern, self.buffer)
            if match:
                output = self.buffer[:match.end()]
                self.buffer = self.buffer[match.end():]
                self.transcript.append(output.decode(errors="replace"))
                return output, match
            if select.select([self.master], [], [], 0.1)[0]:
                self.buffer += os.read(self.master, 65536)
        raise AssertionError(f"terminal timed out: {self.buffer!r}")

    def keys(self, data):
        os.write(self.master, data + b"\x1b[98~")
        output, match = self.read_until(rb"\r?\nSTATE<([^\r\n]*)>\|(\d+)\r?\n")
        text = re.sub(rb"\x1b\[[0-?]*[ -/]*[@-~]", b"", output).decode()
        return text, match.group(1).decode(), int(match.group(2))

    def line(self, text):
        return self.keys(b"\x01\x0b" + text.encode())

    def close(self):
        self.process.terminate()
        try:
            self.process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            self.process.kill()
            self.process.wait()
        os.close(self.master)


def rows(output, prefix):
    return [line for line in output.splitlines() if line.startswith(prefix)]


def exercise(terminal):
    output, line, point = terminal.line("openemr-cmd d\t")
    assert line == "openemr-cmd d" and point == len(line), (output, line, point)
    assert "To reset OpenEMR only" not in output
    output, line, point = terminal.keys(b"\t")
    assert re.search(r"(?m)^dev-reset +To reset OpenEMR only\r?$", output), output
    assert "completion> openemr-cmd d\r\n" in output, output
    assert all(len(row) < 100 for row in rows(output, "dev-")), output
    assert line == "openemr-cmd d" and point == len(line)
    # Native completion lists the matches again on every repeated Tab.
    for _ in range(3):
        output, line, point = terminal.keys(b"\t")
        assert "completion> openemr-cmd d\r\n" in output, output
        assert re.search(r"(?m)^dev-reset +To reset OpenEMR only\r?$", output), output
        assert line == "openemr-cmd d" and point == len(line)
    terminal.keys(b"l")
    output, line, _ = terminal.keys(b"\r")
    assert "EXEC|dl\r\n" in output and line == "", output

    terminal.line("openemr-cmd d\t")
    output, _, _ = terminal.keys(b"\t")
    assert re.search(r"(?m)^dev-reset +To reset OpenEMR only\r?$", output), output
    terminal.keys(b"ev-reset")
    output, line, _ = terminal.keys(b"\r")
    assert "EXEC|dev-reset\r\n" in output and line == "", output

    _, line, _ = terminal.line("openemr-cmd unit-t\t")
    assert line == "openemr-cmd unit-test ", line
    _, line, _ = terminal.line("openemr-cmd phpst\t")
    assert line == "openemr-cmd phpstan", line
    output, _, _ = terminal.keys(b"\t")
    assert len(rows(output, "phpstan")) == 3, output
    output, _, _ = terminal.keys(b"\t")
    assert len(rows(output, "phpstan")) == 3, output

    terminal.line("openemr-cmd wt st\t")
    output, _, _ = terminal.keys(b"\t")
    assert re.search(r"(?m)^start +Start stopped containers", output), output
    assert re.search(r"(?m)^stop +Stop running containers", output), output
    terminal.line("openemr-cmd wt add feature/new --env easy-\t")
    output, _, _ = terminal.keys(b"\t")
    assert rows(output, "easy-") == ["easy-light", "easy-redis"], output
    terminal.line("openemr-cmd wt up feature/\t")
    output, _, _ = terminal.keys(b"\t")
    assert rows(output, "feature/") == ["feature/alpha", "feature/beta"], output
    terminal.line("openemr-cmd wt exec feature/alpha phpst\t")
    output, _, _ = terminal.keys(b"\t")
    assert len(rows(output, "phpstan")) == 3, output

    suffix = " --keep-this"
    terminal.line("openemr-cmd phpst" + suffix)
    terminal.keys(b"\x02" * len(suffix) + b"\t")
    output, line, point = terminal.keys(b"\t")
    assert line == "openemr-cmd phpstan" + suffix and point == len("openemr-cmd phpstan"), (output, line, point)
    terminal.keys(b"-generate")
    output, _, _ = terminal.keys(b"\r")
    assert "EXEC|phpstan-generate|--keep-this\r\n" in output, output

    terminal.line("openemr-cmd put-capsule backup\t")
    output, line, _ = terminal.keys(b"\t")
    assert sorted(rows(output, "backup")) == [r"backup\ one.tgz", r"backup\ two.tgz"], output
    assert line == "openemr-cmd put-capsule backup\\ ", line
    terminal.keys(b"one.tgz")
    output, _, _ = terminal.keys(b"\r")
    assert "EXEC|put-capsule|backup one.tgz\r\n" in output, output
    for quote in ('"', "'"):
        terminal.line("openemr-cmd pc " + quote + "backup\t")
        output, _, _ = terminal.keys(b"\t")
        assert sorted(rows(output, "backup")) == [r"backup\ one.tgz", r"backup\ two.tgz"], output
        terminal.keys(b"one.tgz")
        output, _, _ = terminal.keys(b"\r")
        assert "EXEC|pc|backup one.tgz\r\n" in output, output
    _, line, _ = terminal.line("openemr-cmd pc unique\t")
    assert line == "openemr-cmd pc unique\\ practice.tgz ", line
    terminal.line("openemr-cmd pc literal\t")
    output, _, _ = terminal.keys(b"\r")
    assert "EXEC|pc|literal$(touch EXPANDED).tgz\r\n" in output, output

    terminal.line("complete -W 'alpha alpine' other-tool\r")
    terminal.line("other-tool a\t")
    output, line, _ = terminal.keys(b"\t")
    assert "alpha" in output and "alpine" in output and line == "other-tool alp", output
    output, line, _ = terminal.keys(b"\t")
    assert "alpha" in output and "alpine" in output and line == "other-tool alp", output

    terminal.line("PS1='header\\n\\[\\e[32m\\]wrapped>\\[\\e[0m\\] '\r")
    terminal.resize(40)
    terminal.line("COLUMNS=40\r")
    command = "openemr-cmd wt exec feature/" + "long-" * 8 + "branch phpst\t"
    terminal.line(command)
    output, line, point = terminal.keys(b"\t")
    matches = rows(output, "phpstan")
    assert len(matches) == 3 and all(len(row) < 40 for row in matches), output
    assert line == command[:-6] + "phpstan" and point == len(line), (line, command)
    output, line, _ = terminal.keys(b"-generate\r")
    assert "|phpstan-generate\r\n" in output and line == "", output


def main():
    script, completion = map(os.path.abspath, sys.argv[1:])
    with tempfile.TemporaryDirectory(prefix="openemr-completion-pty-") as directory:
        root = Path(directory)
        (root / ".worktrees.json").write_text(json.dumps({"feature/alpha": {}, "feature/beta": {}}))
        for name in ("backup one.tgz", "backup two.tgz", "unique practice.tgz", "literal$(touch EXPANDED).tgz"):
            (root / name).touch()
        terminal = Terminal(script, completion, root)
        try:
            output, _, _ = terminal.line(f"source {shlex.quote(completion)}; declare -p PROMPT_COMMAND\r")
            assert output.count("_openemr_cmd_prompt_reset") == 1, output
            exercise(terminal)
            assert not (root / "EXPANDED").exists()
        finally:
            terminal.close()
        terminal = Terminal(script, completion, root, custom_tab=True)
        try:
            output, _, _ = terminal.line("bind -q menu-complete\r")
            assert '"\\C-i"' in output, output
        finally:
            terminal.close()
        terminal = Terminal(script, completion, root, vi=True)
        try:
            output, _, _ = terminal.keys(b"bind -q complete\r")
            assert '"\\C-i"' in output, output
        finally:
            terminal.close()
        for prompt_hook in ("scalar", "array"):
            terminal = Terminal(script, completion, root, prompt_hook=prompt_hook)
            try:
                output, _, _ = terminal.line("declare -p PROMPT_COMMAND\r")
                assert "ORIGINAL-HOOK" in output and "_openemr_cmd_prompt_reset" in output, output
                if prompt_hook == "array":
                    assert "declare -a PROMPT_COMMAND" in output, output
                terminal.line("openemr-cmd d\t")
                output, _, _ = terminal.keys(b"\t")
                assert "To reset OpenEMR only" in output, output
            finally:
                terminal.close()
    print("PASS: descriptions, quoting, cursor, prompts, native bindings")


if __name__ == "__main__":
    main()
