#!/usr/bin/env python3
"""Benchmark Hyperflare (DeepSeek-V4.1-Flash) with /metrics & GPU telemetry deltas."""
import argparse
import concurrent.futures
import json
import re
import subprocess
import threading
import time
import urllib.request


def fetch_metrics(base):
    with urllib.request.urlopen(f"{base}/metrics", timeout=10) as r:
        text = r.read().decode("utf-8", "replace")
    m = {}
    for line in text.splitlines():
        if not line or line.startswith("#"):
            continue
        parts = line.rsplit(" ", 1)
        if len(parts) == 2:
            try:
                m[parts[0]] = float(parts[1])
            except ValueError:
                pass
    return m


def mdelta(m0, m1, prefix_exact):
    return m1.get(prefix_exact, 0.0) - m0.get(prefix_exact, 0.0)


def sum_metric(m0, m1, regex):
    pat = re.compile(regex)
    return sum(m1[k] - m0.get(k, 0.0) for k in m1 if pat.match(k))


class GpuSampler:
    def __init__(self, interval=0.25):
        self.interval = interval
        self.stop_evt = threading.Event()
        self.samples = []
        self.t = threading.Thread(target=self._run, daemon=True)

    def _run(self):
        cmd = [
            "nvidia-smi",
            "--query-gpu=index,pcie.link.gen.current,pcie.link.width.current,clocks.sm,clocks.mem,utilization.gpu,power.draw,temperature.gpu",
            "--format=csv,noheader,nounits",
        ]
        while not self.stop_evt.is_set():
            try:
                out = subprocess.check_output(cmd, timeout=2).decode().strip().splitlines()
                row = [[x.strip() for x in line.split(",")] for line in out]
                if row:
                    self.samples.append(row)
            except Exception:
                pass
            self.stop_evt.wait(self.interval)

    def start(self):
        self.t.start()

    def stop(self):
        self.stop_evt.set()
        self.t.join(timeout=2)

    def summary(self):
        if not self.samples:
            return "no GPU samples"
        out = []
        ngpu = len(self.samples[0])
        for g in range(ngpu):
            gens = [int(s[g][1]) for s in self.samples]
            widths = [int(s[g][2]) for s in self.samples]
            sms = [int(s[g][3]) for s in self.samples]
            mems = [int(s[g][4]) for s in self.samples]
            utils = [int(s[g][5]) for s in self.samples]
            pwrs = [float(s[g][6]) for s in self.samples]
            temps = [float(s[g][7]) for s in self.samples]
            out.append(
                f"GPU{g}: PCIe Gen{max(gens)}x{max(widths)} | SM {max(sms)}MHz | Mem {max(mems)}MHz | "
                f"Util avg {sum(utils)/len(utils):.0f}% max {max(utils)}% | "
                f"Pwr avg {sum(pwrs)/len(pwrs):.0f}W max {max(pwrs):.0f}W | Temp max {max(temps):.0f}C"
            )
        return "\n  ".join(out)


def stream_request(base, model, prompt, max_tokens=256):
    payload = json.dumps({
        "model": model,
        "messages": [{"role": "user", "content": prompt}],
        "max_tokens": max_tokens,
        "stream": True,
        "stream_options": {"include_usage": True},
    }).encode()
    req = urllib.request.Request(
        f"{base}/v1/chat/completions",
        data=payload,
        headers={"Content-Type": "application/json"},
    )
    t0 = time.perf_counter()
    ttft = None
    usage = None
    with urllib.request.urlopen(req, timeout=300) as resp:
        for raw in resp:
            line = raw.decode("utf-8", "replace").strip()
            if not line.startswith("data:"):
                continue
            data = line[5:].strip()
            if data == "[DONE]":
                break
            obj = json.loads(data)
            if obj.get("usage"):
                usage = obj["usage"]
            choices = obj.get("choices") or []
            if choices and ttft is None:
                delta = choices[0].get("delta") or {}
                if delta.get("content") or delta.get("reasoning_content"):
                    ttft = time.perf_counter() - t0
    t_total = time.perf_counter() - t0
    if ttft is None:
        ttft = t_total
    ptok = (usage or {}).get("prompt_tokens", 0)
    ctok = (usage or {}).get("completion_tokens", 0)
    cached = ((usage or {}).get("prompt_tokens_details") or {}).get("cached_tokens", 0)
    dec_t = max(t_total - ttft, 1e-6)
    return {
        "prompt_tokens": ptok,
        "cached_tokens": cached,
        "completion_tokens": ctok,
        "ttft": ttft,
        "total": t_total,
        "prefill_tps": ptok / max(ttft, 1e-6),
        "decode_tps": max(ctok - 1, 1) / dec_t,
        "overall_tps": ctok / max(t_total, 1e-6),
    }


