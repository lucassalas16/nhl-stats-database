-- =====================================================================
-- Scouting Insight: CIS 420 Phase 2, Part B1: triggers.sql
-- Clad Sanon (sanonc207), Lucas Salas (salasld208)
--
-- Triggers and stored routines for the business rules that keys,
-- foreign keys, NOT NULL, UNIQUE and CHECK cannot enforce. Each one
-- names the rule it enforces ("Rule n" = section 5 of design.pdf).
--
-- Run after schema.sql and before data.sql, from project/phase2:
--     mysql -u root -p < sql/triggers.sql
-- Re-runnable: every routine and trigger is dropped first.
-- Errors raised here use SQLSTATE '45000' with a readable message.
--
-- Note on MySQL behaviour: rows changed by a foreign-key cascade do not
-- fire triggers. The specialization triggers below rely on that.
-- =====================================================================

USE scouting_insight;

DROP TRIGGER IF EXISTS trg_player_ai;
DROP TRIGGER IF EXISTS trg_player_bu;
DROP TRIGGER IF EXISTS trg_skater_bi;
DROP TRIGGER IF EXISTS trg_skater_bu;
DROP TRIGGER IF EXISTS trg_skater_bd;
DROP TRIGGER IF EXISTS trg_goalie_bi;
DROP TRIGGER IF EXISTS trg_goalie_bu;
DROP TRIGGER IF EXISTS trg_goalie_bd;
DROP TRIGGER IF EXISTS trg_season_bi;
DROP TRIGGER IF EXISTS trg_season_bu;
DROP TRIGGER IF EXISTS trg_game_bi;
DROP TRIGGER IF EXISTS trg_game_bu;
DROP TRIGGER IF EXISTS trg_roster_bi;
DROP TRIGGER IF EXISTS trg_roster_bu;
DROP TRIGGER IF EXISTS trg_sstats_bi;
DROP TRIGGER IF EXISTS trg_sstats_bu;
DROP TRIGGER IF EXISTS trg_gstats_bi;
DROP TRIGGER IF EXISTS trg_gstats_bu;
DROP TRIGGER IF EXISTS trg_goal_bi;
DROP TRIGGER IF EXISTS trg_goal_bu;
DROP TRIGGER IF EXISTS trg_assist_bi;
DROP TRIGGER IF EXISTS trg_assist_bu;

DROP PROCEDURE IF EXISTS check_game_in_season;
DROP PROCEDURE IF EXISTS check_team_once_per_day;
DROP PROCEDURE IF EXISTS check_stat_line;
DROP PROCEDURE IF EXISTS get_player_team;
DROP PROCEDURE IF EXISTS check_assist;
DROP PROCEDURE IF EXISTS validate_game_score;
DROP PROCEDURE IF EXISTS find_score_mismatches;
DROP PROCEDURE IF EXISTS record_trade;
DROP PROCEDURE IF EXISTS delete_game;

DELIMITER $$

-- =====================================================================
-- Helper procedures (called from the triggers below)
-- =====================================================================

-- Rule 5: every game's date must fall within an existing season, and the
-- season encoded in the NHL game_id (its first four digits) must be that
-- season.
CREATE PROCEDURE check_game_in_season(IN p_game_id INT, IN p_game_date DATE)
BEGIN
  IF NOT EXISTS (SELECT 1 FROM season s
                 WHERE p_game_date BETWEEN s.start_date AND s.end_date
                   AND s.season_id DIV 10000 = p_game_id DIV 1000000) THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = 'Rule 5: game date is not within the season given by its game_id';
  END IF;
END$$

-- Rule 42: a team plays at most one game per day. The UNIQUE keys on
-- (home_team_id, game_date) and (away_team_id, game_date) each cover one
-- side only, so they miss a team listed as home in one game and away in
-- another on the same date. This checks both sides against both columns.
CREATE PROCEDURE check_team_once_per_day(IN p_game_id INT, IN p_game_date DATE,
                                         IN p_home_id INT, IN p_away_id INT)
BEGIN
  IF EXISTS (SELECT 1 FROM game g
             WHERE g.game_date = p_game_date
               AND g.game_id <> p_game_id
               AND (g.home_team_id IN (p_home_id, p_away_id)
                    OR g.away_team_id IN (p_home_id, p_away_id))) THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = 'Rule 42: a team cannot play more than one game on the same day';
  END IF;
