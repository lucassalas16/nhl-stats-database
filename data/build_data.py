#!/usr/bin/env python3
"""
Scouting Insight - CIS 420 Phase 2, Part B2: step 2 of 2 (build data.sql).

Reads the JSON cached by fetch_nhl.py and writes data.sql, which loads
the 2023-24 and 2024-25 NHL regular seasons into the schema created by
schema.sql and triggers.sql.

    python3 build_data.py --cache cache --out ../sql/data.sql

The script is deterministic (no randomness, so no seed is needed): the
same cache always produces the same data.sql. It checks the business
rules itself before writing anything, so a data problem is reported here
instead of as a trigger error halfway through loading.

How each table is derived
-------------------------
division           the NHL's four divisions (fixed table below)
arena              every venue that hosted a game; capacity, city and
                   country come from the ARENAS table below, because the
                   API gives only the venue name and city
team               every team that played; home arena = the venue of
                   most of its home games
season             one row per season; start/end = first/last game date
player             every player who dressed (bio from /player/{id}/landing),
                   including backup goalies who dressed but never played:
                   they have roster stints but no statistics.
                   The skater/goalie rows are created by trigger
                   trg_player_ai, so they are not inserted here.
roster_assignment  built from game appearances, as planned in the
                   proposal: consecutive games for the same team form one
                   stint. A stint starts on its first game and ends the
                   day before the player's next stint starts. A player's
                   last stint is left open (end_date NULL) if he played in
                   2024-25; otherwise it ends on his last game.
game               box score: date, teams, venue, final score, outcome
skater_stats       box score: every skater who dressed (shots, +/-, TOI)
goalie_stats       box score: every goalie who played (TOI > 0)
                   (roster stints count every game a player dressed for,
                   including a backup goalie's games on the bench)
goal, assisted_by  play-by-play goal events; shootout attempts excluded
app_user           the application's staff accounts (fixed table below;
                   these people are fictional)

Goal strength comes from the play's situationCode, four digits:
away goalie in net, away skaters, home skaters, home goalie in net.
  EN  the defending team's goalie was not in net
  PP  the scoring team had more skaters (an extra attacker for a pulled
      goalie does not count)
  SH  the scoring team had fewer skaters
  EV  otherwise
"""
import argparse
import datetime as dt
import json
import os
import sys
from collections import Counter, defaultdict

SEASONS = (20232024, 20242025)

# NHL division IDs and the teams in each (unchanged across both seasons;
# Utah took Arizona's place in the Central for 2024-25).
DIVISIONS = {
    17: ("Atlantic", "Eastern", "BOS BUF DET FLA MTL OTT TBL TOR"),
    18: ("Metropolitan", "Eastern", "CAR CBJ NJD NYI NYR PHI PIT WSH"),
    16: ("Central", "Western", "ARI UTA CHI COL DAL MIN NSH STL WPG"),
    15: ("Pacific", "Western", "ANA CGY EDM LAK SJS SEA VAN VGK"),
}

