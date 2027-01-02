"""Compare bundled x86_64 Kata guests through agent startup, outside k3s.

On desktop, with access to /dev/kvm:
  python3 modules/k3s/tests/kata_boot.py "$(nix build --no-link --print-out-paths \
      .#nixosConfigurations.desktop.pkgs.kata-runtime)"

For a single Alpine KVM boot on laptop, use --smoke and replace desktop with
laptop in the attribute above. Use --accel tcg for software emulation.
The measurement ends at the first RPC startup log. It does not verify an agent
connection, container readiness or steady-state RAM.
"""

import argparse
import signal
import statistics
import subprocess
import sys
import time
from pathlib import Path

import tomllib


def commands(runtime, accel):
    config = runtime / "share/defaults/kata-containers/configuration-qemu.toml"
    q = tomllib.loads(config.read_text())["hypervisor"]["qemu"]
    image = Path(q["image"])
    initrd = image.with_name("kata-containers-initrd.img")
    params = "console=ttyS0 quiet agent.log=info " + q["kernel_params"]
    common = [
        q["path"],
        "-machine",
        f"{q['machine_type']},accel={accel},nvdimm=on",
        "-cpu",
        "host" if accel == "kvm" else "max",
        "-m",
        f"{q['default_memory']},slots=1,maxmem=4G",
        "-smp",
        str(q["default_vcpus"]),
        "-nodefaults",
        "-display",
        "none",
        "-serial",
        "stdio",
        "-no-reboot",
        "-kernel",
        q["kernel"],
        "-object",
        "rng-random,filename=/dev/urandom,id=rng0",
        "-device",
        "virtio-rng-pci,rng=rng0",
    ]
    return {
        image.resolve().name: common
        + [
            "-object",
            f"memory-backend-file,id=img,mem-path={image},size={image.stat().st_size},readonly=on",
            "-device",
            "nvdimm,memdev=img,id=nv0,unarmed=on",
            "-append",
            params
            # Discovery of the NVDIMM partition can overlap kernel startup.
            + " root=/dev/pmem0p1 rootwait=10 rootfstype=ext4 ro rootflags=dax,data=ordered,errors=remount-ro",
        ],
        initrd.resolve().name: common + ["-initrd", str(initrd), "-append", params],
    }


class BootError(RuntimeError):
    pass


def timeout(*_):
    raise TimeoutError("No RPC startup message within 20 seconds")


def boot(command):
    start = time.monotonic()
    with subprocess.Popen(
        command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT
    ) as vm:
        tail = bytearray()
        try:
            signal.alarm(20)
            while chunk := vm.stdout.read1(4096):
                tail.extend(chunk)
                if b"ttRPC server started" in tail:
                    signal.alarm(0)
                    elapsed = time.monotonic() - start
                    memory = Path(f"/proc/{vm.pid}/smaps_rollup").read_text()
                    pss = next(s for s in memory.splitlines() if s.startswith("Pss:"))
                    return elapsed, int(pss.split()[1]) / 1024
                del tail[:-4096]
            raise BootError(f"QEMU exited before startup (status {vm.wait()})")
        except (TimeoutError, BootError) as error:
            log = tail.decode(errors="replace").strip() or "(no console output)"
            raise BootError(f"{error}\nLast console output:\n{log}") from error
        finally:
            signal.alarm(0)
            vm.terminate()
            try:
                vm.wait(timeout=5)
            except subprocess.TimeoutExpired:
                vm.kill()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("runtime", type=Path)
    parser.add_argument("--accel", choices=["tcg", "kvm"], default="kvm")
    parser.add_argument(
        "--smoke", action="store_true", help="boot the bundled Alpine initrd once"
    )
    args = parser.parse_args()
    signal.signal(signal.SIGALRM, timeout)
    variants = commands(args.runtime, args.accel)
    if args.smoke:
        for name, command in variants.items():
            if name.startswith("kata-alpine-") and "-initrd" in command:
                try:
                    elapsed, pss = boot(command)
                except BootError as error:
                    raise SystemExit(f"{args.accel} {name}: {error}") from error
                print(args.accel, name, f"{elapsed:.3f}s {pss:.1f} MiB PSS")
                return
        raise SystemExit("Bundled Alpine initrd not found")
    results = {name: [] for name in variants}
    failures = 0
    # Warm both images once, then alternate order to reduce drift.
    for i in range(7):
        for name in reversed(variants) if i % 2 else variants:
            try:
                elapsed, pss = boot(variants[name])
            except BootError as error:
                failures += 1
                print(i or "warmup", name, error, file=sys.stderr, flush=True)
                continue
            print(i or "warmup", name, f"{elapsed:.3f}s {pss:.1f} MiB PSS", flush=True)
            if i:
                results[name].append((elapsed, pss))
    for name, samples in results.items():
        print(args.accel, name, f"{len(samples)}/6 measured boots succeeded", end=" ")
        if not samples:
            print("(no median)")
            continue
        elapsed, pss = map(statistics.median, zip(*samples, strict=True))
        print(f"median: {elapsed:.3f}s {pss:.1f} MiB PSS")
    if failures:
        raise SystemExit(
            f"{failures} boot(s) failed including warm-ups; medians exclude failures"
        )


if __name__ == "__main__":
    main()
