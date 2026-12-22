#!/usr/bin/env python3
"""Repeatable speed + thinking benchmark for the local llama.cpp server.

Runs the same three tests every time and prints one comparable summary:
  short  - ~4K-token prompt (exact count is printed), short coding answer   (generation speed)
  long   - ~30K-token prompt (exact count is printed), one question         (prompt speed at agent size)
  reason - small logic task with a known answer     (thinking length, "wait/actually" count, correctness)

Usage (from WSL):  python3 bench.py                       # default http://localhost:8082
                   python3 bench.py --url http://localhost:8082 --runs 3 --label "ncpumoe6 mtp1"
Results are also appended to bench_results.csv so you can compare runs.
Only uses the Python standard library.
"""
import argparse, csv, json, os, re, statistics, time, urllib.request

FILLER = (
    "2026-03-{d:02d} {h:02d}:{m:02d} shipment #{n} product {p} to depot {dep}: {q} units, "
    "forklift check ok, cold room {c} C, note: routine handling, no issues reported.\n"
)

def make_log(target_tokens):
    # ~32 tokens per line; deterministic so every run sees the identical prompt
    lines, n = [], 0
    while len(lines) * 32 < target_tokens:
        n += 1
        lines.append(FILLER.format(d=n % 28 + 1, h=n % 24, m=(n * 7) % 60, n=10000 + n,
                                   p=4400 + n % 37, dep="ABCDE"[n % 5], q=n % 90 + 5, c=n % 6 + 1))
    return "".join(lines)

CODE = '''def bulk_discount(qty):
    """Orders of exactly 10, 50 or 100 units get that tier's discount."""
    if qty > 100: return 0.15
    if qty > 50: return 0.10
    if qty > 10: return 0.05
    return 0.0
'''

TESTS = {
    "short": {
        "prompt": "Here is some context you can ignore:\n" + make_log(3000) +
                  "\nNow the real task. Find and fix the bug in this function, then show the fixed code only:\n" + CODE,
        "max_tokens": 4096, "answer": None,
    },
    "long": {
        "prompt": make_log(24000) + "\nHow many shipments went to depot C on 2026-03-07? Answer with the number only.",
        "max_tokens": 8192, "answer": None,
    },
    "reason": {
        "prompt": "Three boxes are labelled 'apples', 'oranges' and 'mixed'. Every label is wrong. "
                  "You may take one fruit from one box. Which box do you pick from, and why? "
                  "End with a line 'ANSWER: <label of the box you pick from>'.",
        "max_tokens": 16384, "answer": "mixed",
    },
}

def run(url, name, test, effort, no_cache):
    body = {
        "model": "local", "stream": False, "max_tokens": test["max_tokens"],
        "messages": [{"role": "user", "content": test["prompt"]}],
        "temperature": 1.0, "top_p": 0.95, "top_k": 20, "min_p": 0.0,
        "chat_template_kwargs": {"reasoning_effort": effort},
        "cache_prompt": not no_cache,
    }
    req = urllib.request.Request(url.rstrip("/") + "/v1/chat/completions",
                                 data=json.dumps(body).encode(), headers={"Content-Type": "application/json"})
    t0 = time.time()
    with urllib.request.urlopen(req, timeout=3600) as r:
        resp = json.load(r)
    wall = time.time() - t0
    msg = resp["choices"][0]["message"]
    reasoning = msg.get("reasoning_content") or ""
    content = msg.get("content") or ""
    t = resp.get("timings", {})
    doubts = len(re.findall(r"\b(wait|actually|let me re(?:consider|think|check)|hmm)\b", reasoning, re.I))
    correct = ""
    if test["answer"]:
        m = re.search(r"ANSWER:\s*(.+)", content, re.I)
        correct = "yes" if m and test["answer"] in m.group(1).lower() else "no"
    acc = ""
    if t.get("draft_n"):
        acc = f'{100 * t.get("draft_n_accepted", 0) / t["draft_n"]:.0f}%'
    return {
        "test": name, "prompt_tok": t.get("prompt_n", ""), "prompt_tps": round(t.get("prompt_per_second", 0), 1),
        "gen_tok": t.get("predicted_n", ""), "gen_tps": round(t.get("predicted_per_second", 0), 1),
        "mtp_accept": acc, "think_chars": len(reasoning), "doubts": doubts, "correct": correct,
        "wall_s": round(wall, 1),
    }

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--url", default="http://localhost:8082")
    ap.add_argument("--runs", type=int, default=2, help="repeats per test (speed varies ~10-15%)")
    ap.add_argument("--effort", default="high", help="off | low | high | xhigh")
    ap.add_argument("--label", default="", help="name for this config in the CSV, e.g. 'ncpumoe6 mtp1'")
    ap.add_argument("--only", default="", help="comma list: short,long,reason")
    ap.add_argument("--keep-cache", action="store_true", help="allow prompt caching (default: off, so prompt speed is real)")
    a = ap.parse_args()

    names = [n for n in TESTS if not a.only or n in a.only.split(",")]
    rows = []
    for name in names:
        for i in range(a.runs):
            print(f"running {name} ({i + 1}/{a.runs}) ...", flush=True)
            row = run(a.url, name, TESTS[name], a.effort, not a.keep_cache)
            print("  " + "  ".join(f"{k}={v}" for k, v in row.items() if k != "test"), flush=True)
            rows.append(row)

    print("\n=== summary (median per test) ===")
    print(f'{"test":7} {"prompt t/s":>10} {"gen t/s":>8} {"mtp acc":>8} {"think":>7} {"doubts":>6} {"correct":>7}')
    for name in names:
        r = [x for x in rows if x["test"] == name]
        med = lambda k: round(statistics.median([x[k] for x in r]), 1)
        accs = [x["mtp_accept"] for x in r if x["mtp_accept"]]
        corr = ",".join(x["correct"] for x in r if x["correct"])
        print(f'{name:7} {med("prompt_tps"):>10} {med("gen_tps"):>8} {(accs[0] if accs else "-"):>8} '
              f'{int(med("think_chars")):>7} {int(med("doubts")):>6} {corr or "-":>7}')

    new = not os.path.exists("bench_results.csv")
    with open("bench_results.csv", "a", newline="") as f:
        w = csv.DictWriter(f, fieldnames=["time", "label", "effort"] + list(rows[0].keys()))
        if new: w.writeheader()
        for row in rows:
            w.writerow({"time": time.strftime("%Y-%m-%d %H:%M"), "label": a.label, "effort": a.effort, **row})
    print("\nappended to bench_results.csv")

if __name__ == "__main__":
    main()