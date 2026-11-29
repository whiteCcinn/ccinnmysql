import Foundation
import Testing
@testable import CcinnMysqlKit

/// Completion inside the bodies of triggers, routines and events, whose statements have `;` of their own.
@Suite("Completion in routine bodies")
struct CompletionRoutineTests {
    @Test func theRowsOfATriggerAreSeenInEveryStatementOfItsBody() {
        let header = "CREATE TRIGGER t BEFORE UPDATE ON orders FOR EACH ROW BEGIN "
        let columns: [String] = CompletionCandidatesTests.columns("SELECT | FROM orders")
        #expect(!columns.isEmpty)
        for body in [
            "SET NEW.| = 1; END", "SET @x = 1; SET NEW.|", "SET @x = 1; SET NEW.| = 2; SET @y = 3; END",
            "IF OLD.id = 1 THEN SET @x = 1; SET NEW.| = 2; END IF; END", "SET @x = CASE WHEN 1 THEN 2 END; SET @y = OLD.|; END",
            "CASE 1 WHEN 1 THEN SET @x = 1; ELSE SET @x = NEW.|; END CASE; END", "BEGIN SET @x = 1; END; SET @y = NEW.|; END",
            "SET @x = IF(1, 2, 3); SET @x = NEW.|; END", "l: LOOP SET @x = 1; LEAVE l; END LOOP l; SET @y = NEW.|; END",
            "WHILE 1 DO SET @x = REPEAT('a', 2); END WHILE; SET @y = OLD.|",
            "SET @x = (SELECT CASE WHEN 1 THEN IF(1, 2, 3) ELSE REPEAT('a', 2) END); SET @y = NEW.|; END",
            "SET @x = 1; UPDATE customers c SET c.city = NEW.| WHERE c.id = 1; END",
            "l: LOOP IF 1 THEN LEAVE l; END IF; END LOOP; SET @y = NEW.|; END", "SET @x = OLD.end; SET @y = NEW.|; END",
        ] {
            #expect(CompletionCandidatesTests.columns(header + body).sorted() == columns.sorted(), "\(body)")
        }
    }

    @Test func aBodyWithoutBegin() {
        let header = "CREATE DEFINER = a@localhost TRIGGER t BEFORE UPDATE ON orders FOR EACH ROW "
        let columns: [String] = CompletionCandidatesTests.columns("SELECT | FROM orders")
        for body in ["IF 1 THEN SET @x = 1; SET NEW.| = 2; END IF", "FOLLOWS other IF 1 THEN SET @x = 1; SET NEW.| = 2; END IF"] {
            #expect(CompletionCandidatesTests.columns(header + body).sorted() == columns.sorted(), "\(body)")
        }
    }

