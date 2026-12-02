#!/usr/bin/env python3

# Shared helpers for the sample_*.py scripts in this directory. These scripts
# hit the real TvMaze/Wikipedia/Wikidata APIs and dump raw responses under
# samples/data/, so later work tuning the fixed-size response buffers in
# src/tv_maze.zig and src/wikipedia/*.zig has real evidence to size against
# instead of guesses.

import time
import urllib.error
import urllib.request
from pathlib import Path

DATA_DIR = Path(__file__).parent / "data"

# Mirrors src/user_agent.zig; keep in sync.
USER_AGENT = "SphaeroBot2/0.0 (https://twitch.tv/sphaerophoria) sphtud/0.0.1"

# Mirrors the fixed-size response buffers in the zig source, so
# sample_report.py can flag any sample that gets close to (or over) the
# current clamp. Re-check these against the source if they drift.
BUFFER_SIZES = {
    "tvmaze/search": 64 * 1024,  # src/tv_maze.zig Search.response_buf
    "tvmaze/show": 16 * 1024,  # src/tv_maze.zig ShowMeta.show_response_buf_size
    "tvmaze/episodes": 1024 * 1024,  # src/tv_maze.zig Episodes.response_buf
    "wikipedia/search": 16 * 1024,  # src/wikipedia/Search.zig search_response_buf
    "wikipedia/page": 1024
    * 1024,  # src/wikipedia/util.zig page_response_buf_size (action=raw, used by SearchMovieResolver.zig)
    "wikipedia/page_json": (1024 + 256)
    * 1024,  # src/wikipedia/RemoteMovieResolver.zig page_response_buf_size (JSON-wrapped revisions API)
    "wikipedia/pageprops": 16
    * 1024,  # src/wikipedia/RemoteMovieResolver.zig wikipedia_pageprops_response_buf
    "wikipedia/entity": 32
    * 1024,  # src/wikipedia/RemoteMovieResolver.zig wikipedia_entity_response_buf (scoped wbgetclaims, not a full entity dump)
    "wikipedia/poster_meta": 8
    * 1024,  # RemoteMovieResolver.zig / SearchMovieResolver.zig poster_meta_response_buf_size
    "image/fetch": 2 * 1024 * 1024,  # src/ImageCache.zig fetch_response_buf_size
}


def fetch(url, sleep=0.4):
    """GET a URL with the app's real user agent. Returns (status, body bytes)."""
    req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
    try:
        with urllib.request.urlopen(req, timeout=30) as resp:
            body = resp.read()
            status = resp.status
    except urllib.error.HTTPError as e:
        body = e.read()
        status = e.code
    time.sleep(sleep)
    return status, body


def safe_name(name, limit=80):
    out = []
    for ch in name:
        out.append(ch if (ch.isalnum() or ch in "-_.") else "_")
    return "".join(out)[:limit]


def dump(category, filename, body):
    """Write body under samples/data/<category>/<filename>, return byte size."""
    path = DATA_DIR / category / filename
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "wb") as f:
        f.write(body)
    size = len(body)
    limit = BUFFER_SIZES.get(category)
    flag = ""
    if limit is not None:
        pct = 100 * size / limit
        flag = f" ({pct:.0f}% of {limit // 1024} KiB limit)"
        if size > limit:
            flag += "  !! EXCEEDS BUFFER !!"
    print(f"  [{category}] {filename}: {size} bytes{flag}")
    return size
