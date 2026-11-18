-- =====================================================================
-- Scouting Insight: An NHL Player and Team Performance Database
-- CIS 420 Phase 2, Part B1: schema.sql
-- Clad Sanon (sanonc207), Lucas Salas (salasld208)
--
-- Target DBMS: MySQL Community Server 26.7.0 (InnoDB), the version named
-- in our proposal and the one these scripts were tested on. Any MySQL
-- 8.0.16 or later should also work (CHECK constraints are enforced from
-- 8.0.16 on).
--
-- Run order:  schema.sql  ->  triggers.sql  ->  data.sql  ->  queries.sql
-- This script can be re-run: it drops every view and table first.
--
-- "Rule n" in the comments refers to the business-rules table in
-- section 5 of design.pdf. Rules 1-36 come from that table; Rules 37-42
-- were added during implementation and are listed here so the table can
-- be kept in step:
--   37  A season ends after it starts, and its ID has the NHL form
--       YYYY(YYYY+1) with the start date in the first year.
--       -> CHECK ck_season_dates, ck_season_id_format
--   38  Seasons never overlap, so every date belongs to at most one season.
--       -> trigger trg_season_bi / trg_season_bu
--   39  A game cannot end tied, and an OT or shootout game is won by
--       exactly one goal.  -> CHECK ck_game_no_tie, ck_game_ot_margin
--   40  Only regular-season games are stored (NHL game-type code 02).
--       -> CHECK ck_game_regular_season
--   41  A stat line's team must be one of the two teams in that game.
--       -> trigger trg_sstats_* / trg_gstats_* (check_stat_line)
--   42  A team plays at most one game per day, home or away.
--       -> UNIQUE uq_game_home_date, uq_game_away_date, plus trigger
--          trg_game_bi / trg_game_bu (check_team_once_per_day)
--
-- Referential actions. MySQL's default is NO ACTION (behaves as
-- RESTRICT). Every foreign key states its action explicitly anyway,
-- with a one-line reason. NHL identifiers never change, so ON UPDATE
-- is RESTRICT everywhere except where a renumbering must carry over.
-- =====================================================================

CREATE DATABASE IF NOT EXISTS scouting_insight
  CHARACTER SET utf8mb4 COLLATE utf8mb4_0900_ai_ci;
USE scouting_insight;

-- ---------------------------------------------------------------------
-- Drop views, then tables in an order that respects foreign keys
-- (referencing tables before the tables they reference).
-- ---------------------------------------------------------------------
DROP VIEW IF EXISTS standings;
DROP VIEW IF EXISTS team_game_result;
DROP VIEW IF EXISTS skater_game_line;
DROP VIEW IF EXISTS player_detail;

DROP TABLE IF EXISTS assisted_by;
DROP TABLE IF EXISTS goal;
DROP TABLE IF EXISTS skater_stats;
DROP TABLE IF EXISTS goalie_stats;
DROP TABLE IF EXISTS roster_assignment;
DROP TABLE IF EXISTS app_user;
DROP TABLE IF EXISTS game;
DROP TABLE IF EXISTS skater;
DROP TABLE IF EXISTS goalie;
DROP TABLE IF EXISTS player;
DROP TABLE IF EXISTS season;
DROP TABLE IF EXISTS team;
DROP TABLE IF EXISTS arena;
DROP TABLE IF EXISTS division;

-- ---------------------------------------------------------------------
-- division(division_id, name, conference)
-- ---------------------------------------------------------------------
CREATE TABLE division (
  division_id  INT          NOT NULL,
  name         VARCHAR(20)  NOT NULL,
  conference   VARCHAR(10)  NOT NULL,
  PRIMARY KEY (division_id),
  CONSTRAINT uq_division_name UNIQUE (name),                 -- alternate key {name}
  CONSTRAINT ck_division_conference
    CHECK (conference IN ('Eastern', 'Western'))             -- the NHL has two conferences
) ENGINE = InnoDB;

-- ---------------------------------------------------------------------
-- arena(arena_id, name, capacity, city, country)
-- ---------------------------------------------------------------------
CREATE TABLE arena (
  arena_id   INT           NOT NULL,
  name       VARCHAR(60)   NOT NULL,
  capacity   INT           NOT NULL,
  city       VARCHAR(40)   NOT NULL,
  country    VARCHAR(40)   NOT NULL DEFAULT 'USA',             -- most NHL arenas are in the US
  PRIMARY KEY (arena_id),
  CONSTRAINT ck_arena_capacity
    CHECK (capacity BETWEEN 1000 AND 100000)                   -- Rule 19: no impossible values
) ENGINE = InnoDB;

