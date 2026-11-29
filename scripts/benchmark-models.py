#!/usr/bin/env python3
"""benchmark-models.py: compare several Ollama models on the BC-250.

Runs the same prompts against each model through the local Ollama API and
records load time, prompt eval rate, eval (generation) rate and where the
model ran (the same GPU/CPU split that `ollama ps` shows). Saves a Markdown
table and a CSV file.

Standard library only, no pip installs. Run it as your normal user:

    python3 scripts/benchmark-models.py            # default model set
    python3 scripts/benchmark-models.py --list     # show presets and sizes
    python3 scripts/benchmark-models.py --models qwen3:8b,gemma3:12b

Models that are not installed yet are downloaded only after you confirm.
"""

import argparse
import csv
import json
import os
import platform
import shutil
import statistics
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime

# Presets that fit in the BC-250's 16 GB shared memory with room for the KV
# cache. Sizes are approximate download sizes in GB (Ollama default Q4_K_M).
PRESETS = {
    "qwen3:8b":         (5.2, "General chat, current default"),
    "llama3.1:8b":      (4.9, "General chat, Meta"),
    "qwen2.5-coder:7b": (4.7, "Coding"),
    "gemma3:12b":       (8.1, "General chat, Google"),
    "qwen3:14b":        (9.3, "Larger 14B at Q4"),
    # Extra choices, not in the default set:
    "gemma3:4b":        (3.3, "Small and fast"),
    "phi4:14b":         (9.1, "14B at Q4, Microsoft"),
    "deepseek-r1:8b":   (5.2, "Reasoning (thinks before answering)"),
    "mistral:7b":       (4.1, "General chat, Mistral"),
}
DEFAULT_MODELS = ["qwen3:8b", "llama3.1:8b", "qwen2.5-coder:7b",
                  "gemma3:12b", "qwen3:14b"]

PASSAGE = (
    "The city council approved a three-year plan to replace aging network "
    "switches in all fire stations, move the police records system to a "
    "hosted service, and add a second internet circuit at city hall. Staff "
    "estimated the total cost at 1.4 million dollars, split across the general "
    "fund and a public safety grant. Council members asked for quarterly "
    "progress reports, a cybersecurity review before the records migration, "
    "and a plan for keeping dispatch online during any cutover. The IT "
    "division will hire one contract project manager and expects the first "
    "phase, the fire station switches, to finish within nine months. "
) * 3

PROMPTS = [
    ("short-answer",
     "In three sentences, explain what a GPU does differently from a CPU."),
    ("coding",
     "Write a Python function that reads a CSV file and returns the average "
     "of a column given by name. Include a short docstring. Code only."),
    ("summarize",
     "Summarize the following text in five bullet points:\n\n" + PASSAGE),
]


class OllamaError(Exception):
    pass


