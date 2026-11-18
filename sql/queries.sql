-- =====================================================================
-- Scouting Insight: CIS 420 Phase 2, Part B3: queries.sql
-- Clad Sanon (sanonc207), Lucas Salas (salasld208)
--
-- The example queries from section 7 of our proposal, in order.
-- Run after schema.sql, triggers.sql and data.sql, from project/phase2:
--     mysql -u root -p --table --default-character-set=utf8mb4 < sql/queries.sql
--
-- Parameters. Each query starts by setting its inputs (a team name, a
-- season, a threshold) as user variables, so it answers the question for
-- any value and depends on no row of our data. A season is named by its
-- NHL season ID (20242025 = the 2024-25 season), the key of the season
-- table. A game's season is found from its date:
--     game.game_date BETWEEN season.start_date AND season.end_date
--
-- Stat lines live in two tables (skater_stats, goalie_stats). Where a
-- query needs "the team a player dressed for in a game", it uses both,
-- because goalies can also score and assist.
--
-- Requirement coverage (Phase 2, B3):
--   3+ relations joined:   Q2, Q6, Q7, Q9, Q10, Q11
--   GROUP BY aggregation:  Q2, Q3, Q5, Q6, Q7, Q8, Q9
--   outer join:            Q3, Q5, Q7
--   harder:                Q4 (rank against computed totals),
--                          Q10 and Q11 ("for all", double NOT EXISTS)
-- =====================================================================

USE scouting_insight;
SET NAMES utf8mb4;   -- names like Stützle and Montréal print correctly whatever the client locale


-- ---------------------------------------------------------------------
-- Q1. Which NHL players are currently on the Boston Bruins roster, and
--     what positions do they play?
-- "Currently" = a roster assignment with no end date.
-- ---------------------------------------------------------------------
SET @team_name = 'Boston Bruins';

SELECT p.first_name,
       p.last_name,
       CASE p.position WHEN 'C' THEN 'Center'      WHEN 'L' THEN 'Left wing'
                       WHEN 'R' THEN 'Right wing'  WHEN 'D' THEN 'Defense'
                       ELSE 'Goalie' END                      AS position,
       ra.start_date                                          AS on_roster_since
FROM team t
JOIN roster_assignment ra ON ra.team_id = t.team_id
                         AND ra.end_date IS NULL
JOIN player p             ON p.player_id = ra.player_id
WHERE t.name = @team_name
ORDER BY FIELD(p.position, 'C', 'L', 'R', 'D', 'G'), p.last_name, p.first_name;


-- ---------------------------------------------------------------------
-- Q2. Which players have played for more than one NHL team during the
--     2023-24 and 2024-25 seasons?
-- Teams are listed in the order the player first played for them.
-- ---------------------------------------------------------------------
SET @first_season  = 20232024;
SET @second_season = 20242025;

WITH stat_line AS (
    SELECT player_id, game_id, team_id FROM skater_stats
    UNION ALL
    SELECT player_id, game_id, team_id FROM goalie_stats
),
player_team AS (                      -- each team a player played for, with his first game there
    SELECT l.player_id, l.team_id, MIN(g.game_date) AS first_game, COUNT(*) AS games
    FROM stat_line l
    JOIN game g   ON g.game_id = l.game_id
    JOIN season s ON g.game_date BETWEEN s.start_date AND s.end_date
    WHERE s.season_id IN (@first_season, @second_season)
    GROUP BY l.player_id, l.team_id
)
SELECT p.first_name,
       p.last_name,
       COUNT(*)                                                           AS teams,
       GROUP_CONCAT(CONCAT(t.abbreviation, ' (', pt.games, ' GP)')
                    ORDER BY pt.first_game SEPARATOR ', ')                AS teams_in_order
FROM player_team pt
JOIN player p ON p.player_id = pt.player_id
JOIN team t   ON t.team_id   = pt.team_id
GROUP BY p.player_id, p.first_name, p.last_name
HAVING COUNT(*) > 1
ORDER BY teams DESC, p.last_name, p.first_name;


-- ---------------------------------------------------------------------
-- Q3. What are the total goals, assists, and points scored by each
--     player during the 2024-25 regular season?
-- Every player who played in the season is listed, including those with
-- no goals or no assists (outer joins), ordered by points.
-- ---------------------------------------------------------------------
SET @season = 20242025;

