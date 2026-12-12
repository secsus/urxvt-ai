#!/usr/bin/env python3
"""Run with python3 t/x11-smoke.py. Use --docker for XQuartz without /tmp/.X11-unix."""
import ctypes
import json
import os
import re
import secrets
import subprocess as sp
import sys
import time
from contextlib import ExitStack
from pathlib import Path
from tempfile import TemporaryDirectory


def wait_for(check, description, timeout=5):
    deadline = time.monotonic() + timeout
    while not check():
        if time.monotonic() >= deadline:
            raise SystemExit("Timed out waiting for " + description)
        time.sleep(0.1)


def start_display(cleanup):
    cookie = secrets.token_hex(16)
    auth = Path(".server-auth").absolute()
    auth.touch(mode=0o600)
    docker = sys.argv[1:] == ["--docker"]
    server = None
    display = ":99"
    if not docker:
        if sys.platform == "darwin" and not Path("/tmp/.X11-unix").is_dir():
            raise SystemExit("No local X11 socket directory. Run with --docker instead.")
        # XQuartz also uses low display numbers. Avoid both it and parallel tests.
        available = [n for n in range(400, 901) if not Path(f"/tmp/.X{n}-lock").exists()
                     and not Path(f"/tmp/.X11-unix/X{n}").exists()]
        if not available:
            raise SystemExit("No free test display between :400 and :900")
        display = f":{secrets.choice(available)}"
    sp.check_call(["xauth", "-f", auth, "add", display, ".", cookie])
    if docker:
        # Only Xvfb runs in Docker. Test the host's urxvt over authenticated loopback.
        container = sp.check_output([
            "docker", "run", "--rm", "-d", "-p", "127.0.0.1::6099",
            "-v", f"{auth}:/auth:ro", "debian:bookworm-slim", "sh", "-ec",
            "apt-get update -qq && apt-get install -y -qq --no-install-recommends xvfb xfonts-base; "
            "exec Xvfb :99 -noreset -listen tcp -auth /auth -screen 0 640x480x24",
        ], text=True).strip()
        cleanup.callback(sp.call, ["docker", "rm", "-f", container], stdout=sp.DEVNULL)
        addr = sp.check_output(["docker", "port", container, "6099/tcp"], text=True)
        display = f"127.0.0.1:{int(addr.split(':')[-1]) - 6000}"
    else:
        server = cleanup.enter_context(sp.Popen([
            "Xvfb", display, "-noreset", "-nolisten", "tcp",
            "-auth", str(auth), "-screen", "0", "640x480x24",
        ]))
        cleanup.callback(server.terminate)
    os.environ["DISPLAY"] = display
    Path(".Xauthority").touch(mode=0o600)
    sp.check_call(["xauth", "add", display, ".", cookie])

    def ready():
        if server and server.poll() is not None:
            raise SystemExit(f"Xvfb {display} exited with status {server.returncode}")
        return sp.call(["xdpyinfo"], stdout=sp.DEVNULL, stderr=sp.DEVNULL) == 0

    wait_for(ready, f"Xvfb {display}", timeout=120 if docker else 10)


def events(path):
    # During recording the last JSON record can still be in flight.
    return [json.loads(line) for line in path.read_bytes().split(b"\n")[:-1]]


