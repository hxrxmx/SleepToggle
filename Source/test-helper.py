#!/usr/bin/env python3
"""Exercise the real watchdog loop with an inert backend. No sudo or pmset."""
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

HELPER = Path(sys.argv[1]).resolve()


def wait_for(predicate, description, timeout=5):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.03)
    raise AssertionError(description)


def read(path):
    try:
        return path.read_text().strip()
    except FileNotFoundError:
        return ""


def send(folder, sequence, value):
    temporary = folder / "next-request"
    temporary.write_text(f"{sequence} {value}\n")
    temporary.chmod(0o600)
    temporary.replace(folder / "request")


def scenario(kind):
    with tempfile.TemporaryDirectory(prefix="sleeptoggle-test-") as temporary:
        folder = Path(temporary)
        folder.chmod(0o700)
        owner = subprocess.Popen(["/bin/sleep", "60"])
        helper = subprocess.Popen([str(HELPER), "--test-session", str(owner.pid), str(os.getuid()), str(folder)])
        try:
            wait_for(lambda: read(folder / "status") == "0 0 0", "helper did not initialize")
            if kind == "symlink":
                fake = folder / "forged"
                fake.write_text("1 1\n")
                fake.chmod(0o600)
                (folder / "request").symlink_to(fake)
                time.sleep(0.5)
                assert read(folder / "test-power") == "0", "symlink request must not be followed"
                (folder / "request").unlink()
            send(folder, 1, 1)
            wait_for(lambda: read(folder / "status") == "1 1 0", "ON did not reach acknowledged state")
            if kind == "invalid":
                send(folder, 2, 2)
                time.sleep(0.5)
                assert read(folder / "test-power") == "1", "invalid state must be ignored"
                assert read(folder / "status") == "1 1 0"
            if kind == "toggle":
                send(folder, 2, 0)
                wait_for(lambda: read(folder / "status") == "2 0 0", "OFF did not reach acknowledged state")
                send(folder, 3, 1)
                wait_for(lambda: read(folder / "status") == "3 1 0", "second ON failed")
            if kind == "helper-term":
                helper.send_signal(signal.SIGTERM)
            else:
                owner.kill()
                owner.wait(timeout=2)
            assert helper.wait(timeout=4) == 0, "helper must exit after its owner or a termination signal"
            assert read(folder / "test-power") == "0", "watchdog must restore sleep"
            print(f"PASS: {kind}; sleep restored")
        finally:
            if owner.poll() is None:
                owner.kill()
                owner.wait()
            if helper.poll() is None:
                helper.terminate()
                helper.wait(timeout=4)


assert os.geteuid() != 0, "run tests as an ordinary user"
for name in ("toggle", "gui-kill", "helper-term", "invalid", "symlink"):
    scenario(name)
with tempfile.TemporaryDirectory() as temporary:
    result = subprocess.run([str(HELPER), "--session", str(os.getpid()), str(os.getuid()), temporary], check=False)
    assert result.returncode == 77, "production helper must require explicit authorization"
    print("PASS: unprivileged production helper rejected")