# venue name as the API spells it -> (capacity for hockey, city, country).
# Capacities are published hockey capacities; for the outdoor and
# international games, the hockey configuration used for that game.
# Figures are approximate; for the outdoor and international games the
# capacity is that game's reported attendance.
ARENAS = {
    "Amalie Arena":             (19092, "Tampa", "USA"),
    "Amerant Bank Arena":       (19250, "Sunrise", "USA"),
    "American Airlines Center": (18532, "Dallas", "USA"),
    "Avicii Arena":             (13850, "Stockholm", "Sweden"),
    "Ball Arena":               (18007, "Denver", "USA"),
    "Bridgestone Arena":        (17159, "Nashville", "USA"),
    "Canada Life Centre":       (15225, "Winnipeg", "Canada"),
    "Canadian Tire Centre":     (18652, "Ottawa", "Canada"),
    "Capital One Arena":        (18573, "Washington", "USA"),
    "Centre Bell":              (21105, "Montreal", "Canada"),
    "Climate Pledge Arena":     (17151, "Seattle", "USA"),
    "Commonwealth Stadium":     (55411, "Edmonton", "Canada"),
    "Crypto.com Arena":         (18230, "Los Angeles", "USA"),
    "Delta Center":             (16020, "Salt Lake City", "USA"),
    "Enterprise Center":        (18096, "St. Louis", "USA"),
    "Honda Center":             (17174, "Anaheim", "USA"),
    "KeyBank Center":           (19070, "Buffalo", "USA"),
    "Lenovo Center":            (18680, "Raleigh", "USA"),
    "Little Caesars Arena":     (19515, "Detroit", "USA"),
    "Madison Square Garden":    (18006, "New York", "USA"),
    "MetLife Stadium":          (79690, "East Rutherford", "USA"),
    "Mullett Arena":            (4600, "Tempe", "USA"),
    "Nationwide Arena":         (18144, "Columbus", "USA"),
    "Nokia Arena":              (13455, "Tampere", "Finland"),
    "O2 Czech Republic":        (17000, "Prague", "Czechia"),
    "Ohio Stadium":             (94751, "Columbus", "USA"),
    "PPG Paints Arena":         (18387, "Pittsburgh", "USA"),
    "Prudential Center":        (16514, "Newark", "USA"),
    "Rogers Arena":             (18910, "Vancouver", "Canada"),
    "Rogers Place":             (18347, "Edmonton", "Canada"),
    "SAP Center at San Jose":   (17562, "San Jose", "USA"),
    "Scotiabank Arena":         (18800, "Toronto", "Canada"),
    "Scotiabank Saddledome":    (19289, "Calgary", "Canada"),
    "T-Mobile Arena":           (17500, "Paradise", "USA"),
    "T-Mobile Park":            (47313, "Seattle", "USA"),
    "TD Garden":                (17850, "Boston", "USA"),
    "UBS Arena":                (17113, "Elmont", "USA"),
    "United Center":            (19717, "Chicago", "USA"),
    "Wells Fargo Center":       (19537, "Philadelphia", "USA"),
    "Wrigley Field":            (40933, "Chicago", "USA"),
    "Xcel Energy Center":       (17954, "St. Paul", "USA"),
}

# The same building under another name: PNC Arena became Lenovo Center
# in 2024, and one venue name carries its city.
VENUE_ALIASES = {
    "PNC Arena": "Lenovo Center",
    "Commonwealth Stadium, Edmonton": "Commonwealth Stadium",
}

APP_USERS = [
    # (name, role, team abbreviation or None) -- fictional staff accounts
    ("Dana Reyes", "Administrator", None),
    ("Marcus Whitfield", "Coach", "BOS"),
    ("Elena Kowalczyk", "Pro Scout", "BOS"),
    ("Tomás Lindqvist", "Coach", "NYR"),
    ("Priya Natarajan", "Pro Scout", "NYR"),
    ("Jordan Okafor", "Coach", "TOR"),
    ("Hailey Brandt", "Pro Scout", "EDM"),
    ("Simon Arsenault", "Coach", "COL"),
    ("Grace Yamamoto", "Pro Scout", "VGK"),
]

BATCH = 500


def load(path):
    with open(path) as f:
        return json.load(f)


def secs(mmss):
    m, s = mmss.split(":")
    return int(m) * 60 + int(s)


def sql_str(v):
    if v is None:
        return "NULL"
    if isinstance(v, (int, float)):
        return str(v)
    return "'" + str(v).replace("\\", "\\\\").replace("'", "''") + "'"