-- ---------------------------------------------------------------------
-- team(team_id, name, abbreviation, division_id, arena_id)
-- ---------------------------------------------------------------------
CREATE TABLE team (
  team_id       INT          NOT NULL,
  name          VARCHAR(40)  NOT NULL,
  abbreviation  CHAR(3)      NOT NULL,
  division_id   INT          NOT NULL,                         -- Rule 6: total participation in in_division
  arena_id      INT          NOT NULL,                         -- Rule 6: total participation in home_arena
  PRIMARY KEY (team_id),
  CONSTRAINT uq_team_name   UNIQUE (name),                     -- alternate key {name}
  CONSTRAINT uq_team_abbrev UNIQUE (abbreviation),             -- alternate key {abbreviation}
  CONSTRAINT uq_team_arena  UNIQUE (arena_id),                 -- Rule 7: home_arena is one-to-one
  CONSTRAINT fk_team_division FOREIGN KEY (division_id)
    REFERENCES division (division_id)
    ON DELETE RESTRICT       -- Rule 35: a division with teams cannot disappear
    ON UPDATE RESTRICT,      -- identifiers are fixed
  CONSTRAINT fk_team_arena FOREIGN KEY (arena_id)
    REFERENCES arena (arena_id)
    ON DELETE RESTRICT       -- Rule 35: a team must always have a home arena
    ON UPDATE RESTRICT       -- identifiers are fixed
) ENGINE = InnoDB;

-- ---------------------------------------------------------------------
-- season(season_id, start_date, end_date)
-- season_id uses the NHL format, e.g. 20242025.
-- ---------------------------------------------------------------------
CREATE TABLE season (
  season_id   INT   NOT NULL,
  start_date  DATE  NOT NULL,
  end_date    DATE  NOT NULL,
  PRIMARY KEY (season_id),                                     -- Rule 4
  CONSTRAINT uq_season_start UNIQUE (start_date),              -- alternate key {start_date}
  CONSTRAINT uq_season_end   UNIQUE (end_date),                -- alternate key {end_date}
  CONSTRAINT ck_season_dates
    CHECK (end_date > start_date),                             -- Rule 37: a season ends after it starts
  CONSTRAINT ck_season_id_format
    CHECK (season_id DIV 10000 + 1 = season_id MOD 10000       -- Rule 37: e.g. 2024 -> 2025
           AND YEAR(start_date) = season_id DIV 10000)         -- and it starts in its first year
  -- Rule 38 (seasons never overlap) needs a trigger: see triggers.sql.
) ENGINE = InnoDB;

-- ---------------------------------------------------------------------
-- player(player_id, first_name, last_name, position, shoots, birth_date)
-- position uses NHL codes: C, L (left wing), R (right wing), D, G.
-- ---------------------------------------------------------------------
CREATE TABLE player (
  player_id   INT          NOT NULL,
  first_name  VARCHAR(40)  NOT NULL,                           -- Rule 16
  last_name   VARCHAR(40)  NOT NULL,                           -- Rule 16
  position    CHAR(1)      NOT NULL,                           -- Rule 16
  shoots      CHAR(1)      NOT NULL,                           -- Rule 16: shoots (skaters) or catches (goalies)
  birth_date  DATE         NOT NULL,                           -- Rule 16
  PRIMARY KEY (player_id),                                     -- Rule 2
  CONSTRAINT ck_player_position
    CHECK (position IN ('C', 'L', 'R', 'D', 'G')),             -- Rule 17
  CONSTRAINT ck_player_shoots
    CHECK (shoots IN ('L', 'R')),                              -- Rule 16
  CONSTRAINT ck_player_birth_date
    CHECK (birth_date >= '1950-01-01')                         -- Rule 19: no impossible values
) ENGINE = InnoDB;

