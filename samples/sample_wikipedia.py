#!/usr/bin/env python3

# Samples the Wikipedia/Wikidata endpoints the app calls for movie lookup:
#   - search/page             (src/wikipedia/Search.zig)
#   - raw article wikitext    (src/wikipedia/util.zig pageUriFromPageId,
#                              used by SearchMovieResolver.zig)
#   - JSON-wrapped revisions  (src/wikipedia/RemoteMovieResolver.zig -
#                              same article, via prop=revisions&format=json)
#   - pageprops (wikibase id) (src/wikipedia/RemoteMovieResolver.zig)
#   - scoped wikidata claim   (src/wikipedia/util.zig wikidataClaimsUri -
#                              action=wbgetclaims, not a full entity dump)
#   - file metadata (poster)  (src/wikipedia/util.zig posterMetaUriFromFilename)
#
# Dumps real responses under samples/data/wikipedia/ to check the fixed-size
# buffers in those files against real-world payload sizes. Movie list is
# deliberately skewed towards heavily-edited franchise/blockbuster articles,
# since those stress the page/entity buffers the hardest (see wiki_samples/
# and the comments in src/wikipedia/util.zig).

import json
import re
import urllib.parse

from sample_common import fetch, dump, safe_name

MOVIES = [
    "Furious 7",
    "Fast & Furious 6",
    "2 Fast 2 Furious",
    "The Fast and the Furious (2001 film)",
    "The Fast and the Furious: Tokyo Drift",
    "Fast & Furious (2009 film)",
    "Hobbs & Shaw",
    "Oppenheimer (film)",
    "Spider-Man: Across the Spider-Verse",
    "Avengers: Endgame",
    "Avatar (2009 film)",
    "Titanic (1997 film)",
    "The Dark Knight",
    "Barbie (film)",
    "Top Gun: Maverick",
    "Inception",
    "The Lord of the Rings: The Fellowship of the Ring",
    "Jurassic Park",
    "Spider-Man: No Way Home",
    "Deadpool & Wolverine",
]

# Short/ambiguous queries that return the widest result sets, to stress the
# search buffer independent of any specific movie.
EXTRA_SEARCH_QUERIES = ["man", "star", "fast", "love", "a"]


def search(query):
    query_string = urllib.parse.urlencode({"q": query, "limit": "10"})
    url = f"https://en.wikipedia.org/w/rest.php/v1/search/page?{query_string}"
    status, body = fetch(url)
    if status != 200:
        print(f"  search {query!r}: HTTP {status}")
        return
    dump("wikipedia/search", safe_name(query) + ".json", body)


def fetch_page(title):
    query_string = urllib.parse.urlencode({"title": title, "action": "raw"})
    url = f"https://en.wikipedia.org/w/index.php?{query_string}"
    status, body = fetch(url)
    if status != 200:
        print(f"  page {title!r}: HTTP {status}")
        return None
    dump("wikipedia/page", safe_name(title) + ".txt", body)
    return body.decode("utf-8", errors="replace")


def fetch_page_json(title):
    # Same article as fetch_page(), but through the JSON-wrapped revisions
    # API RemoteMovieResolver.zig actually uses - the JSON envelope and
    # escaping overhead on top of the same wikitext is why that resolver
    # sizes its buffer larger than the plain action=raw one above.
    query_string = urllib.parse.urlencode(
        {
            "action": "query",
            "prop": "revisions",
            "format": "json",
            "formatversion": "2",
            "rvslots": "*",
            "rvprop": "content",
            "rvlimit": "1",
            "titles": title,
        }
    )
    url = f"https://en.wikipedia.org/w/api.php?{query_string}"
    status, body = fetch(url)
    if status != 200:
        print(f"  page_json {title!r}: HTTP {status}")
        return
    dump("wikipedia/page_json", safe_name(title) + ".json", body)


def extract_poster_filename(wikitext):
    idx = wikitext.find("{{Infobox film")
    if idx == -1:
        return None
    m = re.search(r"\|\s*image\s*=\s*([^\n|]+)", wikitext[idx:])
    if not m:
        return None
    return m.group(1).strip()


def fetch_pageprops(title):
    query_string = urllib.parse.urlencode(
        {"action": "query", "format": "json", "prop": "pageprops", "titles": title}
    )
    url = f"https://en.wikipedia.org/w/api.php?{query_string}"
    status, body = fetch(url)
    if status != 200:
        print(f"  pageprops {title!r}: HTTP {status}")
        return None
    dump("wikipedia/pageprops", safe_name(title) + ".json", body)
    try:
        pages = json.loads(body)["query"]["pages"]
        for page in pages.values():
            wikibase_id = page.get("pageprops", {}).get("wikibase_item")
            if wikibase_id:
                return wikibase_id
    except (KeyError, json.JSONDecodeError):
        pass
    return None


def fetch_entity(qid, title):
    # Matches src/wikipedia/util.zig wikidataClaimsUri: a server-side-scoped
    # action=wbgetclaims request for just the IMDb id claim (P345), not a
    # full Special:EntityData entity dump.
    query_string = urllib.parse.urlencode(
        {
            "action": "wbgetclaims",
            "property": "P345",
            "entity": qid,
            "format": "json",
        }
    )
    url = f"https://www.wikidata.org/w/api.php?{query_string}"
    status, body = fetch(url)
    if status != 200:
        print(f"  entity {qid}: HTTP {status}")
        return
    dump("wikipedia/entity", f"{qid}_{safe_name(title)}.json", body)


def fetch_poster_meta(filename, title):
    wiki_filename = filename.replace(" ", "_")
    url = "https://en.wikipedia.org/w/rest.php/v1/file/" + urllib.parse.quote(
        wiki_filename
    )
    status, body = fetch(url)
    if status != 200:
        print(f"  poster_meta {filename!r}: HTTP {status}")
        return
    dump("wikipedia/poster_meta", safe_name(title) + ".json", body)


def main():
    for title in MOVIES:
        print(f"{title}:")

        search(title)

        wikitext = fetch_page(title)
        fetch_page_json(title)
        if wikitext is None:
            continue

        poster_filename = extract_poster_filename(wikitext)
        if poster_filename:
            fetch_poster_meta(poster_filename, title)
        else:
            print("  no poster filename found in infobox")

        wikibase_id = fetch_pageprops(title)
        if wikibase_id:
            print(f"  resolved wikibase id={wikibase_id}")
            fetch_entity(wikibase_id, title)
        else:
            print("  no wikibase id found")

    print("extra search-only queries:")
    for query in EXTRA_SEARCH_QUERIES:
        print(f"{query!r}:")
        search(query)


if __name__ == "__main__":
    main()