def api(host, path, payload=None, timeout=900):
    url = host.rstrip("/") + path
    data = None if payload is None else json.dumps(payload).encode()
    req = urllib.request.Request(url, data=data,
                                 headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return json.loads(r.read().decode() or "{}")
    except urllib.error.HTTPError as e:
        body = e.read().decode(errors="replace")
        raise OllamaError(f"HTTP {e.code} on {path}: {body.strip()}") from None
    except urllib.error.URLError as e:
        raise OllamaError(f"cannot reach Ollama at {host} ({e.reason})") from None


def installed_models(host):
    names = set()
    for m in api(host, "/api/tags").get("models", []):
        names.add(m["name"])
        if m["name"].endswith(":latest"):
            names.add(m["name"][: -len(":latest")])
    return names


def pull(host, model):
    """Stream /api/pull and print a simple progress line."""
    url = host.rstrip("/") + "/api/pull"
    req = urllib.request.Request(url, data=json.dumps({"model": model}).encode(),
                                 headers={"Content-Type": "application/json"})
    last = ""
    with urllib.request.urlopen(req, timeout=7200) as r:
        for line in r:
            if not line.strip():
                continue
            msg = json.loads(line)
            if "error" in msg:
                raise OllamaError(msg["error"])
            status = msg.get("status", "")
            if msg.get("total"):
                pct = 100 * msg.get("completed", 0) / msg["total"]
                text = f"  {status[:40]:40s} {pct:5.1f}%"
            else:
                text = f"  {status}"
            if text != last:
                print("\r" + text.ljust(60), end="", flush=True)
                last = text
    print()


def unload_all(host):
    for m in api(host, "/api/ps").get("models", []):
        api(host, "/api/generate", {"model": m["name"], "keep_alive": 0})
    # Give the driver a moment to release memory.
    for _ in range(20):
        if not api(host, "/api/ps").get("models"):
            return
        time.sleep(0.5)


def processor(host, model):
    """Return (label, gpu_pct) the way `ollama ps` reports it."""
    for m in api(host, "/api/ps").get("models", []):
        if m["name"] == model or m["name"] == model + ":latest":
            size, vram = m.get("size", 0), m.get("size_vram", 0)
            if not size:
                return "unknown", None
            gpu = round(100 * vram / size)
            if gpu >= 100:
                return "100% GPU", 100
            if gpu <= 0:
                return "100% CPU", 0
            return f"{100 - gpu}%/{gpu}% CPU/GPU", gpu
    return "not loaded", None


def is_qwen3(model):
    return model.startswith("qwen3:") or model == "qwen3"


def generate(host, model, prompt, opts, keep_alive):
    payload = {"model": model, "prompt": prompt, "stream": False,
               "options": opts, "keep_alive": keep_alive}
    if is_qwen3(model):
        # Speed test: skip the thinking phase. /no_think works on every
        # Ollama version; think=false is the newer API switch.
        payload["prompt"] = prompt + " /no_think"
        payload["think"] = False
    try:
        return api(host, "/api/generate", payload)
    except OllamaError as e:
        if "think" in payload and "think" in str(e).lower():
            payload.pop("think")
            return api(host, "/api/generate", payload)
        raise


def rate(count, ns):
    return count / (ns / 1e9) if count and ns else 0.0


def bench_model(host, model, runs, opts):
    rows = []
    unload_all(host)

    # Cold load: an empty prompt only loads the model.
    t0 = time.time()
    r = api(host, "/api/generate", {"model": model, "prompt": "",
                                    "keep_alive": "10m",
                                    "options": {"num_ctx": opts["num_ctx"]}})
    load_s = r.get("load_duration", 0) / 1e9 or (time.time() - t0)
    proc, gpu = processor(host, model)
    print(f"  loaded in {load_s:.1f} s, processor: {proc}")
    if gpu is not None and gpu < 100:
        print(f"  [warn] {model} is not fully on the GPU ({proc}). "
              "Speeds will be much lower. Check OLLAMA_IGPU_ENABLE=1, or try "
              "a smaller --num-ctx.")

    for name, prompt in PROMPTS:
        for i in range(1, runs + 1):
            r = generate(host, model, prompt, opts, "10m")
            row = {
                "model": model,
                "prompt": name,
                "run": i,
                "load_s": round(load_s, 2),
                "prompt_tokens": r.get("prompt_eval_count", 0),
                "prompt_tok_s": round(rate(r.get("prompt_eval_count"),
                                           r.get("prompt_eval_duration")), 1),
                "eval_tokens": r.get("eval_count", 0),
                "eval_tok_s": round(rate(r.get("eval_count"),
                                         r.get("eval_duration")), 1),
                "total_s": round(r.get("total_duration", 0) / 1e9, 2),
                "processor": proc,
                "gpu_pct": "" if gpu is None else gpu,
            }
            rows.append(row)
            print(f"  {name:13s} run {i}: prompt {row['prompt_tok_s']:7.1f} "
                  f"tok/s, eval {row['eval_tok_s']:6.1f} tok/s "
                  f"({row['eval_tokens']} tokens)")

    # Re-check after the runs in case the model spilled to CPU.
    proc2, gpu2 = processor(host, model)
    if proc2 != proc and gpu2 is not None:
        print(f"  [warn] processor changed during the run: {proc2}")
        for row in rows:
            row["processor"], row["gpu_pct"] = f"{proc} -> {proc2}", gpu2
    return rows


def summarize(rows):
    by_model = {}
    for r in rows:
        by_model.setdefault(r["model"], []).append(r)
    out = []
    for model, rs in by_model.items():
        ok = [r for r in rs if "error" not in r]
        if not ok:
            out.append({"model": model, "error": rs[0]["error"]})
            continue
        gpu = ok[-1]["gpu_pct"]
        out.append({
            "model": model,
            "load_s": ok[0]["load_s"],
            "prompt_tok_s": round(statistics.mean(r["prompt_tok_s"] for r in ok), 1),
            "eval_tok_s": round(statistics.mean(r["eval_tok_s"] for r in ok), 1),
            "processor": ok[-1]["processor"],
            "flag": "" if gpu == 100 else "NOT FULL GPU",
        })
    return out


def write_results(outdir, stamp, rows, summary, meta):
    os.makedirs(outdir, exist_ok=True)
    csv_path = os.path.join(outdir, f"benchmark-{stamp}.csv")
    md_path = os.path.join(outdir, f"benchmark-{stamp}.md")

    fields = ["model", "prompt", "run", "load_s", "prompt_tokens",
              "prompt_tok_s", "eval_tokens", "eval_tok_s", "total_s",
              "processor", "gpu_pct", "error"]
    with open(csv_path, "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=fields)
        w.writeheader()
        for r in rows:
            w.writerow(r)

    lines = [f"# BC-250 model benchmark, {meta['date']}", ""]
    for k in ("ollama", "kernel", "host", "num_ctx", "num_predict", "runs"):
        lines.append(f"- **{k}**: {meta[k]}")
    lines += ["", "## Summary (averages over all prompts and runs)", "",
              "| Model | Load (s) | Prompt eval (tok/s) | Eval (tok/s) | Processor | Flag |",
              "|---|---:|---:|---:|---|---|"]
    for s in sorted(summary, key=lambda s: -s.get("eval_tok_s", -1)):
        if "error" in s:
            lines.append(f"| {s['model']} | | | | | FAILED: {s['error']} |")
        else:
            lines.append(f"| {s['model']} | {s['load_s']} | {s['prompt_tok_s']} | "
                         f"{s['eval_tok_s']} | {s['processor']} | {s['flag']} |")
    lines += ["", "## Per prompt", "",
              "| Model | Prompt | Run | Prompt tokens | Prompt eval (tok/s) | Output tokens | Eval (tok/s) |",
              "|---|---|---:|---:|---:|---:|---:|"]
    for r in rows:
        if "error" in r:
            continue
        lines.append(f"| {r['model']} | {r['prompt']} | {r['run']} | {r['prompt_tokens']} | "
                     f"{r['prompt_tok_s']} | {r['eval_tokens']} | {r['eval_tok_s']} |")
    lines += ["", "Eval is generation speed, the number that matters for chat. "
              "Prompt eval is how fast the model reads your input. "
              "qwen3 models ran with /no_think so they answer directly.", ""]
    with open(md_path, "w") as f:
        f.write("\n".join(lines))
    return md_path, csv_path


def confirm(question):
    try:
        return input(question + " [y/N] ").strip().lower() in ("y", "yes")
    except EOFError:
        return False


def main():
    p = argparse.ArgumentParser(
        description="Benchmark several Ollama models and save a results table.")
    p.add_argument("--models", help="comma-separated list (default: "
                   + ",".join(DEFAULT_MODELS) + ")")
    p.add_argument("--list", action="store_true", help="show preset models and sizes")
    p.add_argument("--runs", type=int, default=1, help="runs per prompt (default 1)")
    p.add_argument("--num-ctx", type=int, default=8192,
                   help="context size used for the test (default 8192)")
    p.add_argument("--num-predict", type=int, default=256,
                   help="max output tokens per answer (default 256)")
    p.add_argument("--host", default=os.environ.get("OLLAMA_HOST_URL",
                   "http://127.0.0.1:11434"), help="Ollama API address")
    p.add_argument("--out", default=os.path.expanduser("~/bc250-benchmarks"),
                   help="folder for results (default ~/bc250-benchmarks)")
    p.add_argument("--yes", action="store_true",
                   help="download missing models without asking")
    p.add_argument("--no-pull", action="store_true",
                   help="skip models that are not installed")
    args = p.parse_args()

    if args.list:
        print(f"{'Model':18s} {'Size':>7s}  Notes   (* = default set)")
        for m, (gb, note) in PRESETS.items():
            star = "*" if m in DEFAULT_MODELS else " "
            print(f"{star}{m:17s} {gb:5.1f} GB  {note}")
        return 0

    models = ([m.strip() for m in args.models.split(",") if m.strip()]
              if args.models else DEFAULT_MODELS)

    try:
        version = api(args.host, "/api/version").get("version", "?")
        have = installed_models(args.host)
    except OllamaError as e:
        print(f"[error] {e}\nIs Ollama running? Try: sudo systemctl start ollama",
              file=sys.stderr)
        return 1

    missing = [m for m in models if m not in have]
    if missing:
        if args.no_pull:
            print("Skipping (not installed): " + ", ".join(missing))
            models = [m for m in models if m in have]
        else:
            total = sum(PRESETS.get(m, (0,))[0] for m in missing)
            print("These models are not installed and must be downloaded:")
            for m in missing:
                gb = PRESETS.get(m, (None,))[0]
                print(f"  {m:20s} {('%.1f GB' % gb) if gb else 'size unknown'}")
            free = shutil.disk_usage("/").free / 1e9
            print(f"About {total:.1f} GB in total. Free disk space on /: {free:.0f} GB.")
            if total and free < total + 5:
                print("[warn] That is tight on disk space.")
            if not (args.yes or confirm("Download them now?")):
                print("Not downloading. Testing installed models only.")
                models = [m for m in models if m in have]
            else:
                for m in missing:
                    print(f"Downloading {m} ...")
                    try:
                        pull(args.host, m)
                    except (OllamaError, urllib.error.URLError) as e:
                        print(f"  [warn] download failed: {e}")
                        models.remove(m)
    if not models:
        print("No models to test.")
        return 1

    opts = {"num_ctx": args.num_ctx, "num_predict": args.num_predict,
            "temperature": 0, "seed": 42}
    rows = []
    started = time.time()
    for n, model in enumerate(models, 1):
        print(f"\n[{n}/{len(models)}] {model}")
        try:
            rows += bench_model(args.host, model, args.runs, opts)
        except OllamaError as e:
            print(f"  [error] {e}")
            rows.append({"model": model, "error": str(e)})
    unload_all(args.host)

    meta = {
        "date": datetime.now().strftime("%Y-%m-%d %H:%M"),
        "ollama": version,
        "kernel": platform.release(),
        "host": args.host,
        "num_ctx": args.num_ctx,
        "num_predict": args.num_predict,
        "runs": args.runs,
    }
    stamp = datetime.now().strftime("%Y%m%d-%H%M")
    summary = summarize(rows)
    md, csvp = write_results(args.out, stamp, rows, summary, meta)

    print(f"\nDone in {(time.time() - started) / 60:.1f} min.\n")
    print(f"{'Model':20s} {'Load s':>7s} {'Prompt':>8s} {'Eval':>7s}  Processor")
    for s in sorted(summary, key=lambda s: -s.get("eval_tok_s", -1)):
        if "error" in s:
            print(f"{s['model']:20s} FAILED: {s['error']}")
        else:
            print(f"{s['model']:20s} {s['load_s']:7.1f} {s['prompt_tok_s']:8.1f} "
                  f"{s['eval_tok_s']:7.1f}  {s['processor']} {s['flag']}")
    print(f"\nSaved:\n  {md}\n  {csvp}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except KeyboardInterrupt:
        print("\nStopped.")
        sys.exit(130)