-- ---------------------------------------------------------------------
-- Specialization of player (total, disjoint).
-- skater(player_id), goalie(player_id)
-- Rows are created automatically by a trigger on player (triggers.sql),
-- which is what makes the specialization total and disjoint (Rule 28).
-- ---------------------------------------------------------------------
CREATE TABLE skater (
  player_id  INT  NOT NULL,
  PRIMARY KEY (player_id),
  CONSTRAINT fk_skater_player FOREIGN KEY (player_id)
    REFERENCES player (player_id)
    ON DELETE CASCADE        -- the subtype row is part of the player; it goes with it
    ON UPDATE RESTRICT       -- identifiers are fixed
) ENGINE = InnoDB;

CREATE TABLE goalie (
  player_id  INT  NOT NULL,
  PRIMARY KEY (player_id),
  CONSTRAINT fk_goalie_player FOREIGN KEY (player_id)
    REFERENCES player (player_id)
    ON DELETE CASCADE        -- the subtype row is part of the player; it goes with it
    ON UPDATE RESTRICT       -- identifiers are fixed
) ENGINE = InnoDB;

-- ---------------------------------------------------------------------
-- game(game_id, game_date, home_team_id, away_team_id, arena_id,
--      home_score, away_score, outcome)
-- The final score includes the goal credited to a shootout winner.
-- A game's season is found from its date (no season_id: see design).
-- ---------------------------------------------------------------------
CREATE TABLE game (
  game_id       INT         NOT NULL,
  game_date     DATE        NOT NULL,                          -- Rule 18
  home_team_id  INT         NOT NULL,                          -- Rule 8
  away_team_id  INT         NOT NULL,                          -- Rule 8
  arena_id      INT         NOT NULL,
  home_score    TINYINT     NOT NULL,                          -- Rule 18
  away_score    TINYINT     NOT NULL,                          -- Rule 18
  outcome       VARCHAR(3)  NOT NULL DEFAULT 'REG',            -- Rule 18: most games end in regulation
  PRIMARY KEY (game_id),                                       -- Rule 3
  CONSTRAINT uq_game_home_date  UNIQUE (home_team_id, game_date),  -- Rule 42: a team plays at most once a day
  CONSTRAINT uq_game_away_date  UNIQUE (away_team_id, game_date),  -- Rule 42 (home-vs-away clash: trigger)
  CONSTRAINT uq_game_arena_date UNIQUE (arena_id, game_date),      -- one NHL game per arena per day
  CONSTRAINT ck_game_teams
    CHECK (home_team_id <> away_team_id),                      -- Rule 9
  CONSTRAINT ck_game_scores
    CHECK (home_score >= 0 AND away_score >= 0),               -- Rule 19
  CONSTRAINT ck_game_outcome
    CHECK (outcome IN ('REG', 'OT', 'SO')),                    -- Rule 18
  CONSTRAINT ck_game_no_tie
    CHECK (home_score <> away_score),                          -- Rule 39: NHL games cannot end tied
  CONSTRAINT ck_game_ot_margin
    CHECK (outcome = 'REG' OR ABS(home_score - away_score) = 1), -- Rule 39: OT and SO games are won by one
  CONSTRAINT ck_game_regular_season
    CHECK ((game_id DIV 10000) MOD 100 = 2),                   -- Rule 40: NHL type code 02 = regular season
  CONSTRAINT fk_game_home FOREIGN KEY (home_team_id)
    REFERENCES team (team_id)
    ON DELETE RESTRICT       -- Rule 35: a team that has played cannot be deleted
    ON UPDATE RESTRICT,      -- identifiers are fixed (CHECK ck_game_teams also requires it)
  CONSTRAINT fk_game_away FOREIGN KEY (away_team_id)
    REFERENCES team (team_id)
    ON DELETE RESTRICT       -- Rule 35: a team that has played cannot be deleted
    ON UPDATE RESTRICT,      -- identifiers are fixed (CHECK ck_game_teams also requires it)
  CONSTRAINT fk_game_arena FOREIGN KEY (arena_id)
    REFERENCES arena (arena_id)
    ON DELETE RESTRICT       -- Rule 35: an arena that hosted games cannot be deleted
    ON UPDATE RESTRICT       -- identifiers are fixed
  -- Rule 5 (a game falls within an existing season) and Rule 42 (a team
  -- home in one game and away in another on the same day) need a
  -- trigger: see triggers.sql.
) ENGINE = InnoDB;