WITH season_game AS (
    SELECT g.game_id
    FROM game g
    JOIN season s ON g.game_date BETWEEN s.start_date AND s.end_date
    WHERE s.season_id = @season
),
played AS (                           -- games played by everyone who dressed and played
    SELECT player_id, COUNT(*) AS gp
    FROM (SELECT player_id, game_id FROM skater_stats
          UNION ALL
          SELECT player_id, game_id FROM goalie_stats) l
    JOIN season_game USING (game_id)
    GROUP BY player_id
),
goals AS (
    SELECT gl.scorer_id AS player_id, COUNT(*) AS goals
    FROM goal gl JOIN season_game USING (game_id)
    GROUP BY gl.scorer_id
),
assists AS (
    SELECT a.player_id, COUNT(*) AS assists
    FROM assisted_by a JOIN season_game USING (game_id)
    GROUP BY a.player_id
)
SELECT p.first_name,
       p.last_name,
       p.position,
       pl.gp,
       COALESCE(g.goals, 0)                              AS goals,
       COALESCE(a.assists, 0)                            AS assists,
       COALESCE(g.goals, 0) + COALESCE(a.assists, 0)     AS points
FROM played pl
JOIN player p       ON p.player_id = pl.player_id
LEFT JOIN goals g   ON g.player_id = pl.player_id
LEFT JOIN assists a ON a.player_id = pl.player_id
ORDER BY points DESC, goals DESC, p.last_name, p.first_name;


-- ---------------------------------------------------------------------
-- Q4. Which five players scored the most goals during the 2024-25
--     regular season?
-- Ranked against the computed goal totals, so players tied for fifth
-- are all listed (LIMIT 5 would drop some of them arbitrarily).
-- ---------------------------------------------------------------------
SET @season = 20242025;
SET @top_n  = 5;

SELECT ranked.goal_rank, p.first_name, p.last_name, ranked.goals
FROM (
    SELECT gl.scorer_id,
           COUNT(*)                              AS goals,
           RANK() OVER (ORDER BY COUNT(*) DESC)  AS goal_rank
    FROM goal gl
    JOIN game g   ON g.game_id = gl.game_id
    JOIN season s ON g.game_date BETWEEN s.start_date AND s.end_date
    WHERE s.season_id = @season
    GROUP BY gl.scorer_id
) ranked
JOIN player p ON p.player_id = ranked.scorer_id
WHERE ranked.goal_rank <= @top_n
ORDER BY ranked.goal_rank, p.last_name, p.first_name;


-- ---------------------------------------------------------------------
-- Q5. What is the average number of goals scored per game by each NHL
--     team during the 2024-25 season?
-- Every team is listed; a team with no games that season (Arizona, which
-- became Utah) shows 0 games and no average (outer join). Goals are the
-- final score, which counts a shootout winner's credited goal.
-- ---------------------------------------------------------------------
SET @season = 20242025;

SELECT t.name                          AS team,
       COUNT(r.game_id)                AS games,
       COALESCE(SUM(r.goals_for), 0)   AS goals_for,
       ROUND(AVG(r.goals_for), 2)      AS goals_per_game
FROM team t
LEFT JOIN (
    SELECT g.game_id, g.home_team_id AS team_id, g.home_score AS goals_for
    FROM game g JOIN season s ON g.game_date BETWEEN s.start_date AND s.end_date
    WHERE s.season_id = @season
    UNION ALL
    SELECT g.game_id, g.away_team_id, g.away_score
    FROM game g JOIN season s ON g.game_date BETWEEN s.start_date AND s.end_date
    WHERE s.season_id = @season
) r ON r.team_id = t.team_id
GROUP BY t.team_id, t.name
ORDER BY goals_per_game IS NULL, goals_per_game DESC, t.name;


-- ---------------------------------------------------------------------
-- Q6. Which goaltenders had the highest save percentages during the
--     2024-25 regular season, considering only goalies who faced at least
--     500 shots?
-- ---------------------------------------------------------------------
SET @season    = 20242025;
SET @min_shots = 500;

SELECT p.first_name,
       p.last_name,
       COUNT(*)                                        AS gp,
       SUM(gs.shots_against)                           AS shots_against,
       SUM(gs.saves)                                   AS saves,
       SUM(gs.shots_against) - SUM(gs.saves)           AS goals_against,
       ROUND(SUM(gs.saves) / SUM(gs.shots_against), 3) AS save_pct
FROM goalie_stats gs
JOIN game g   ON g.game_id = gs.game_id
JOIN season s ON g.game_date BETWEEN s.start_date AND s.end_date
JOIN player p ON p.player_id = gs.player_id
WHERE s.season_id = @season
GROUP BY p.player_id, p.first_name, p.last_name
HAVING SUM(gs.shots_against) >= @min_shots
ORDER BY save_pct DESC, shots_against DESC;


-- ---------------------------------------------------------------------
-- Q7. Which right-shooting defensemen averaged more than 20 minutes of
--     ice time per game during the 2024-25 season, and how do they rank
--     by points per game?
-- A defenseman with no points still qualifies (outer join to points).
-- @min_games leaves out call-ups whose average rests on a game or two
-- (without it, a defenseman with one game and one point ranks second).
-- ---------------------------------------------------------------------
SET @season      = 20242025;
SET @min_avg_toi = 20 * 60;           -- seconds
SET @min_games   = 20;

