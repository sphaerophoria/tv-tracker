#!/usr/bin/env python3

# Summarizes samples/data/ against the fixed-size buffers they're meant to
# validate. Run after sample_tvmaze.py / sample_wikipedia.py / sample_images.py.

from sample_common import DATA_DIR, BUFFER_SIZES


def main():
    print(
        f"{'category':<24} {'n':>4} {'min':>10} {'max':>10} {'mean':>10} {'limit':>10} {'max%':>7}"
    )
    for category, limit in BUFFER_SIZES.items():
        d = DATA_DIR / category
        if not d.exists():
            print(f"{category:<24} (no samples)")
            continue
        sizes = [f.stat().st_size for f in d.rglob("*") if f.is_file()]
        if not sizes:
            print(f"{category:<24} (no samples)")
            continue
        n, lo, hi, mean = len(sizes), min(sizes), max(sizes), sum(sizes) / len(sizes)
        pct = 100 * hi / limit
        flag = " !!" if hi > limit else ""
        print(
            f"{category:<24} {n:>4} {lo:>10} {hi:>10} {mean:>10.0f} {limit:>10} {pct:>6.0f}%{flag}"
        )


if __name__ == "__main__":
    main()