-- ---------------------------------------------------------------------
-- roster_assignment(player_id, start_date, team_id, end_date)
-- Weak entity owned by player; discriminator start_date.
-- end_date is NULL while the assignment is current.
-- ---------------------------------------------------------------------
CREATE TABLE roster_assignment (
  player_id   INT   NOT NULL,
  start_date  DATE  NOT NULL,
  team_id     INT   NOT NULL,
  end_date    DATE      NULL DEFAULT NULL,                     -- NULL = current assignment
  PRIMARY KEY (player_id, start_date),                         -- Rule 11
  CONSTRAINT ck_roster_dates
    CHECK (end_date IS NULL OR end_date >= start_date),        -- Rule 25
  CONSTRAINT fk_roster_player FOREIGN KEY (player_id)
    REFERENCES player (player_id)
    ON DELETE CASCADE        -- weak entity: its stints exist only with their owner
    ON UPDATE RESTRICT,      -- identifiers are fixed
  CONSTRAINT fk_roster_team FOREIGN KEY (team_id)
    REFERENCES team (team_id)
    ON DELETE RESTRICT       -- Rule 35: keep roster history for every team
    ON UPDATE RESTRICT       -- identifiers are fixed
  -- Rule 26 (no overlapping assignments) needs a trigger: see triggers.sql.
) ENGINE = InnoDB;

-- ---------------------------------------------------------------------
-- skater_stats(player_id, game_id, team_id, shots, plus_minus, toi_seconds)
-- Goals and assists are derived from goal / assisted_by (Rule 32).
-- ---------------------------------------------------------------------
CREATE TABLE skater_stats (
  player_id    INT       NOT NULL,
  game_id      INT       NOT NULL,
  team_id      INT       NOT NULL,
  shots        SMALLINT  NOT NULL DEFAULT 0,
  plus_minus   SMALLINT  NOT NULL DEFAULT 0,
  toi_seconds  SMALLINT  NOT NULL DEFAULT 0,
  PRIMARY KEY (player_id, game_id),                            -- Rule 12
  CONSTRAINT ck_skater_shots
    CHECK (shots >= 0),                                        -- Rule 19
  CONSTRAINT ck_skater_plus_minus
    CHECK (plus_minus BETWEEN -15 AND 15),                     -- Rule 19: no impossible values
  CONSTRAINT ck_skater_toi
    CHECK (toi_seconds BETWEEN 0 AND 3900),                    -- Rule 21: a regular-season game lasts at most 65:00
  CONSTRAINT fk_sstats_skater FOREIGN KEY (player_id)
    REFERENCES skater (player_id)                              -- Rule 13/28: only skaters
    ON DELETE RESTRICT       -- Rule 35: a player with games cannot be deleted
    ON UPDATE RESTRICT,      -- identifiers are fixed
  CONSTRAINT fk_sstats_game FOREIGN KEY (game_id)
    REFERENCES game (game_id)
    ON DELETE RESTRICT       -- Rule 35: games are deleted only through delete_game()
    ON UPDATE RESTRICT,      -- identifiers are fixed
  CONSTRAINT fk_sstats_team FOREIGN KEY (team_id)
    REFERENCES team (team_id)
    ON DELETE RESTRICT       -- Rule 35
    ON UPDATE RESTRICT       -- identifiers are fixed
  -- Rule 27 (player was on that team on the game date) needs a trigger.
) ENGINE = InnoDB;

-- ---------------------------------------------------------------------
-- goalie_stats(player_id, game_id, team_id, shots_against, saves)
-- Goals against and save percentage are derived.
-- ---------------------------------------------------------------------
CREATE TABLE goalie_stats (
  player_id      INT       NOT NULL,
  game_id        INT       NOT NULL,
  team_id        INT       NOT NULL,
  shots_against  SMALLINT  NOT NULL DEFAULT 0,
  saves          SMALLINT  NOT NULL DEFAULT 0,
  PRIMARY KEY (player_id, game_id),                            -- Rule 12
  CONSTRAINT ck_goalie_nonneg
    CHECK (shots_against >= 0 AND saves >= 0),                 -- Rule 19
  CONSTRAINT ck_goalie_saves
    CHECK (saves <= shots_against),                            -- Rule 20
  CONSTRAINT fk_gstats_goalie FOREIGN KEY (player_id)
    REFERENCES goalie (player_id)                              -- Rule 13/28: only goalies
    ON DELETE RESTRICT       -- Rule 35: a player with games cannot be deleted
    ON UPDATE RESTRICT,      -- identifiers are fixed
  CONSTRAINT fk_gstats_game FOREIGN KEY (game_id)
    REFERENCES game (game_id)
    ON DELETE RESTRICT       -- Rule 35: games are deleted only through delete_game()
    ON UPDATE RESTRICT,      -- identifiers are fixed
  CONSTRAINT fk_gstats_team FOREIGN KEY (team_id)
    REFERENCES team (team_id)
    ON DELETE RESTRICT       -- Rule 35
    ON UPDATE RESTRICT       -- identifiers are fixed
) ENGINE = InnoDB;