WITH season_line AS (                 -- the season's skater stat lines
    SELECT ss.player_id, ss.game_id, ss.toi_seconds
    FROM skater_stats ss
    JOIN game g   ON g.game_id = ss.game_id
    JOIN season s ON g.game_date BETWEEN s.start_date AND s.end_date
    WHERE s.season_id = @season
),
season_points AS (                    -- one row per goal or assist in the season
    SELECT x.player_id, COUNT(*) AS points
    FROM (SELECT game_id, scorer_id AS player_id FROM goal
          UNION ALL
          SELECT game_id, player_id FROM assisted_by) x
    JOIN (SELECT DISTINCT game_id FROM season_line) sg ON sg.game_id = x.game_id
    GROUP BY x.player_id
),
qualified AS (
    SELECT l.player_id,
           COUNT(*)           AS gp,
           AVG(l.toi_seconds) AS avg_toi
    FROM season_line l
    JOIN player p ON p.player_id = l.player_id
    WHERE p.position = 'D' AND p.shoots = 'R'
    GROUP BY l.player_id
    HAVING AVG(l.toi_seconds) > @min_avg_toi
       AND COUNT(*) >= @min_games
)
SELECT RANK() OVER (ORDER BY COALESCE(sp.points, 0) / q.gp DESC)  AS ppg_rank,
       p.first_name,
       p.last_name,
       q.gp,
       TIME_FORMAT(SEC_TO_TIME(ROUND(q.avg_toi)), '%i:%s')        AS avg_toi,
       COALESCE(sp.points, 0)                                     AS points,
       ROUND(COALESCE(sp.points, 0) / q.gp, 2)                    AS points_per_game
FROM qualified q
JOIN player p            ON p.player_id = q.player_id
LEFT JOIN season_points sp ON sp.player_id = q.player_id
ORDER BY ppg_rank, p.last_name, p.first_name;


-- ---------------------------------------------------------------------
-- Q8. Which NHL teams had the most wins during the 2024-25 regular
--     season, and how many of those wins came in regulation, overtime, or
--     shootouts?
-- ---------------------------------------------------------------------
SET @season = 20242025;

SELECT t.name                                   AS team,
       SUM(r.won)                               AS wins,
       SUM(r.won AND r.outcome = 'REG')         AS regulation_wins,
       SUM(r.won AND r.outcome = 'OT')          AS overtime_wins,
       SUM(r.won AND r.outcome = 'SO')          AS shootout_wins
FROM (
    SELECT g.home_team_id AS team_id, g.home_score > g.away_score AS won, g.outcome
    FROM game g JOIN season s ON g.game_date BETWEEN s.start_date AND s.end_date
    WHERE s.season_id = @season
    UNION ALL
    SELECT g.away_team_id, g.away_score > g.home_score, g.outcome
    FROM game g JOIN season s ON g.game_date BETWEEN s.start_date AND s.end_date
    WHERE s.season_id = @season
) r
JOIN team t ON t.team_id = r.team_id
GROUP BY t.team_id, t.name
ORDER BY wins DESC, regulation_wins DESC, t.name;


-- ---------------------------------------------------------------------
-- Q9. Which players scored the most power-play goals against the New
--     York Rangers during the 2024-25 season?
-- The scorer's team is the team of his stat line in that game; the goal
-- counts if that team was playing the Rangers. Players are ranked, and
-- the top five ranks are listed (ties included).
-- ---------------------------------------------------------------------
SET @season   = 20242025;
SET @opponent = 'New York Rangers';
SET @top_n    = 5;

WITH stat_line AS (
    SELECT player_id, game_id, team_id FROM skater_stats
    UNION ALL
    SELECT player_id, game_id, team_id FROM goalie_stats
),
pp_goals AS (
    SELECT gl.scorer_id, pl.team_id, COUNT(*) AS pp_goals
    FROM goal gl
    JOIN game g        ON g.game_id = gl.game_id
    JOIN season s      ON g.game_date BETWEEN s.start_date AND s.end_date
    JOIN team opp      ON opp.team_id IN (g.home_team_id, g.away_team_id)
    JOIN stat_line pl  ON pl.game_id = gl.game_id
                      AND pl.player_id = gl.scorer_id
                      AND pl.team_id <> opp.team_id
    WHERE s.season_id = @season
      AND opp.name = @opponent
      AND gl.strength = 'PP'
    GROUP BY gl.scorer_id, pl.team_id
)
SELECT ranked.pp_rank, p.first_name, p.last_name, t.abbreviation AS scored_for, ranked.pp_goals
FROM (SELECT pp.*, RANK() OVER (ORDER BY pp.pp_goals DESC) AS pp_rank FROM pp_goals pp) ranked
JOIN player p ON p.player_id = ranked.scorer_id
JOIN team t   ON t.team_id   = ranked.team_id
WHERE ranked.pp_rank <= @top_n
ORDER BY ranked.pp_rank, p.last_name, p.first_name;


