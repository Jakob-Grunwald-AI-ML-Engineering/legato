"""Run a command at background priority and kill it if its process tree exceeds a memory cap.

Usage: python capped.py --gb 12 [--log FILE] -- CMD ARGS...

The child runs under `taskpolicy -b nice -n 19` in its own process group. Every two
seconds the summed RSS of that group is sampled; above the cap the group is killed
and the exit code is 137. The peak sampled RSS is printed at exit (a sampled peak,
not a kernel high-water mark).
"""

import argparse
import os
import signal
import subprocess
import sys
import time


def group_rss_bytes(pgid: int) -> int:
    out = subprocess.run(["ps", "-o", "rss=,pgid=", "-A"], capture_output=True, text=True).stdout
    total = 0
    for line in out.splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[1] == str(pgid):
            total += int(parts[0]) * 1024
    return total


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--gb", type=float, default=12.0)
    parser.add_argument("--log")
    parser.add_argument("cmd", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    cmd = args.cmd[1:] if args.cmd and args.cmd[0] == "--" else args.cmd
    limit = int(args.gb * 2**30)
    out = open(args.log, "a") if args.log else None
    child = subprocess.Popen(["taskpolicy", "-b", "nice", "-n", "19", *cmd],
                             start_new_session=True, stdout=out or None, stderr=subprocess.STDOUT if out else None)
    peak = 0
    killed = False
    while child.poll() is None:
        rss = group_rss_bytes(child.pid)
        peak = max(peak, rss)
        if rss > limit:
            os.killpg(child.pid, signal.SIGKILL)
            killed = True
            break
        time.sleep(2)
    code = child.wait()
    msg = f"[capped] exit={137 if killed else code} peak_sampled_rss={peak / 2**30:.2f}GiB cap={args.gb}GiB"
    if killed:
        msg += " KILLED_OVER_CAP"
    print(msg, file=sys.stderr)
    if out:
        print(msg, file=out)
    return 137 if killed else code


if __name__ == "__main__":
    sys.exit(main())
