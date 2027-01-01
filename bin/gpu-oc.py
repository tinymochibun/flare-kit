#!/usr/bin/env python3
"""Safely inspect, apply, or reset NVML memory/core clock offsets on all GPUs."""
import argparse
import ctypes
import sys


def load_nvml():
    try:
        return ctypes.CDLL("libnvidia-ml.so.1")
    except OSError as exc:
        print(f"ERROR: Could not load libnvidia-ml.so.1: {exc}", file=sys.stderr)
        sys.exit(1)


def chk(rc, msg):
    if rc != 0:
        raise RuntimeError(f"{msg} failed with NVML error {rc} (root privileges required to modify clocks)")


def main():
    p = argparse.ArgumentParser(description="Inspect, set, or reset NVML GPU clock offsets")
    p.add_argument("--mem", type=int, default=None, help="Memory clock offset in MHz (e.g. 2000, 4000, 6000)")
    p.add_argument("--core", type=int, default=None, help="Core (GPC) clock offset in MHz (e.g. 0, 150)")
    p.add_argument("--reset", action="store_true", help="Reset both core and memory offsets to 0 MHz")
    args = p.parse_args()

    nvml = load_nvml()
    chk(nvml.nvmlInit_v2(), "nvmlInit_v2")
    try:
        cnt = ctypes.c_uint()
        chk(nvml.nvmlDeviceGetCount_v2(ctypes.byref(cnt)), "nvmlDeviceGetCount_v2")
        if cnt.value == 0:
            print("No NVIDIA GPUs detected.")
            return

        for i in range(cnt.value):
            h = ctypes.c_void_p()
            chk(nvml.nvmlDeviceGetHandleByIndex_v2(i, ctypes.byref(h)), f"getHandle({i})")

            mem_min, mem_max = ctypes.c_int(), ctypes.c_int()
            gpc_min, gpc_max = ctypes.c_int(), ctypes.c_int()
            chk(nvml.nvmlDeviceGetMemClkMinMaxVfOffset(h, ctypes.byref(mem_min), ctypes.byref(mem_max)), "getMemMinMax")
            chk(nvml.nvmlDeviceGetGpcClkMinMaxVfOffset(h, ctypes.byref(gpc_min), ctypes.byref(gpc_max)), "getGpcMinMax")

            if args.reset:
                chk(nvml.nvmlDeviceSetMemClkVfOffset(h, ctypes.c_int(0)), f"resetMem({i})")
                chk(nvml.nvmlDeviceSetGpcClkVfOffset(h, ctypes.c_int(0)), f"resetGpc({i})")
            else:
                if args.mem is not None:
                    if not (mem_min.value <= args.mem <= mem_max.value):
                        raise ValueError(f"GPU {i}: mem offset {args.mem} outside [{mem_min.value}, {mem_max.value}]")
                    chk(nvml.nvmlDeviceSetMemClkVfOffset(h, ctypes.c_int(args.mem)), f"setMem({i})")
                if args.core is not None:
                    if not (gpc_min.value <= args.core <= gpc_max.value):
                        raise ValueError(f"GPU {i}: core offset {args.core} outside [{gpc_min.value}, {gpc_max.value}]")
                    chk(nvml.nvmlDeviceSetGpcClkVfOffset(h, ctypes.c_int(args.core)), f"setGpc({i})")

            cur_mem, cur_gpc = ctypes.c_int(), ctypes.c_int()
            chk(nvml.nvmlDeviceGetMemClkVfOffset(h, ctypes.byref(cur_mem)), "getMem")
            chk(nvml.nvmlDeviceGetGpcClkVfOffset(h, ctypes.byref(cur_gpc)), "getGpc")
            print(
                f"GPU {i}: mem_offset={cur_mem.value:+d} MHz (range {mem_min.value}..+{mem_max.value}) | "
                f"core_offset={cur_gpc.value:+d} MHz (range {gpc_min.value}..+{gpc_max.value})"
            )
    finally:
        nvml.nvmlShutdown()


if __name__ == "__main__":
    main()