-- ---------------------------------------------------------------------
-- Q10. Which players recorded at least one goal against every team in
--      their own division during the 2024-25 regular season?
-- "For all" query. For each player and the team he scored for, there is
-- no other team in that team's division that played that season and
-- that he failed to score against while playing for it.
-- ---------------------------------------------------------------------
SET @season = 20242025;

WITH stat_line AS (
    SELECT player_id, game_id, team_id FROM skater_stats
    UNION ALL
    SELECT player_id, game_id, team_id FROM goalie_stats
),
season_game AS (
    SELECT g.*
    FROM game g
    JOIN season s ON g.game_date BETWEEN s.start_date AND s.end_date
    WHERE s.season_id = @season
),
season_goal AS (                      -- scorer, the team he scored for, and the opponent
    SELECT gl.scorer_id AS player_id,
           pl.team_id,
           CASE WHEN g.home_team_id = pl.team_id THEN g.away_team_id
                ELSE g.home_team_id END AS opponent_id
    FROM goal gl
    JOIN season_game g ON g.game_id = gl.game_id
    JOIN stat_line pl  ON pl.game_id = gl.game_id AND pl.player_id = gl.scorer_id
)
SELECT p.first_name, p.last_name, t.abbreviation AS team, d.name AS division
FROM (SELECT DISTINCT player_id, team_id FROM season_goal) pt
JOIN player p   ON p.player_id   = pt.player_id
JOIN team t     ON t.team_id     = pt.team_id
JOIN division d ON d.division_id = t.division_id
WHERE NOT EXISTS (
        SELECT 1
        FROM team rival
        WHERE rival.division_id = t.division_id
          AND rival.team_id <> t.team_id
          AND EXISTS (SELECT 1 FROM season_game g        -- rival played this season
                      WHERE rival.team_id IN (g.home_team_id, g.away_team_id))
          AND NOT EXISTS (SELECT 1 FROM season_goal sg
                          WHERE sg.player_id   = pt.player_id
                            AND sg.team_id     = pt.team_id
                            AND sg.opponent_id = rival.team_id))
ORDER BY d.name, t.abbreviation, p.last_name, p.first_name;


-- ---------------------------------------------------------------------
-- Q11. Which NHL players scored at least one goal against every team in
--      the Atlantic Division during the 2024-25 regular season?
-- "For all" query. A player cannot score against a team he plays for,
-- so an Atlantic team he played for that season is not required.
-- ---------------------------------------------------------------------
SET @season   = 20242025;
SET @division = 'Atlantic';

WITH stat_line AS (
    SELECT player_id, game_id, team_id FROM skater_stats
    UNION ALL
    SELECT player_id, game_id, team_id FROM goalie_stats
),
season_game AS (
    SELECT g.*
    FROM game g
    JOIN season s ON g.game_date BETWEEN s.start_date AND s.end_date
    WHERE s.season_id = @season
),
season_goal AS (
    SELECT gl.scorer_id AS player_id,
           CASE WHEN g.home_team_id = pl.team_id THEN g.away_team_id
                ELSE g.home_team_id END AS opponent_id
    FROM goal gl
    JOIN season_game g ON g.game_id = gl.game_id
    JOIN stat_line pl  ON pl.game_id = gl.game_id AND pl.player_id = gl.scorer_id
)
SELECT p.first_name,
       p.last_name,
       COUNT(*) AS goals_vs_division
FROM player p
JOIN season_goal sg ON sg.player_id = p.player_id
JOIN team opp       ON opp.team_id = sg.opponent_id
JOIN division d     ON d.division_id = opp.division_id AND d.name = @division
WHERE NOT EXISTS (
        SELECT 1
        FROM team a
        JOIN division ad ON ad.division_id = a.division_id
        WHERE ad.name = @division
          AND EXISTS (SELECT 1 FROM season_game g          -- team played this season
                      WHERE a.team_id IN (g.home_team_id, g.away_team_id))
          AND NOT EXISTS (SELECT 1 FROM stat_line l        -- he did not play for it
                          JOIN season_game g ON g.game_id = l.game_id
                          WHERE l.player_id = p.player_id AND l.team_id = a.team_id)
          AND NOT EXISTS (SELECT 1 FROM season_goal x      -- and never scored on it
                          WHERE x.player_id = p.player_id AND x.opponent_id = a.team_id))
GROUP BY p.player_id, p.first_name, p.last_name
ORDER BY goals_vs_division DESC, p.last_name, p.first_name;