def strength(situation, scoring_is_home):
    away_g, away_sk, home_sk, home_g = (int(c) for c in situation)
    if scoring_is_home:
        own_sk, own_g, opp_sk, opp_g = home_sk, home_g, away_sk, away_g
    else:
        own_sk, own_g, opp_sk, opp_g = away_sk, away_g, home_sk, home_g
    if opp_g == 0:
        return "EN"
    # A skater added for a pulled goalie is an extra attacker, not a power play.
    own_eff = own_sk - (1 if own_g == 0 else 0)
    opp_eff = opp_sk - (1 if opp_g == 0 else 0)
    if own_eff > opp_eff:
        return "PP"
    if own_eff < opp_eff:
        return "SH"
    return "EV"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--cache", default="cache")
    ap.add_argument("--out", default=os.path.join(os.path.dirname(__file__), "..", "sql", "data.sql"))
    args = ap.parse_args()

    problems = []

    # ------------------------------------------------------------------
    # Games, teams, venues
    # ------------------------------------------------------------------
    games = []          # dicts, in game_id order
    teams = {}          # team_id -> (name, abbrev)
    home_venues = defaultdict(Counter)
    venue_city = {}
    box_dir = os.path.join(args.cache, "boxscore")
    pbp_dir = os.path.join(args.cache, "pbp")
    for name in sorted(os.listdir(box_dir)):
        if not name.endswith(".json"):
            continue
        box = load(os.path.join(box_dir, name))
        if box.get("gameType") != 2 or box.get("gameState") not in ("OFF", "FINAL"):
            continue
        pbp = load(os.path.join(pbp_dir, name))
        gid = box["id"]
        h, a = box["homeTeam"], box["awayTeam"]
        for t in (h, a):
            place, common = t["placeName"]["default"], t["commonName"]["default"]
            # Utah's common name already carries the place ("Utah Hockey Club").
            full = common if common.startswith(place) else f"{place} {common}"
            teams[t["id"]] = (full, t["abbrev"])
        venue = VENUE_ALIASES.get(box["venue"]["default"], box["venue"]["default"])
        venue_city[venue] = box.get("venueLocation", {}).get("default")
        home_venues[h["id"]][venue] += 1
        games.append({"id": gid, "season": box["season"], "date": box["gameDate"],
                      "home": h["id"], "away": a["id"], "venue": venue,
                      "hs": h["score"], "as": a["score"],
                      "outcome": box["gameOutcome"]["lastPeriodType"],
                      "box": box, "pbp": pbp})
    games.sort(key=lambda g: g["id"])
    if not games:
        sys.exit("No cached games found; run fetch_nhl.py first.")

    unknown = sorted(v for v in venue_city if v not in ARENAS)
    if unknown:
        for v in unknown:
            print(f"  unknown venue: {v!r} ({venue_city[v]})", file=sys.stderr)
        sys.exit("Add the venues above to ARENAS in build_data.py.")

    abbrev_div = {ab: did for did, (_, _, abbrevs) in DIVISIONS.items() for ab in abbrevs.split()}
    arena_ids = {v: i for i, v in enumerate(sorted(ARENAS, key=lambda v: (ARENAS[v][2], ARENAS[v][1], v)), 1)}
    used_venues = {g["venue"] for g in games}
    team_arena = {tid: arena_ids[home_venues[tid].most_common(1)[0][0]] for tid in teams}
    if len(set(team_arena.values())) != len(team_arena):
        problems.append("two teams share a home arena")

    # ------------------------------------------------------------------
    # Stat lines and players
    # ------------------------------------------------------------------
    skater_rows, goalie_rows = [], []
    dressed = {}                       # (game_id, player_id) -> team_id
    appearances = defaultdict(list)    # player_id -> [(date, team_id)]
    goalie_ids, skater_ids = set(), set()
    for g in games:
        stats = g["box"]["playerByGameStats"]
        for side, tid in (("homeTeam", g["home"]), ("awayTeam", g["away"])):
            for group in ("forwards", "defense"):
                for p in stats[side].get(group, []):
                    pid = p["playerId"]
                    skater_ids.add(pid)
                    toi = secs(p.get("toi", "00:00"))
                    skater_rows.append((pid, g["id"], tid, p.get("sog", 0), p.get("plusMinus", 0), toi))
                    dressed[(g["id"], pid)] = tid
                    appearances[pid].append((g["date"], tid))
            for p in stats[side].get("goalies", []):
                pid = p["playerId"]
                goalie_ids.add(pid)
                # A dressed backup is on the roster that day, so he counts
                # toward roster stints, but he gets a stat line only if he
                # actually played.
                appearances[pid].append((g["date"], tid))
                if secs(p.get("toi", "00:00")) == 0:
                    continue
                goalie_rows.append((pid, g["id"], tid, p.get("shotsAgainst", 0), p.get("saves", 0)))
                dressed[(g["id"], pid)] = tid
    both = skater_ids & goalie_ids
    if both:
        problems.append(f"players listed as both skater and goalie: {sorted(both)}")

    players = []
    for pid in sorted(appearances):
        bio = load(os.path.join(args.cache, "player", f"{pid}.json"))
        pos = "G" if pid in goalie_ids else bio.get("position")
        if pos == "G" and pid not in goalie_ids:
            problems.append(f"player {pid} is a goalie in his bio but played as a skater")
        players.append((pid, bio["firstName"]["default"], bio["lastName"]["default"],
                        pos, bio.get("shootsCatches"), bio.get("birthDate")))
        if not bio.get("shootsCatches") or not bio.get("birthDate"):
            problems.append(f"player {pid} is missing shoots or birth date")

    # ------------------------------------------------------------------
    # Roster assignments from appearances
    # ------------------------------------------------------------------
    last_season_start = min(g["date"] for g in games if g["season"] == SEASONS[-1])
    roster_rows = []
    for pid, apps in sorted(appearances.items()):
        apps.sort()
        stints = []                    # [team, first_date, last_date]
        for date, tid in apps:
            if stints and stints[-1][0] == tid:
                stints[-1][2] = date
            else:
                stints.append([tid, date, date])
        for i, (tid, first, last) in enumerate(stints):
            if i + 1 < len(stints):
                nxt = dt.date.fromisoformat(stints[i + 1][1])
                end = (nxt - dt.timedelta(days=1)).isoformat()
            elif last >= last_season_start:
                end = None             # still on this team
            else:
                end = last             # left the league after 2023-24
            roster_rows.append((pid, first, tid, end))

    # ------------------------------------------------------------------
    # Goals and assists from the play-by-play
    # ------------------------------------------------------------------
    goal_rows, assist_rows = [], []
    for g in games:
        n = 0
        seen_times = set()
        for play in g["pbp"]["plays"]:
            if play.get("typeDescKey") != "goal":
                continue
            pd = play["periodDescriptor"]
            if pd.get("periodType") == "SO":
                continue
            d = play["details"]
            scorer = d["scoringPlayerId"]
            team = d.get("eventOwnerTeamId")
            period, t = pd["number"], secs(play["timeInPeriod"])
            n += 1
            if (period, t) in seen_times:
                problems.append(f"game {g['id']}: two goals at period {period} {t}s")
            seen_times.add((period, t))
            if dressed.get((g["id"], scorer)) != team:
                problems.append(f"game {g['id']} goal {n}: scorer {scorer} did not dress for team {team}")
            goal_rows.append((g["id"], n, period, t,
                              strength(play["situationCode"], team == g["home"]), scorer))
            for order, key in ((1, "assist1PlayerId"), (2, "assist2PlayerId")):
                if key in d:
                    if dressed.get((g["id"], d[key])) != team:
                        problems.append(f"game {g['id']} goal {n}: assister {d[key]} not on team {team}")
                    assist_rows.append((g["id"], n, d[key], order))

    # Rule 29: goals per team match the final score (shootout goal excluded).
    per_team = Counter()
    for gid, _, _, _, _, scorer in goal_rows:
        per_team[(gid, dressed[(gid, scorer)])] += 1
    for g in games:
        hs, as_ = g["hs"], g["as"]
        if g["outcome"] == "SO":
            if hs > as_:
                hs -= 1
            else:
                as_ -= 1
        if per_team[(g["id"], g["home"])] != hs or per_team[(g["id"], g["away"])] != as_:
            problems.append(f"game {g['id']}: goals recorded do not match the final score")

    if problems:
        for p in problems[:50]:
            print("  " + p, file=sys.stderr)
        sys.exit(f"{len(problems)} problem(s) found; data.sql was not written.")

    # ------------------------------------------------------------------
    # Write data.sql
    # ------------------------------------------------------------------
    seasons = []
    for s in SEASONS:
        dates = [g["date"] for g in games if g["season"] == s]
        seasons.append((s, min(dates), max(dates)))
    game_rows = [(g["id"], g["date"], g["home"], g["away"], arena_ids[g["venue"]],
                  g["hs"], g["as"], g["outcome"]) for g in games]
    team_by_abbrev = {ab: tid for tid, (_, ab) in teams.items()}
    user_rows = [(name, role, team_by_abbrev[ab] if ab else None) for name, role, ab in APP_USERS]

    with open(args.out, "w", encoding="utf-8") as out:
        out.write(HEADER.format(games=len(game_rows), players=len(players)))
        write(out, "division", "division_id, name, conference",
              [(did, n, c) for did, (n, c, _) in sorted(DIVISIONS.items())])
        write(out, "arena", "arena_id, name, capacity, city, country",
              [(arena_ids[v], v, *ARENAS[v]) for v in sorted(arena_ids, key=arena_ids.get) if v in used_venues])
        write(out, "team", "team_id, name, abbreviation, division_id, arena_id",
              [(tid, n, ab, abbrev_div[ab], team_arena[tid]) for tid, (n, ab) in sorted(teams.items())])
        write(out, "season", "season_id, start_date, end_date", seasons)
        write(out, "player", "player_id, first_name, last_name, position, shoots, birth_date", players)
        write(out, "roster_assignment", "player_id, start_date, team_id, end_date", roster_rows)
        write(out, "game", "game_id, game_date, home_team_id, away_team_id, arena_id, "
                           "home_score, away_score, outcome", game_rows)
        write(out, "skater_stats", "player_id, game_id, team_id, shots, plus_minus, toi_seconds", skater_rows)
        write(out, "goalie_stats", "player_id, game_id, team_id, shots_against, saves", goalie_rows)
        write(out, "goal", "game_id, goal_number, period, time_in_period, strength, scorer_id", goal_rows)
        write(out, "assisted_by", "game_id, goal_number, player_id, assist_order", assist_rows)
        write(out, "app_user", "name, role, team_id", user_rows)
        out.write("COMMIT;\nSET autocommit = 1;\n")

    counts = {"teams": len(teams), "arenas": len(used_venues), "players": len(players),
              "roster_assignment": len(roster_rows), "games": len(game_rows),
              "skater_stats": len(skater_rows), "goalie_stats": len(goalie_rows),
              "goals": len(goal_rows), "assists": len(assist_rows), "app_users": len(user_rows)}
    print(f"wrote {args.out}")
    for k, v in counts.items():
        print(f"  {k:18} {v:>7,}")