    @Test func aBodyEndsWhereItsBeginDoes() {
        let trigger = "CREATE TRIGGER t BEFORE UPDATE ON orders FOR EACH ROW BEGIN SET @x = 1; SET @y = 2; END; "
        #expect(CompletionCandidatesTests.columns(trigger + "SELECT NEW.|").isEmpty)
        #expect(CompletionCandidatesTests.columns(trigger + "SELECT | FROM customers") == CompletionCandidatesTests.columns("SELECT | FROM customers"))
        #expect(CompletionCandidatesTests.columns("SELECT 1; " + trigger + "SELECT | FROM customers; SELECT 2")
            == CompletionCandidatesTests.columns("SELECT | FROM customers"))
        // No body at all, and one that is a single statement.
        let table = "CREATE TABLE event (begin INT); SELECT | FROM customers"
        #expect(CompletionCandidatesTests.columns(table) == CompletionCandidatesTests.columns("SELECT | FROM customers"))
        let single = "CREATE TRIGGER t BEFORE INSERT ON orders FOR EACH ROW SET NEW.id = 1; SELECT | FROM customers"
        #expect(CompletionCandidatesTests.columns(single) == CompletionCandidatesTests.columns("SELECT | FROM customers"))
    }

    @Test func queriesOfABodySeeTheirOwnTables() {
        let body = "CREATE PROCEDURE p(IN a INT) BEGIN DECLARE v INT DEFAULT 0; SELECT 1 INTO v; SELECT | FROM customers c; DELETE FROM orders; END"
        #expect(CompletionCandidatesTests.columns(body) == CompletionCandidatesTests.columns("SELECT | FROM customers c"))
    }

    @Test func statementsAndTheirEnds() {
        CompletionPositionTests.check("""
        CREATE PROCEDURE p() BEGIN | => statementStart @1 ; ^SELECT, SET, IF, DECLARE, END, -ELSE, -WORK
        CREATE PROCEDURE p() BEGIN DECLARE v INT; | => statementStart @1 ; DECLARE, END
        CREATE PROCEDURE p() BEGIN SET @x = 1; | => statementStart @1 ; END, IF, -DECLARE, -ELSE
        CREATE PROCEDURE p() BEGIN DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; | => statementStart @1 ; END, -DECLARE
        CREATE PROCEDURE p() BEGIN DECLARE EXIT HANDLER FOR SQLEXCEPTION BEGIN ROLLBACK; END; | => statementStart @1 ; DECLARE, END
        CREATE PROCEDURE p() BEGIN IF 1 THEN | => statementStart @1 ; SELECT, -ELSE, -END IF, -DECLARE
        CREATE PROCEDURE p() BEGIN IF 1 THEN SET @x = 1; | => statementStart @1 ; ELSE, ELSEIF, END IF, -END
        CREATE PROCEDURE p() BEGIN IF 1 THEN SET @x = 1; ELSE SET @x = 2; | => statementStart @1 ; END IF, -ELSE, -ELSEIF
        CREATE PROCEDURE p() BEGIN IF 1 THEN SET @x = 1; ELSE SET @x = 2; END | => keywords @1 ; ^IF
        CREATE PROCEDURE p() BEGIN IF 1 THEN SET @x = 1; END | => keywords @1 ; ^IF, -CASE
        CREATE PROCEDURE p() BEGIN IF 1 THEN SET @x = 1; END IF | => nothing @1
        CREATE PROCEDURE p() BEGIN IF 1 THEN SET @x = 1; END IF; | => statementStart @1 ; END, -END IF, -ELSE
        CREATE PROCEDURE p() BEGIN IF 1 THEN SET @x = 1; END IF; END | => nothing @1
        CREATE PROCEDURE p() BEGIN REPEAT SET @x = 1; | => statementStart @1 ; UNTIL, -END
        CREATE PROCEDURE p() BEGIN REPEAT SET @x = 1; UNTIL 1 | => keywords @1 ; END REPEAT, -THEN
        CREATE PROCEDURE p() BEGIN l: | => statementStart @1 ; ^BEGIN, LOOP, REPEAT, WHILE, -SELECT
        CREATE PROCEDURE p() BEGIN CASE 1 WHEN 1 THEN SET @x = 1; | => statementStart @1 ; WHEN, ELSE, END CASE
        CREATE PROCEDURE p() BEGIN WHILE 1 DO SET @x = 1; END | => keywords @1 ; ^WHILE, -IF
        CREATE PROCEDURE p() BEGIN SET v = | => operand(other) @1 ; -DEFAULT, NULL
        CREATE PROCEDURE p() | => keywords ; ^BEGIN, DETERMINISTIC, NOT DETERMINISTIC, -RETURNS, -RETURN
        CREATE PROCEDURE p() NO SQL | => keywords ; ^BEGIN, COMMENT
        CREATE FUNCTION f(| => nothing
        CREATE FUNCTION f(a INT) | => keywords ; ^RETURNS, -BEGIN, -DETERMINISTIC
        CREATE FUNCTION f(a INT) RETURNS INT | => keywords ; ^BEGIN, RETURN, DETERMINISTIC, -RETURNS
        ALTER PROCEDURE p | => keywords ; COMMENT, SQL SECURITY INVOKER, -BEGIN, -DETERMINISTIC
        ALTER PROCEDURE p COMMENT 'x' | => keywords ; SQL SECURITY INVOKER
        CREATE EVENT e | => keywords ; ^ON SCHEDULE EVERY, -DO, -RENAME TO, -ENABLE
        CREATE EVENT e ON | => keywords ; ^SCHEDULE EVERY, -COMPLETION PRESERVE
        CREATE EVENT e ON SCHEDULE EVERY 1 DAY | => keywords ; ^STARTS, ENDS, DO, -ON SCHEDULE AT, -RENAME TO
        CREATE EVENT e ON SCHEDULE EVERY 1 DAY STARTS '2030-01-01' | => keywords ; ENDS, DO, -STARTS
        CREATE EVENT e ON SCHEDULE AT '2030-01-01' | => keywords ; ON COMPLETION PRESERVE, DO, -STARTS
        CREATE EVENT e ON SCHEDULE AT '2030-01-01' ON COMPLETION PRESERVE | => keywords ; ^ENABLE, DO, -ON COMPLETION NOT PRESERVE
        CREATE EVENT e ON SCHEDULE AT '2030-01-01' DISABLE | => keywords ; ^ON SLAVE, ON REPLICA, COMMENT, DO, -ENABLE
        CREATE EVENT e ON SCHEDULE AT '2030-01-01' COMMENT | => nothing
        CREATE EVENT e ON SCHEDULE AT '2030-01-01' COMMENT 'x' | => keywords ; ^DO, -COMMENT, -ENABLE
        ALTER EVENT e | => keywords ; ^ON SCHEDULE EVERY, RENAME TO, DO, -STARTS
        ALTER EVENT e RENAME TO | => nothing
        ALTER EVENT e RENAME TO f | => keywords ; ^ENABLE, DO, -RENAME TO, -ON SCHEDULE AT
        CREATE FUNCTION f() RETURNS INT RETURN | => operand(other) item @1
        CREATE EVENT e ON SCHEDULE EVERY 1 DAY DO BEGIN SET @x = 1; | => statementStart @1 ; END
        CREATE PROCEDURE p() BEGIN SET @x = 1; | => statementStart @1 ; CREATE TABLE, COMMIT, -USE, -LOCK TABLES
        CREATE TRIGGER t BEFORE INSERT ON o FOR EACH ROW | => statementStart ; ^BEGIN, SET, IF, -CREATE TABLE, -COMMIT, -LOCK TABLES
        SELECT 1; | => statementStart ; ^SELECT, -END, -IF
        """)
    }
}
