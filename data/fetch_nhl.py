#!/usr/bin/env python3
"""
Scouting Insight - CIS 420 Phase 2, Part B2: step 1 of 2 (download).

Downloads the raw NHL data that build_data.py turns into data.sql:
  * the box score and play-by-play of every regular-season game of
    2023-24 and 2024-25 (game IDs SSSS020001 .. SSSS021312), and
  * the biography (full name, birth date, shooting side) of every
    player who appears in those games.

Source: the public NHL web API, https://api-web.nhle.com/v1
(documented at https://github.com/Zmalski/NHL-API-Reference).

Each response is cached as a JSON file, so the script can be stopped and
re-run; it only downloads what is missing. No API key is needed.

    python3 fetch_nhl.py --cache cache
"""
import argparse
import json
import os
import ssl
import sys
import time
import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor

API = "https://api-web.nhle.com/v1"
SEASONS = (20232024, 20242025)
GAMES_PER_SEASON = 1312
HEADERS = {"User-Agent": "Mozilla/5.0 (CIS420 course project data loader)"}


def ssl_context():
    """Certificates for HTTPS. The python.org installer on macOS ships
    without them, so fall back to certifi or the system bundle."""
    try:
        import certifi
        return ssl.create_default_context(cafile=certifi.where())
    except ImportError:
        pass
    for bundle in ("/etc/ssl/cert.pem", "/etc/ssl/certs/ca-certificates.crt"):
        if os.path.exists(bundle):
            return ssl.create_default_context(cafile=bundle)
    return ssl.create_default_context()


SSL = ssl_context()


def fetch(url, path, tries=6):
    """Download url to path unless it is already cached. Returns True on success."""
    if os.path.exists(path) and os.path.getsize(path) > 0:
        return True
    error = None
    for attempt in range(tries):
        try:
            req = urllib.request.Request(url, headers=HEADERS)
            with urllib.request.urlopen(req, timeout=30, context=SSL) as r:
                data = r.read()
            json.loads(data)  # refuse to cache anything that is not JSON
            tmp = path + ".part"
            with open(tmp, "wb") as f:
                f.write(data)
            os.replace(tmp, path)
            return True
        except urllib.error.HTTPError as e:
            if e.code == 404:
                return False
            error = e
            time.sleep(2 ** attempt)
        except Exception as e:
            error = e
            time.sleep(2 ** attempt)
    print(f"FAILED after {tries} tries: {url}: {error}", file=sys.stderr)
    return False


def game_ids():
    for season in SEASONS:
        start_year = season // 10000
        for n in range(1, GAMES_PER_SEASON + 1):
            yield start_year * 1000000 + 20000 + n   # e.g. 2024020001


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--cache", default="cache", help="directory for the downloaded JSON")
    ap.add_argument("--workers", type=int, default=6)
    args = ap.parse_args()
    for sub in ("boxscore", "pbp", "player"):
        os.makedirs(os.path.join(args.cache, sub), exist_ok=True)

    # 1. Games: box score and play-by-play.
    jobs = []
    for gid in game_ids():
        jobs.append((f"{API}/gamecenter/{gid}/boxscore",
                     os.path.join(args.cache, "boxscore", f"{gid}.json")))
        jobs.append((f"{API}/gamecenter/{gid}/play-by-play",
                     os.path.join(args.cache, "pbp", f"{gid}.json")))
    run(jobs, args.workers, "games")

    # 2. Players: every player who dressed in a cached game.
    players = set()
    box_dir = os.path.join(args.cache, "boxscore")
    for name in os.listdir(box_dir):
        if not name.endswith(".json"):
            continue
        with open(os.path.join(box_dir, name)) as f:
            box = json.load(f)
        for side in ("homeTeam", "awayTeam"):
            for group in box.get("playerByGameStats", {}).get(side, {}).values():
                for p in group:
                    players.add(p["playerId"])
    jobs = [(f"{API}/player/{pid}/landing",
             os.path.join(args.cache, "player", f"{pid}.json")) for pid in sorted(players)]
    run(jobs, args.workers, "players")


def run(jobs, workers, label):
    done = 0
    failed = 0
    with ThreadPoolExecutor(max_workers=workers) as pool:
        for ok in pool.map(lambda j: fetch(*j), jobs):
            done += 1
            failed += not ok
            if done % 500 == 0 or done == len(jobs):
                print(f"{label}: {done}/{len(jobs)} ({failed} missing)", flush=True)


if __name__ == "__main__":
    main()
