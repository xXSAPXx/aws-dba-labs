--liquibase formatted sql

-- SPOILERS: data for the back office exercises (see README, "Exercises"). Its queries are in tools/sportsbook/backoffice.py.
-- After the bets (1004) and before the money (1005), which is generated from the bets: wallets and ledger still add up.

--changeset lab:1004b-data-bot-player context:data
--comment: One player, a bot, places every fifth bet: the last generated player.
UPDATE bets SET player_id = (SELECT MAX(id) FROM players) WHERE id % 5 = 0;
--rollback SELECT 1;

--changeset lab:1004b-data-high-stakes context:data
--comment: High rollers could stake 2,500 until 26 days ago: one in a hundred of the bets before that.
UPDATE bets
SET stake = 2500,
    potential_payout = ROUND(2500 * total_odds, 2),
    payout = IF(status = 'won', ROUND(2500 * total_odds, 2), 0)
WHERE id % 100 = 1 AND placed_at < NOW(3) - INTERVAL 26 DAY;
--rollback SELECT 1;