END$$

-- Rule 27 and Rule 41: a stat line's team must have played in the game,
-- and the player must have been on that team's roster on the game date.
CREATE PROCEDURE check_stat_line(IN p_player_id INT, IN p_game_id INT, IN p_team_id INT)
BEGIN
  DECLARE v_date DATE DEFAULT NULL;
  DECLARE v_home INT  DEFAULT NULL;
  DECLARE v_away INT  DEFAULT NULL;

  SELECT game_date, home_team_id, away_team_id
    INTO v_date, v_home, v_away
  FROM game WHERE game_id = p_game_id;

  -- A missing game is left for the foreign key to reject.
  IF v_date IS NOT NULL THEN
    IF p_team_id <> v_home AND p_team_id <> v_away THEN
      SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Rule 41: the stat line''s team did not play in this game';
    END IF;

    IF NOT EXISTS (SELECT 1 FROM roster_assignment r
                   WHERE r.player_id = p_player_id
                     AND r.team_id   = p_team_id
                     AND v_date >= r.start_date
                     AND (r.end_date IS NULL OR v_date <= r.end_date)) THEN
      SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Rule 27: player was not on this team''s roster on the game date';
    END IF;
  END IF;
END$$

-- The team a player dressed for in a game (NULL if he did not dress).
-- Used for Rules 29 and 30; the scoring team is derived this way.
CREATE PROCEDURE get_player_team(IN p_player_id INT, IN p_game_id INT, OUT p_team_id INT)
BEGIN
  SET p_team_id = COALESCE(
    (SELECT team_id FROM skater_stats WHERE player_id = p_player_id AND game_id = p_game_id),
    (SELECT team_id FROM goalie_stats WHERE player_id = p_player_id AND game_id = p_game_id));
END$$

-- Rules 24 and 30: an assister is not the scorer, dressed for the game,
-- and played for the scorer's team.
CREATE PROCEDURE check_assist(IN p_game_id INT, IN p_goal_number INT, IN p_player_id INT)
BEGIN
  DECLARE v_scorer      INT DEFAULT NULL;
  DECLARE v_scorer_team INT DEFAULT NULL;
  DECLARE v_assist_team INT DEFAULT NULL;

  SELECT scorer_id INTO v_scorer
  FROM goal WHERE game_id = p_game_id AND goal_number = p_goal_number;

  -- A missing goal is left for the foreign key to reject.
  IF v_scorer IS NOT NULL THEN
    IF p_player_id = v_scorer THEN
      SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Rule 24: a player cannot assist on his own goal';
    END IF;

    CALL get_player_team(v_scorer,    p_game_id, v_scorer_team);
    CALL get_player_team(p_player_id, p_game_id, v_assist_team);

    IF v_assist_team IS NULL THEN
      SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Rule 30: an assisting player must have dressed for the game';
    END IF;
    IF v_assist_team <> v_scorer_team THEN
      SIGNAL SQLSTATE '45000'
        SET MESSAGE_TEXT = 'Rule 30: an assisting player must play for the scorer''s team';
    END IF;
  END IF;
END$$

-- =====================================================================
-- Rule 28: the player specialization is total and disjoint.
-- Every player gets exactly one subtype row, chosen by position:
-- goalies (position 'G') in goalie, everyone else in skater.
-- data.sql therefore inserts players only, never skater/goalie rows.
-- =====================================================================

-- Total: inserting a player creates his subtype row.
CREATE TRIGGER trg_player_ai AFTER INSERT ON player
FOR EACH ROW
BEGIN
  IF NEW.position = 'G' THEN
    INSERT INTO goalie (player_id) VALUES (NEW.player_id);
  ELSE
    INSERT INTO skater (player_id) VALUES (NEW.player_id);
  END IF;
END$$

-- Disjoint: a player cannot switch between skater and goalie.
CREATE TRIGGER trg_player_bu BEFORE UPDATE ON player
FOR EACH ROW
BEGIN
  IF (OLD.position = 'G') <> (NEW.position = 'G') THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = 'Rule 28: a player cannot change between skater and goalie';
  END IF;
END$$

-- Disjoint: a skater row only for a non-goalie who is not already a goalie.
CREATE TRIGGER trg_skater_bi BEFORE INSERT ON skater
FOR EACH ROW
BEGIN
  IF EXISTS (SELECT 1 FROM player WHERE player_id = NEW.player_id AND position = 'G')
     OR EXISTS (SELECT 1 FROM goalie WHERE player_id = NEW.player_id) THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = 'Rule 28: a goalie cannot also be a skater';
  END IF;
