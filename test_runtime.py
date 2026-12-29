"""Exercise a Python entrypoint under Tini, with no cluster access."""

import os
import select
import signal
import subprocess
import sys
import time


def child() -> None:
    assert sys.argv[2:] == ["a b", "", "--flag"]
    # Orphan a grandchild. Once adopted and reaped its PID must disappear.
    read, write = os.pipe()
    intermediate = os.fork()
    if intermediate == 0:
        grandchild = os.fork()
        if grandchild == 0:
            os._exit(0)
        os.write(write, str(grandchild).encode())
        os._exit(0)
    os.close(write)
    os.waitpid(intermediate, 0)
    orphan = int(os.read(read, 32))
    os.close(read)
    for _ in range(200):
        try:
            os.kill(orphan, 0)
        except ProcessLookupError:
            break
        time.sleep(0.01)
    else:
        raise AssertionError("orphan was not reaped")
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(42))
    print(os.getppid(), flush=True)
    signal.pause()


if __name__ == "__main__":
    if sys.argv[1] == "child":
        child()
    else:
        with subprocess.Popen(
            [*sys.argv[1:], __file__, "child", "a b", "", "--flag"],
            stdout=subprocess.PIPE,
            text=True,
        ) as proc:
            try:
                assert proc.stdout is not None
                assert select.select([proc.stdout], [], [], 10)[0], (
                    "child did not start"
                )
                assert proc.stdout.readline().strip() == str(proc.pid)
                proc.terminate()
                assert proc.wait(timeout=5) == 42
            finally:
                if proc.poll() is None:
                    proc.kill()
