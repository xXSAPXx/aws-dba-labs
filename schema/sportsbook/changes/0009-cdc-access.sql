--liquibase formatted sql

--changeset lab:0009-cdc-access
--comment: Change data capture (debezium, created by Ansible with its global privileges, a member of sportsbook_cdc): it reads these tables once for its full copy, then follows their changes in the binlog. The binlog itself shows it every table's changes; these grants only limit the full copy.
GRANT SELECT ON sportsbook.bets TO sportsbook_cdc;
GRANT SELECT ON sportsbook.bet_selections TO sportsbook_cdc;
GRANT SELECT ON sportsbook.payments TO sportsbook_cdc;
GRANT SELECT ON sportsbook.wallet_transactions TO sportsbook_cdc;
--rollback REVOKE ALL PRIVILEGES, GRANT OPTION FROM sportsbook_cdc;