END$$

-- Disjoint: a goalie row only for a player whose position is G.
CREATE TRIGGER trg_goalie_bi BEFORE INSERT ON goalie
FOR EACH ROW
BEGIN
  IF EXISTS (SELECT 1 FROM player WHERE player_id = NEW.player_id AND position <> 'G')
     OR EXISTS (SELECT 1 FROM skater WHERE player_id = NEW.player_id) THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = 'Rule 28: a skater cannot also be a goalie';
  END IF;
END$$

-- Total: subtype rows cannot be changed or removed on their own. They
-- leave only when their player is deleted (by cascade, which does not
-- fire these triggers).
CREATE TRIGGER trg_skater_bu BEFORE UPDATE ON skater
FOR EACH ROW
BEGIN
  SIGNAL SQLSTATE '45000'
    SET MESSAGE_TEXT = 'Rule 28: skater rows are maintained through the player table';
END$$

CREATE TRIGGER trg_skater_bd BEFORE DELETE ON skater
FOR EACH ROW
BEGIN
  SIGNAL SQLSTATE '45000'
    SET MESSAGE_TEXT = 'Rule 28: delete the player instead of the skater row';
END$$

CREATE TRIGGER trg_goalie_bu BEFORE UPDATE ON goalie
FOR EACH ROW
BEGIN
  SIGNAL SQLSTATE '45000'
    SET MESSAGE_TEXT = 'Rule 28: goalie rows are maintained through the player table';
END$$

CREATE TRIGGER trg_goalie_bd BEFORE DELETE ON goalie
FOR EACH ROW
BEGIN
  SIGNAL SQLSTATE '45000'
    SET MESSAGE_TEXT = 'Rule 28: delete the player instead of the goalie row';
END$$

-- =====================================================================
-- Rule 38: seasons never overlap, so every date belongs to at most one
-- season (this is what makes the date-to-season lookup unambiguous).
-- =====================================================================
CREATE TRIGGER trg_season_bi BEFORE INSERT ON season
FOR EACH ROW
BEGIN
  IF EXISTS (SELECT 1 FROM season s
             WHERE s.start_date <= NEW.end_date
               AND NEW.start_date <= s.end_date) THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = 'Rule 38: seasons cannot overlap';
  END IF;
END$$

CREATE TRIGGER trg_season_bu BEFORE UPDATE ON season
FOR EACH ROW
BEGIN
  IF EXISTS (SELECT 1 FROM season s
             WHERE s.season_id <> OLD.season_id
               AND s.start_date <= NEW.end_date
               AND NEW.start_date <= s.end_date) THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = 'Rule 38: seasons cannot overlap';
  END IF;
END$$

-- =====================================================================
-- Rule 5: every game falls within an existing season.
-- Rule 42: a team plays at most one game per day.
-- =====================================================================
CREATE TRIGGER trg_game_bi BEFORE INSERT ON game
FOR EACH ROW
BEGIN
  CALL check_game_in_season(NEW.game_id, NEW.game_date);
  CALL check_team_once_per_day(NEW.game_id, NEW.game_date, NEW.home_team_id, NEW.away_team_id);
END$$

CREATE TRIGGER trg_game_bu BEFORE UPDATE ON game
FOR EACH ROW
BEGIN
  CALL check_game_in_season(NEW.game_id, NEW.game_date);
  -- OLD.game_id is excluded so a game never conflicts with itself.
  CALL check_team_once_per_day(OLD.game_id, NEW.game_date, NEW.home_team_id, NEW.away_team_id);
END$$

-- =====================================================================
-- Rule 26: a player cannot have overlapping roster assignments.
-- An open assignment (end_date NULL) runs indefinitely.
-- =====================================================================
CREATE TRIGGER trg_roster_bi BEFORE INSERT ON roster_assignment
FOR EACH ROW
BEGIN
  IF EXISTS (SELECT 1 FROM roster_assignment r
             WHERE r.player_id = NEW.player_id
               AND r.start_date <= COALESCE(NEW.end_date, '9999-12-31')
               AND NEW.start_date <= COALESCE(r.end_date, '9999-12-31')) THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = 'Rule 26: roster assignment overlaps another assignment for this player';
  END IF;
