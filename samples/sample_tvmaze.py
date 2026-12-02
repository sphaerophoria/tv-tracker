#!/usr/bin/env python3

# Samples the three TvMaze endpoints the app calls (search/shows,
# shows/{id}, shows/{id}/episodes) and dumps real responses under
# samples/data/tvmaze/, to check the fixed-size buffers in src/tv_maze.zig
# against real-world payload sizes.
#
# Show list is deliberately skewed towards long-running / soap-opera-style
# shows, since those are the ones that stress the episodes buffer (see the
# "Supernatural overflowed the previous 256 KiB buffer" comment in
# src/tv_maze.zig).

import json
import urllib.parse

from sample_common import fetch, dump, safe_name

SHOWS = [
    "Supernatural",
    "Grey's Anatomy",
    "The Simpsons",
    "Law & Order: Special Victims Unit",
    "General Hospital",
    "Days of Our Lives",
    "One Piece",
    "Pokemon",
    "NCIS",
    "Doctor Who",
    "Breaking Bad",
    "Rick and Morty",
    "Arcane",
]

# Single/short ambiguous queries tend to return the widest result sets,
# good for stressing the search buffer independent of any specific show.
EXTRA_SEARCH_QUERIES = ["a", "the", "man", "love", "house", "star"]


def search(query):
    url = "https://api.tvmaze.com/search/shows?q=" + urllib.parse.quote(query)
    status, body = fetch(url)
    if status != 200:
        print(f"  search {query!r}: HTTP {status}")
        return None
    dump("tvmaze/search", safe_name(query) + ".json", body)
    return json.loads(body)


def show_and_episodes(show_id, label):
    status, body = fetch(f"https://api.tvmaze.com/shows/{show_id}")
    if status == 200:
        dump("tvmaze/show", f"{show_id}_{safe_name(label)}.json", body)
    else:
        print(f"  show {show_id}: HTTP {status}")

    status, body = fetch(f"https://api.tvmaze.com/shows/{show_id}/episodes")
    if status == 200:
        dump("tvmaze/episodes", f"{show_id}_{safe_name(label)}.json", body)
    else:
        print(f"  episodes {show_id}: HTTP {status}")


def main():
    for name in SHOWS:
        print(f"{name}:")
        results = search(name)
        if not results:
            print("  no search results, skipping show/episodes fetch")
            continue
        top = results[0]["show"]
        print(f"  resolved to id={top['id']} name={top['name']!r}")
        show_and_episodes(top["id"], top["name"])

    print("extra search-only queries:")
    for query in EXTRA_SEARCH_QUERIES:
        print(f"{query!r}:")
        search(query)


if __name__ == "__main__":
    main()