def test_shell(send, blank):
    root = Path(".local/state/urxvt-ai/sessions")
    first, = root.glob("????-??-??/*/events.jsonl")

    def ask(task):
        return send("F12", *task, "Return")

    def control(command):
        ask("ai:" + command)
        send("Escape")

    send(*"slow", "Return")
    assert send("Escape") == blank, "Busy worker blocked the UI"
    proposal = ask("test")
    assert proposal != blank and not Path("result").exists(), "Unconfirmed command ran"
    assert send("Escape") == blank, "Review was not dismissed"
    ask("test")
    send("Return")
    wait_for(Path("result").exists, "confirmed command in zsh")
    assert Path("result").read_text() == "ok"
    wait_for(lambda: any(e["type"] == "terminal.exit" and e["exit"] == 7
                        for e in events(first)), "recorded exit code 7")
    ask("ai:retry")
    send("Return")
    wait_for(Path("retried").exists, "retry in zsh")
    ask("interactive")
    send("Return")
    hidden = secrets.token_hex(8)
    send(*hidden, "Return")
    wait_for(Path("answer").exists, "interactive zsh read")
    assert Path("answer").read_text() == hidden, "Hidden input did not reach zsh"

    # The extra Enter grants access. The next task then needs no review.
    ask("ai:access full")
    assert not any(e["type"] == "access.changed" and e["mode"] == "full" for e in events(first))
    send("Return")
    ask("automatic")
    wait_for(Path("automatic").exists, "full-access command without manual confirmation")
    control("access confirm")
    ask("review")
    assert not Path("reviewed").exists(), "Access was not revoked"
    send("Return")
    wait_for(Path("reviewed").exists, "manual review after revoking full access")

    # Neither marker appears in echoed keystrokes. Exceed the model context's
    # tail buffer and leave an unterminated line at the end of the output.
    Path("fixture").write_text("begin-marker\n" + "data\n" * 900 + "tail-marker")
    send(*"cat fixture", "Return")
    control("session dev-plugin terminal")
    second, = root.glob("????-??-??/*-dev-plugin-*/events.jsonl")
    records = events(first)
    assert records[-1]["type"] == "session.end", "Previous recording did not close"
    request = next(e for e in records if e["type"] == "ai.request" and e["prompt"] == "automatic")
    response = next(e for e in records if e["type"] == "ai.response" and e["turn"] == request["turn"])
    assert "automatic" in response["command"] and request["seq"] < response["seq"]
    assert request["body"]["messages"] and response["body"]["content"], "Missing API exchange"
    submitted = [(e["actor"], e["command"]) for e in records if e["type"] == "terminal.command"]
    assert ("human", "cat fixture") in submitted and ("ai", response["command"]) in submitted
    transcript = "".join(e["text"] for e in records if e["type"] == "terminal.output")
    assert "begin-marker" in transcript and "tail-marker" in transcript, "Truncated transcript"
    assert hidden not in first.read_text() and "test-key" not in first.read_text(), "Secret in log"

    ask("terminalonly")
    send("Return")
    wait_for(Path("terminalonly").exists, "AI command in terminal-only recording")
    send(*"echo recorded", "Return")
    control("log off")
    records = events(second)
    assert records[-1]["type"] == "session.end", "Log off did not close recording"
    assert not any(e["type"].startswith("ai.") for e in records), "AI events in terminal-only log"
    assert {e["actor"] for e in records if e["type"] == "terminal.command"} == {"human", "ai"}
    before = {p: p.read_bytes() for p in (first, second)}
    send(*"touch afterlog", "Return")
    wait_for(Path("afterlog").exists, "terminal input with logging off")
    assert before == {p: p.read_bytes() for p in root.glob("*/*/events.jsonl")}, "Log changed after off"
    print("PASS: review, retry, hidden input, full access, session rotation and terminal logs (mock HTTP)")