HEADER = """\
-- =====================================================================
-- Scouting Insight: CIS 420 Phase 2, Part B2: data.sql
-- Clad Sanon (sanonc207), Lucas Salas (salasld208)
--
-- GENERATED FILE: do not edit by hand. Rebuild it from project/phase2 with
--     python3 data/fetch_nhl.py  --cache data/cache
--     python3 data/build_data.py --cache data/cache --out sql/data.sql
--
-- Real NHL data for the 2023-24 and 2024-25 regular seasons
-- ({games} games, {players} players), from the public NHL web API
-- (api-web.nhle.com). The application users at the end are fictional.
--
-- Run after schema.sql and triggers.sql, from project/phase2:
--     mysql -u root -p < sql/data.sql
-- Rows are inserted in foreign-key order. Do not insert into skater or
-- goalie: trigger trg_player_ai creates those rows from player.position.
-- =====================================================================

USE scouting_insight;
SET NAMES utf8mb4;
SET autocommit = 0;

"""


def write(out, table, cols, rows):
    out.write(f"-- {table}: {len(rows):,} rows\n")
    for i in range(0, len(rows), BATCH):
        chunk = rows[i:i + BATCH]
        out.write(f"INSERT INTO {table} ({cols}) VALUES\n")
        out.write(",\n".join("(" + ", ".join(sql_str(v) for v in r) + ")" for r in chunk))
        out.write(";\n")
    out.write("\n")


if __name__ == "__main__":
    main()