-- ---------------------------------------------------------------------
-- goal(game_id, goal_number, period, time_in_period, strength, scorer_id)
-- Weak entity owned by game; discriminator goal_number.
-- time_in_period is seconds elapsed in the period. Period 4 = overtime.
-- Shootout attempts are not goals. The scoring team is derived from the
-- scorer's stats row for the game.
-- ---------------------------------------------------------------------
CREATE TABLE goal (
  game_id         INT         NOT NULL,
  goal_number     TINYINT     NOT NULL,
  period          TINYINT     NOT NULL,                        -- Rule 22
  time_in_period  SMALLINT    NOT NULL,                        -- Rule 22
  strength        VARCHAR(2)  NOT NULL DEFAULT 'EV',           -- Rule 22: most goals are even strength
  scorer_id       INT         NOT NULL,
  PRIMARY KEY (game_id, goal_number),                          -- Rule 15
  CONSTRAINT uq_goal_time UNIQUE (game_id, period, time_in_period), -- alternate key: the clock stops on a goal
  CONSTRAINT ck_goal_number
    CHECK (goal_number >= 1),                                  -- Rule 22
  CONSTRAINT ck_goal_period
    CHECK (period BETWEEN 1 AND 4),                            -- Rule 22: three periods plus overtime
  CONSTRAINT ck_goal_time
    CHECK (time_in_period BETWEEN 0 AND 1200
           AND (period < 4 OR time_in_period <= 300)),         -- Rule 22: 20:00 periods, 5:00 overtime
  CONSTRAINT ck_goal_strength
    CHECK (strength IN ('EV', 'PP', 'SH', 'EN')),              -- Rule 22
  CONSTRAINT fk_goal_game FOREIGN KEY (game_id)
    REFERENCES game (game_id)
    ON DELETE RESTRICT       -- Rule 35: games are deleted only through delete_game()
    ON UPDATE RESTRICT,      -- identifiers are fixed
  CONSTRAINT fk_goal_scorer FOREIGN KEY (scorer_id)
    REFERENCES player (player_id)
    ON DELETE RESTRICT       -- Rule 35: a player who scored cannot be deleted
    ON UPDATE RESTRICT       -- identifiers are fixed
  -- Rule 30 (scorer dressed for the game) needs a trigger.
) ENGINE = InnoDB;

-- ---------------------------------------------------------------------
-- assisted_by(game_id, goal_number, player_id, assist_order)
-- Many-to-many between goal and player; assist_order 1 = primary.
-- ---------------------------------------------------------------------
CREATE TABLE assisted_by (
  game_id       INT      NOT NULL,
  goal_number   TINYINT  NOT NULL,
  player_id     INT      NOT NULL,
  assist_order  TINYINT  NOT NULL DEFAULT 1,
  PRIMARY KEY (game_id, goal_number, player_id),
  CONSTRAINT uq_assist_order UNIQUE (game_id, goal_number, assist_order), -- Rule 23: one primary, one secondary
  CONSTRAINT ck_assist_order
    CHECK (assist_order IN (1, 2)),                            -- Rule 23: at most two assists
  CONSTRAINT fk_assist_goal FOREIGN KEY (game_id, goal_number)
    REFERENCES goal (game_id, goal_number)
    ON DELETE CASCADE        -- assists belong to their goal; a removed goal takes them along
    ON UPDATE CASCADE,       -- a corrected goal_number carries over to its assists
  CONSTRAINT fk_assist_player FOREIGN KEY (player_id)
    REFERENCES player (player_id)
    ON DELETE RESTRICT       -- Rule 35: a player with assists cannot be deleted
    ON UPDATE RESTRICT       -- identifiers are fixed
  -- Rules 24 and 30 (not the scorer, same team, dressed) need a trigger.
) ENGINE = InnoDB;