def test_keys(cleanup, shell=False):
    sp.run(["xrdb", "-nocpp", "-load", "-"], check=True,
           input=b"URxvt.perl-ext-common: default,ai-assistant\nURxvt.keysym.F12: ai-assistant:activate\n")
    command = ["zsh", "-di"] if shell else ["/bin/sh", "-c", "stty raw -echo && exec cat >pty"]
    term = cleanup.enter_context(sp.Popen([
        "urxvt", "-title", "AI-test", "-geometry", "60x14", "-fn", "fixed", "+sb", "+bc",
        "-e", *command,
    ]))
    cleanup.callback(term.terminate)
    wait_for(Path("ready" if shell else "pty").exists, "urxvt")
    tree = sp.check_output(["xwininfo", "-root", "-tree"])
    # The recording indicator replaces the startup title.
    window = int(re.search(rb'(0x[0-9a-f]+) .*: \("urxvt" "URxvt"\)', tree, re.I)[1], 16)

    # XTEST sends real key events without requiring xdotool or synthetic-event mode.
    x11 = ctypes.CDLL("/opt/X11/lib/libX11.dylib" if sys.platform == "darwin" else "libX11.so.6")
    xtst = ctypes.CDLL("/opt/X11/lib/libXtst.dylib" if sys.platform == "darwin" else "libXtst.so.6")
    x11.XOpenDisplay.restype = ctypes.c_void_p
    dpy = ctypes.c_void_p(x11.XOpenDisplay(None))
    if not dpy:
        raise SystemExit("Cannot connect to test Xvfb")
    cleanup.callback(x11.XCloseDisplay, dpy)
    x11.XSetInputFocus(dpy, window, 2, 0)

    def send(*keys):
        shift = x11.XKeysymToKeycode(dpy, x11.XStringToKeysym(b"Shift_L"))
        for key in keys:
            sym = ord(key) if len(key) == 1 else x11.XStringToKeysym(key.encode())
            code = x11.XKeysymToKeycode(dpy, sym)
            if key == ":":
                xtst.XTestFakeKeyEvent(dpy, shift, True, 0)
            xtst.XTestFakeKeyEvent(dpy, code, True, 0)
            xtst.XTestFakeKeyEvent(dpy, code, False, 0)
            if key == ":":
                xtst.XTestFakeKeyEvent(dpy, shift, False, 0)
        x11.XSync(dpy, False)
        time.sleep(0.2)
        return sp.check_output(["xwd", "-silent", "-id", str(window)])

    blank = send()
    prompt = send("F12")
    assert prompt != blank, "F12 did not change the terminal image"
    if shell:
        return test_shell(send, blank)
    assert send("Escape") == blank, "Escape did not restore the terminal"
    assert send("F11") == prompt, "Configured keybind did not reopen the prompt"
    typed = send(*"ai:system-info")
    assert typed != prompt, "Prompt did not show typed text"
    assert send("Return") not in (blank, prompt, typed), "Missing system-info result"
    assert send("Escape") == blank, "Escape did not close system info"
    settings = send("F12", *"ai:settings", "Return")
    assert settings not in (blank, prompt) and send("Escape") == blank
    assert send("F12", "Tab") == settings, "Tab and ai:settings should open the same menu"
    assert send("Down") != settings and send("Escape") == blank, "Settings navigation did not work"
    send("x")
    assert Path("pty").read_bytes() == b"x", "AI input leaked or normal typing failed"
    print("PASS: F12, Escape, configured keybind, ai:system-info, settings, normal terminal input")


if __name__ == "__main__":
    plugin = Path(__file__).resolve().parents[1] / "ai-assistant"
    with TemporaryDirectory() as home, ExitStack() as stack:
        os.chdir(home)
        path = os.environ["PATH"] + ":/opt/X11/bin"
        os.environ.clear()
        os.environ.update(HOME=home, SHELL="/bin/sh", PATH=path, LANG="C")
        Path(".urxvt/ext").mkdir(parents=True)
        Path(".urxvt/ext/ai-assistant").symlink_to(plugin)
        Path(".urxvt/ext/lib").symlink_to(plugin.parent / "lib", target_is_directory=True)
        Path(".config/urxvt-ai").mkdir(parents=True)
        Path(".config/urxvt-ai/config.json").write_text(
            '{"api":{"api_key_command":"/usr/bin/false","base_url":"http://127.0.0.1:1"},'
            '"ui":{"keybind":"F11"}}')
        start_display(stack)
        with ExitStack() as terminal:
            test_keys(terminal)
        # Override only the network transport in this temporary extension.
        ext = Path(".urxvt/ext/ai-assistant")
        ext.unlink()
        ext.write_text(plugin.read_text() + r"""
no warnings 'redefine';
sub http_post {
    my ($self, $key, $request) = @_;
    require HTTP::Response;
    my $text = $request->{messages}[0]{content};
    sleep 5 if $text =~ /slow/;
    my $command = $text =~ /exit 7/ && $text =~ /Correct the last/
        ? 'printf ok > retried' : 'printf ok > result && (exit 7)';
    $command = q{read -s 'value?value: ' && printf '%s' "$value" > answer}
        if $text =~ /Task: interactive/;
    $command = 'printf ok > automatic' if $text =~ /Task: automatic/;
    $command = 'printf ok > reviewed' if $text =~ /Task: review/;
    $command = 'printf ok > terminalonly' if $text =~ /Task: terminalonly/;
    return HTTP::Response->new(200, 'OK', [], encode_json({
        stop_reason => 'end_turn', content => [{type => 'text', text => $command}]
    }));
}
""")
        Path(".config/urxvt-ai/config.json").write_text(
            '{"api":{"api_key":"test-key","base_url":"http://127.0.0.1:1"},"behavior":{"auto_execute":true},'
            '"logging":{"ai":true,"terminal":true}}')
        Path(".zshrc").write_text('source "$SHELL_HOOK"\n: >ready\n')
        os.environ["SHELL_HOOK"] = str(plugin.parent / "shell.zsh")
        test_keys(stack, shell=True)
