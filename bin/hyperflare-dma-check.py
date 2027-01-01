#!/usr/bin/env python3
"""Verify GPU->Host DMA ordering after cuStreamSynchronize on all detected GPUs."""
import argparse
import ctypes
import os
import subprocess
import sys

WORKER = r"""
import ctypes, sys, time
dev = int(sys.argv[1])
cuda = ctypes.CDLL("libcuda.so.1")
cuda.cuInit.argtypes = [ctypes.c_uint]
cuda.cuCtxCreate_v2.argtypes = [ctypes.POINTER(ctypes.c_void_p), ctypes.c_uint, ctypes.c_int]
cuda.cuStreamCreate.argtypes = [ctypes.POINTER(ctypes.c_void_p), ctypes.c_uint]
cuda.cuStreamSynchronize.argtypes = [ctypes.c_void_p]
cuda.cuMemAlloc_v2.argtypes = [ctypes.POINTER(ctypes.c_uint64), ctypes.c_size_t]
cuda.cuMemHostAlloc.argtypes = [ctypes.POINTER(ctypes.c_void_p), ctypes.c_size_t, ctypes.c_uint]
cuda.cuMemcpyHtoDAsync_v2.argtypes = [ctypes.c_uint64, ctypes.c_void_p, ctypes.c_size_t, ctypes.c_void_p]
cuda.cuMemcpyDtoHAsync_v2.argtypes = [ctypes.c_void_p, ctypes.c_uint64, ctypes.c_size_t, ctypes.c_void_p]
rc = cuda.cuInit(0)
if rc != 0:
    sys.exit(f"cuInit failed: {rc}")
ctx = ctypes.c_void_p(); cuda.cuCtxCreate_v2(ctypes.byref(ctx), 0, dev)
st = ctypes.c_void_p(); cuda.cuStreamCreate(ctypes.byref(st), 1)
d = ctypes.c_uint64(); cuda.cuMemAlloc_v2(ctypes.byref(d), 4096)
h = ctypes.c_void_p(); cuda.cuMemHostAlloc(ctypes.byref(h), 4096, 0)
arr = ctypes.cast(h, ctypes.POINTER(ctypes.c_uint32))
arr[0] = 0xDEADBEEF; arr[1] = 0x11111111
cuda.cuMemcpyHtoDAsync_v2(d.value, h, 4, st)
cuda.cuMemcpyDtoHAsync_v2(ctypes.c_void_p(h.value + 4), d.value, 4, st)
cuda.cuStreamSynchronize(st)
v1 = arr[1]
time.sleep(0.005)
v2 = arr[1]
print(f"v1=0x{v1:08X} v2=0x{v2:08X}")
"""


def get_gpu_count():
    cuda = ctypes.CDLL("libcuda.so.1")
    cuda.cuInit.argtypes = [ctypes.c_uint]
    cuda.cuDeviceGetCount.argtypes = [ctypes.POINTER(ctypes.c_int)]
    rc = cuda.cuInit(0)
    if rc != 0:
        return 0
    count = ctypes.c_int(0)
    rc = cuda.cuDeviceGetCount(ctypes.byref(count))
    return count.value if rc == 0 else 0


def main():
    p = argparse.ArgumentParser(description="Verify CUDA D2H DMA completion ordering across all GPUs")
    p.add_argument("--runs", type=int, default=10, help="Iterations per GPU (default: 10)")
    args = p.parse_args()

    ro_path = "/sys/module/nvidia/parameters/NVreg_EnablePCIERelaxedOrderingMode"
    if os.path.exists(ro_path):
        ro_val = open(ro_path).read().strip()
        print(f"NVreg_EnablePCIERelaxedOrderingMode = {ro_val}")
    else:
        print("NVreg_EnablePCIERelaxedOrderingMode = <module not loaded>")

    count = get_gpu_count()
    if count <= 0:
        print("No CUDA GPUs detected; skipping DMA ordering test.", file=sys.stderr)
        sys.exit(2)

    total_bad = 0
    for dev in range(count):
        bad = 0
        for i in range(args.runs):
            out = subprocess.check_output([sys.executable, "-c", WORKER, str(dev)]).decode().strip()
            if "v1=0xDEADBEEF" not in out:
                bad += 1
                if bad <= 3:
                    print(f"  GPU {dev} run {i}: {out}")
        print(f"GPU {dev}: stale reads after cuStreamSynchronize = {bad}/{args.runs}")
        total_bad += bad
    sys.exit(1 if total_bad else 0)


if __name__ == "__main__":
    main()