END$$

CREATE TRIGGER trg_roster_bu BEFORE UPDATE ON roster_assignment
FOR EACH ROW
BEGIN
  IF EXISTS (SELECT 1 FROM roster_assignment r
             WHERE r.player_id = NEW.player_id
               AND NOT (r.player_id = OLD.player_id AND r.start_date = OLD.start_date)
               AND r.start_date <= COALESCE(NEW.end_date, '9999-12-31')
               AND NEW.start_date <= COALESCE(r.end_date, '9999-12-31')) THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = 'Rule 26: roster assignment overlaps another assignment for this player';
  END IF;
END$$

-- =====================================================================
-- Rules 27 and 41: stat lines match the game and the roster.
-- =====================================================================
CREATE TRIGGER trg_sstats_bi BEFORE INSERT ON skater_stats
FOR EACH ROW
BEGIN
  CALL check_stat_line(NEW.player_id, NEW.game_id, NEW.team_id);
END$$

CREATE TRIGGER trg_sstats_bu BEFORE UPDATE ON skater_stats
FOR EACH ROW
BEGIN
  CALL check_stat_line(NEW.player_id, NEW.game_id, NEW.team_id);
END$$

CREATE TRIGGER trg_gstats_bi BEFORE INSERT ON goalie_stats
FOR EACH ROW
BEGIN
  CALL check_stat_line(NEW.player_id, NEW.game_id, NEW.team_id);
END$$

CREATE TRIGGER trg_gstats_bu BEFORE UPDATE ON goalie_stats
FOR EACH ROW
BEGIN
  CALL check_stat_line(NEW.player_id, NEW.game_id, NEW.team_id);
END$$

-- =====================================================================
-- Rule 30: a goal's scorer dressed for the game. On a scoring change,
-- the new scorer also cannot already be listed as an assister (Rule 24).
-- =====================================================================
CREATE TRIGGER trg_goal_bi BEFORE INSERT ON goal
FOR EACH ROW
BEGIN
  DECLARE v_team INT DEFAULT NULL;
  CALL get_player_team(NEW.scorer_id, NEW.game_id, v_team);
  IF v_team IS NULL THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = 'Rule 30: the scorer must have dressed for the game';
  END IF;
END$$

CREATE TRIGGER trg_goal_bu BEFORE UPDATE ON goal
FOR EACH ROW
BEGIN
  DECLARE v_team INT DEFAULT NULL;
  CALL get_player_team(NEW.scorer_id, NEW.game_id, v_team);
  IF v_team IS NULL THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = 'Rule 30: the scorer must have dressed for the game';
  END IF;
  IF EXISTS (SELECT 1 FROM assisted_by a
             WHERE a.game_id = OLD.game_id
               AND a.goal_number = OLD.goal_number
               AND a.player_id = NEW.scorer_id) THEN
    SIGNAL SQLSTATE '45000'
      SET MESSAGE_TEXT = 'Rule 24: the new scorer is listed as an assister on this goal';
  END IF;
END$$

-- =====================================================================
-- Rules 24 and 30: assists.
-- =====================================================================
CREATE TRIGGER trg_assist_bi BEFORE INSERT ON assisted_by
FOR EACH ROW
BEGIN
  CALL check_assist(NEW.game_id, NEW.goal_number, NEW.player_id);
END$$

CREATE TRIGGER trg_assist_bu BEFORE UPDATE ON assisted_by
FOR EACH ROW
BEGIN
  CALL check_assist(NEW.game_id, NEW.goal_number, NEW.player_id);
END$$

