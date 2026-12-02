#!/usr/bin/env python3

# Samples actual poster/thumbnail image bytes from the URLs discovered by
# sample_tvmaze.py / sample_wikipedia.py, to check the shared image fetch
# buffer in src/ImageCache.zig (fetch_response_buf_size) against real poster
# art sizes. Run the other two sample_*.py scripts first.

import json

from sample_common import fetch, dump, safe_name, DATA_DIR


def sample_tvmaze_images():
    show_dir = DATA_DIR / "tvmaze" / "show"
    if not show_dir.exists():
        print("no tvmaze/show samples found, run sample_tvmaze.py first")
        return
    for path in sorted(show_dir.glob("*.json")):
        data = json.loads(path.read_text())
        image = (data.get("image") or {}).get("medium")
        if not image:
            continue
        status, body = fetch(image)
        if status != 200:
            print(f"  {path.stem}: HTTP {status}")
            continue
        dump("image/fetch", "tvmaze_" + safe_name(path.stem) + ".img", body)


def sample_wikipedia_images():
    poster_dir = DATA_DIR / "wikipedia" / "poster_meta"
    if not poster_dir.exists():
        print("no wikipedia/poster_meta samples found, run sample_wikipedia.py first")
        return
    for path in sorted(poster_dir.glob("*.json")):
        data = json.loads(path.read_text())
        url = (data.get("preferred") or {}).get("url")
        if not url:
            continue
        if url.startswith("//"):
            url = "https:" + url
        status, body = fetch(url)
        if status != 200:
            print(f"  {path.stem}: HTTP {status}")
            continue
        dump("image/fetch", "wikipedia_" + safe_name(path.stem) + ".img", body)


def main():
    print("tvmaze images:")
    sample_tvmaze_images()
    print("wikipedia images:")
    sample_wikipedia_images()


if __name__ == "__main__":
    main()