-- ---------------------------------------------------------------------
-- app_user(user_id, name, role, team_id)
-- team_id is NULL exactly for the administrator.
-- ---------------------------------------------------------------------
CREATE TABLE app_user (
  user_id  INT          NOT NULL AUTO_INCREMENT,
  name     VARCHAR(60)  NOT NULL,
  role     VARCHAR(15)  NOT NULL,
  team_id  INT              NULL DEFAULT NULL,
  PRIMARY KEY (user_id),
  CONSTRAINT ck_user_role
    CHECK (role IN ('Administrator', 'Pro Scout', 'Coach')),   -- Rule 36
  CONSTRAINT ck_user_team
    CHECK ((role = 'Administrator') = (team_id IS NULL)),      -- Rule 36: only the administrator has no team
  CONSTRAINT fk_user_team FOREIGN KEY (team_id)
    REFERENCES team (team_id)
    ON DELETE RESTRICT       -- a team with staff accounts cannot be deleted (SET NULL would break ck_user_team)
    ON UPDATE RESTRICT       -- identifiers are fixed
) ENGINE = InnoDB;

-- =====================================================================
-- Views for derived data (Rules 31 and 32): standings, points and age
-- are computed, never stored.
-- =====================================================================

-- Player with derived age (age is a derived attribute in the E-R design).
CREATE VIEW player_detail AS
SELECT p.player_id, p.first_name, p.last_name, p.position, p.shoots,
       p.birth_date,
       TIMESTAMPDIFF(YEAR, p.birth_date, CURDATE()) AS age
FROM player p;

-- One row per skater per game, with goals and assists counted from the
-- goal records (Rule 32).
CREATE VIEW skater_game_line AS
SELECT ss.player_id, ss.game_id, ss.team_id,
       COALESCE(g.goals, 0)                        AS goals,
       COALESCE(a.assists, 0)                      AS assists,
       COALESCE(g.goals, 0) + COALESCE(a.assists, 0) AS points,
       ss.shots, ss.plus_minus, ss.toi_seconds
FROM skater_stats ss
LEFT JOIN (SELECT game_id, scorer_id AS player_id, COUNT(*) AS goals
           FROM goal GROUP BY game_id, scorer_id) g
       ON g.game_id = ss.game_id AND g.player_id = ss.player_id
LEFT JOIN (SELECT game_id, player_id, COUNT(*) AS assists
           FROM assisted_by GROUP BY game_id, player_id) a
       ON a.game_id = ss.game_id AND a.player_id = ss.player_id;

-- Each game seen from each team's side, with the season found by date.
CREATE VIEW team_game_result AS
SELECT g.game_id, s.season_id, g.game_date,
       g.home_team_id AS team_id, g.away_team_id AS opponent_id, 'H' AS venue,
       g.home_score AS goals_for, g.away_score AS goals_against, g.outcome
FROM game g
JOIN season s ON g.game_date BETWEEN s.start_date AND s.end_date
UNION ALL
SELECT g.game_id, s.season_id, g.game_date,
       g.away_team_id, g.home_team_id, 'A',
       g.away_score, g.home_score, g.outcome
FROM game g
JOIN season s ON g.game_date BETWEEN s.start_date AND s.end_date;

-- League standings per season (Rule 31). Win = 2 points,
-- overtime or shootout loss = 1 point.
CREATE VIEW standings AS
SELECT r.season_id, r.team_id,
       COUNT(*)                                                    AS gp,
       SUM(r.goals_for > r.goals_against)                          AS w,
       SUM(r.goals_for < r.goals_against AND r.outcome = 'REG')    AS l,
       SUM(r.goals_for < r.goals_against AND r.outcome <> 'REG')   AS otl,
       SUM(CASE WHEN r.goals_for > r.goals_against THEN 2
                WHEN r.outcome <> 'REG'            THEN 1
                ELSE 0 END)                                        AS pts,
       SUM(r.goals_for > r.goals_against AND r.outcome = 'REG')    AS rw,
       SUM(r.goals_for)                                            AS gf,
       SUM(r.goals_against)                                        AS ga
FROM team_game_result r
GROUP BY r.season_id, r.team_id;