-- =====================================================================
-- Rule 29: each team's recorded goals match its final score; a shootout
-- winner's score includes one credited goal that is not a goal row.
-- This cannot be a row trigger, because a game's goals arrive one row at
-- a time. The Game Entry page calls validate_game_score() before it
-- commits; find_score_mismatches() checks the whole database after a
-- bulk load.
-- =====================================================================
CREATE PROCEDURE validate_game_score(IN p_game_id INT)
BEGIN
  DECLARE v_home INT;  DECLARE v_away INT;
  DECLARE v_hs   INT;  DECLARE v_as   INT;
  DECLARE v_out  VARCHAR(3);
  DECLARE v_home_goals INT DEFAULT 0;
  DECLARE v_away_goals INT DEFAULT 0;
  DECLARE v_msg  VARCHAR(200);

  SELECT home_team_id, away_team_id, home_score, away_score, outcome
    INTO v_home, v_away, v_hs, v_as, v_out
  FROM game WHERE game_id = p_game_id;

  SELECT COALESCE(SUM(pt.team_id = v_home), 0), COALESCE(SUM(pt.team_id = v_away), 0)
    INTO v_home_goals, v_away_goals
  FROM goal g
  JOIN (SELECT player_id, team_id FROM skater_stats WHERE game_id = p_game_id
        UNION ALL
        SELECT player_id, team_id FROM goalie_stats WHERE game_id = p_game_id) pt
    ON pt.player_id = g.scorer_id
  WHERE g.game_id = p_game_id;

  IF v_out = 'SO' THEN
    IF v_hs > v_as THEN SET v_hs = v_hs - 1; ELSE SET v_as = v_as - 1; END IF;
  END IF;

  IF v_home_goals <> v_hs OR v_away_goals <> v_as THEN
    SET v_msg = CONCAT('Rule 29: goals recorded for game ', p_game_id,
                       ' (', v_home_goals, '-', v_away_goals,
                       ') do not match the final score (', v_hs, '-', v_as, ')');
    SIGNAL SQLSTATE '45000' SET MESSAGE_TEXT = v_msg;
  END IF;
END$$

-- Lists every game whose goal records disagree with its score (Rule 29).
-- An empty result means the whole database satisfies the rule.
CREATE PROCEDURE find_score_mismatches()
BEGIN
  SELECT g.game_id, g.game_date, g.home_score, g.away_score, g.outcome,
         COALESCE(c.home_goals, 0) AS home_goals_recorded,
         COALESCE(c.away_goals, 0) AS away_goals_recorded
  FROM game g
  LEFT JOIN (
      SELECT gl.game_id,
             SUM(pt.team_id = gm.home_team_id) AS home_goals,
             SUM(pt.team_id = gm.away_team_id) AS away_goals
      FROM goal gl
      JOIN game gm ON gm.game_id = gl.game_id
      JOIN (SELECT player_id, game_id, team_id FROM skater_stats
            UNION ALL
            SELECT player_id, game_id, team_id FROM goalie_stats) pt
        ON pt.player_id = gl.scorer_id AND pt.game_id = gl.game_id
      GROUP BY gl.game_id) c
    ON c.game_id = g.game_id
  WHERE COALESCE(c.home_goals, 0) <>
          g.home_score - (g.outcome = 'SO' AND g.home_score > g.away_score)
     OR COALESCE(c.away_goals, 0) <>
          g.away_score - (g.outcome = 'SO' AND g.away_score > g.home_score);
END$$

-- =====================================================================
-- Stored routines for the administrator's multi-step changes.
-- Each runs in one transaction: all steps succeed or none do.
-- =====================================================================

-- Rule 26 workflow (Admin Tools, "record a trade"): end the player's
-- current assignment the day before the trade and start a new one.
CREATE PROCEDURE record_trade(IN p_player_id INT, IN p_new_team_id INT, IN p_trade_date DATE)
BEGIN
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    ROLLBACK;
    RESIGNAL;
  END;

  START TRANSACTION;
  UPDATE roster_assignment
     SET end_date = p_trade_date - INTERVAL 1 DAY
   WHERE player_id = p_player_id AND end_date IS NULL;
  INSERT INTO roster_assignment (player_id, start_date, team_id)
  VALUES (p_player_id, p_trade_date, p_new_team_id);
  COMMIT;
END$$

-- Rule 35 (controlled deletion, Admin Tools "delete an erroneous game"):
-- games cannot be deleted directly while statistics or goals refer to
-- them, so this routine removes the dependents first, then the game.
-- Assists go with their goals by ON DELETE CASCADE.
CREATE PROCEDURE delete_game(IN p_game_id INT)
BEGIN
  DECLARE EXIT HANDLER FOR SQLEXCEPTION
  BEGIN
    ROLLBACK;
    RESIGNAL;
  END;

  START TRANSACTION;
  DELETE FROM goal         WHERE game_id = p_game_id;
  DELETE FROM skater_stats WHERE game_id = p_game_id;
  DELETE FROM goalie_stats WHERE game_id = p_game_id;
  DELETE FROM game         WHERE game_id = p_game_id;
  COMMIT;
END$$

DELIMITER ;