def make_prompt(approx_tokens, salt):
    base = (
        f"[run-{salt}] Systems performance analysis note: PCIe Gen5 x8 bandwidth, "
        f"Blackwell SM120 memory hierarchy, MoE expert routing, KV cache paging, "
        f"speculative multi-token verification, and async DMA transfer queues. "
    )
    reps = max(1, approx_tokens // 34)
    return (
        f"Unique benchmark ID {salt}. Read the context below and then write a "
        f"detailed technical summary of the architecture.\n\n"
        + (base * reps)
        + f"\n\nNow write a 300-word technical summary (ID {salt}):"
    )


def run_case(base, model, name, prompts, max_tokens):
    print(f"\n=== {name} (C={len(prompts)}, max_tokens={max_tokens}) ===")
    m0 = fetch_metrics(base)
    sampler = GpuSampler()
    sampler.start()
    t0 = time.perf_counter()
    with concurrent.futures.ThreadPoolExecutor(max_workers=len(prompts)) as ex:
        futs = [ex.submit(stream_request, base, model, p, max_tokens) for p in prompts]
        results = [f.result() for f in futs]
    wall = time.perf_counter() - t0
    sampler.stop()
    m1 = fetch_metrics(base)

    tot_ptok = sum(r["prompt_tokens"] for r in results)
    tot_cached = sum(r["cached_tokens"] for r in results)
    tot_ctok = sum(r["completion_tokens"] for r in results)
    avg_ttft = sum(r["ttft"] for r in results) / len(results)
    avg_dec_tps = sum(r["decode_tps"] for r in results) / len(results)
    agg_dec_tps = tot_ctok / max(wall - avg_ttft, 1e-6)

    rounds = sum_metric(m0, m1, r"^flare_speculative_rounds_total\{")
    gpu_ns = sum_metric(m0, m1, r"^flare_speculative_gpu_nanoseconds_total\{")
    emitted = sum_metric(m0, m1, r"^flare_speculative_emitted_tokens_total\{")
    eng_wait_ns = mdelta(m0, m1, "flare_engram_disk_wait_nanoseconds_total")
    eng_hits = mdelta(m0, m1, "flare_engram_row_cache_hits_total")
    eng_miss = mdelta(m0, m1, "flare_engram_row_cache_misses_total")
    h2d_0 = mdelta(m0, m1, 'flare_async_transfer_bytes_host_to_dev_total{channel="tiered_moe",rank="0"}')
    h2d_1 = mdelta(m0, m1, 'flare_async_transfer_bytes_host_to_dev_total{channel="tiered_moe",rank="1"}')
    d2h_0 = mdelta(m0, m1, 'flare_async_transfer_bytes_disk_to_host_total{channel="tiered_moe",rank="0"}')
    d2d_0 = mdelta(m0, m1, 'flare_async_transfer_bytes_disk_to_dev_total{channel="tiered_moe",rank="0"}')

    print(
        f"  Prompt: {tot_ptok} tok (cached {tot_cached}) | Completion: {tot_ctok} tok | "
        f"Wall: {wall:.2f}s | TTFT: {avg_ttft:.2f}s"
    )
    if len(results) == 1:
        r = results[0]
        print(
            f"  Prefill: {r['prefill_tps']:.0f} tok/s | Decode: {r['decode_tps']:.1f} tok/s "
            f"(overall {r['overall_tps']:.1f} tok/s)"
        )
    else:
        print(
            f"  Per-req decode avg: {avg_dec_tps:.1f} tok/s | Aggregate decode: {agg_dec_tps:.1f} tok/s "
            f"(overall {tot_ctok/wall:.1f} tok/s)"
        )
    if rounds > 0:
        ms_step = (gpu_ns / 1e6) / rounds
        tok_step = emitted / rounds
        step_s = 1000.0 / max(ms_step, 1e-6)
        print(
            f"  MTP: {rounds:.0f} rounds | {ms_step:.2f} ms/step ({step_s:.1f} step/s) | "
            f"{tok_step:.2f} tok/step"
        )
    eng_tot = eng_hits + eng_miss
    hit_pct = (100.0 * eng_hits / eng_tot) if eng_tot > 0 else 0.0
    print(
        f"  Engram: disk_wait={eng_wait_ns/1e6:.0f}ms | cache_hit={hit_pct:.1f}% "
        f"({eng_hits:.0f} hits / {eng_miss:.0f} misses)"
    )
    print(
        f"  MoE Offload: H2D={(h2d_0+h2d_1)/1e9:.2f} GB ({(h2d_0+h2d_1)/max(rounds,1)/1e6:.1f} MB/step) | "
        f"Disk->Host={d2h_0*2/1e9:.3f} GB | Disk->Dev={d2d_0*2/1e9:.3f} GB"
    )
    print(f"  {sampler.summary()}")


def main():
    p = argparse.ArgumentParser(description="Benchmark Hyperflare endpoint")
    p.add_argument("--base", default="http://127.0.0.1:8000", help="Base URL (default: http://127.0.0.1:8000)")
    p.add_argument("--model", default="DeepSeek-V4.1-Flash", help="Model name (default: DeepSeek-V4.1-Flash)")
    p.add_argument("--max-tokens", type=int, default=256, help="Max completion tokens (default: 256)")
    args = p.parse_args()

    tag = str(int(time.time()))[-5:]
    run_case(args.base, args.model, "Short C=1 (Cold)", [make_prompt(64, f"s1-{tag}")], args.max_tokens)
    run_case(args.base, args.model, "Short C=1 (Warm)", [make_prompt(64, f"s2-{tag}")], args.max_tokens)
    run_case(args.base, args.model, "8K Context C=1", [make_prompt(8192, f"8k-{tag}")], args.max_tokens)
    run_case(args.base, args.model, "32K Context C=1", [make_prompt(32768, f"32k-{tag}")], args.max_tokens)
    run_case(args.base, args.model, "Short C=4 Concurrent", [make_prompt(128, f"c4-{i}-{tag}") for i in range(4)], args.max_tokens)


if __name__ == "__main__":
    main()
