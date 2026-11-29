import Testing
@testable import CcinnMysqlKit

/// What the grammar lets follow where inside CREATE, ALTER and the statements about the server: the keywords of a place
/// are those that can stand there, not all those of the statement. Written as `CompletionPositionTests.check` reads it.
@Suite("Completion of definitions and administration")
struct CompletionDefinitionTests {
    @Test func columns() {
        CompletionPositionTests.check("""
        CREATE TABLE t (a INT | => keywords ; ^NOT NULL, UNSIGNED, GENERATED ALWAYS AS, -CHARACTER SET, -STORED, -ENFORCED, -ON DELETE, -MATCH
        CREATE TABLE t (a INT NOT | => keywords ; ^NULL, -ENFORCED
        CREATE TABLE t (a INT NOT NULL | => keywords ; DEFAULT, -NOT NULL, -NULL, -UNSIGNED, -AS, -GENERATED ALWAYS AS
        CREATE TABLE t (a INT NULL | => keywords ; DEFAULT, -NOT NULL, -NULL
        CREATE TABLE t (a INT DEFAULT 1 COMMENT 'x' | => keywords ; NOT NULL, -DEFAULT, -DEFAULT CURRENT_TIMESTAMP, -COMMENT
        CREATE TABLE t (a INT UNSIGNED | => keywords ; ZEROFILL, NOT NULL, -UNSIGNED, -SIGNED
        CREATE TABLE t (a INT AUTO_INCREMENT PRIMARY KEY | => keywords ; -AUTO_INCREMENT, -PRIMARY KEY, -KEY, -DEFAULT, UNIQUE KEY
        CREATE TABLE t (a JSON | => keywords ; -UNSIGNED, -CHARACTER SET, -BINARY
        CREATE TABLE t (n VARCHAR | => nothing
        CREATE TABLE t (n ENUM | => nothing
        CREATE TABLE t (n TEXT | => keywords ; CHARACTER SET, COLLATE, -UNSIGNED
        CREATE TABLE t (n VARCHAR(10) | => keywords ; ^NOT NULL, CHARACTER SET, BINARY, -UNSIGNED, -ZEROFILL
        CREATE TABLE t (n VARCHAR(10) CHARACTER | => keywords ; SET
        CREATE TABLE t (n VARCHAR(10) CHARACTER SET | => characterSet ; -DEFAULT
        CREATE TABLE t (n VARCHAR(10) CHARACTER SET utf8mb4 | => keywords ; COLLATE, BINARY, NOT NULL, -CHARACTER SET, -CHARSET
        CREATE TABLE t (n VARCHAR(10) COLLATE utf8mb4_bin | => keywords ; NOT NULL, GENERATED ALWAYS AS, -COLLATE, -CHARACTER SET, -BINARY
        CREATE TABLE t (g INT AS | => nothing
        CREATE TABLE t (g INT GENERATED | => keywords ; ^ALWAYS AS
        CREATE TABLE t (g INT AS (1) | => keywords ; ^STORED, VIRTUAL, NOT NULL, -DEFAULT, -AS, -AUTO_INCREMENT, -ON UPDATE CURRENT_TIMESTAMP
        CREATE TABLE t (g INT AS (1) STORED | => keywords ; NOT NULL, -VIRTUAL, -STORED, -DEFAULT
        CREATE TABLE t (a INT CHECK (a > 0) | => keywords ; ^NOT ENFORCED, ENFORCED, NOT NULL
        CREATE TABLE t (a INT CHECK (a > 0) NOT | => keywords ; NULL, ENFORCED
        CREATE TABLE t (a INT CHECK (a > 0) NOT ENFORCED | => keywords ; NOT NULL, -ENFORCED, -NOT ENFORCED
        CREATE TABLE t (a INT CONSTRAINT | => keywords ; ^CHECK
        CREATE TABLE t (a INT CONSTRAINT c | => keywords ; ^CHECK
        CREATE TABLE t (a DATETIME ON | => keywords ; ^UPDATE CURRENT_TIMESTAMP, -DELETE
        CREATE TABLE t (a DATETIME ON UPDATE | => keywords ; ^CURRENT_TIMESTAMP, -CASCADE
        CREATE TABLE t (a DATETIME(3) ON UPDATE CURRENT_TIMESTAMP(3) | => keywords ; DEFAULT, -ON UPDATE CURRENT_TIMESTAMP
        CREATE TABLE t (a DATETIME DEFAULT CURRENT_TIMESTAMP | => keywords ; ^NOT NULL, ON UPDATE CURRENT_TIMESTAMP, -DEFAULT
        CREATE TABLE t (a INT REFERENCES u | => keywords ; ON DELETE
        CREATE TABLE t (a INT REFERENCES u (a) | => keywords ; ^ON DELETE, MATCH FULL, -NOT NULL
        CREATE TABLE t (a INT REFERENCES u (a) ON DELETE CASCADE | => keywords ; ^ON UPDATE, -ON DELETE, -MATCH FULL
        CREATE TABLE t (a INT REFERENCES u (a) ON DELETE CASCADE ON | => keywords ; ^UPDATE, -DELETE
        ALTER TABLE t ADD a INT | => keywords ; FIRST, AFTER, REFERENCES
        ALTER TABLE t ADD a INT NOT NULL FIRST | => nothing
        ALTER TABLE t ADD a INT AFTER b | => nothing
        ALTER TABLE t ADD a INT REFERENCES u (a) | => keywords ; ON DELETE, AFTER
        ALTER TABLE t ADD (a INT | => keywords ; NOT NULL, -AFTER
        ALTER TABLE t MODIFY a INT | => keywords ; AFTER, UNSIGNED, -REFERENCES
        ALTER TABLE t CHANGE a b INT NOT NULL | => keywords ; AFTER, -REFERENCES
        """)
    }

    @Test func indexesAndConstraints() {
        CompletionPositionTests.check("""
        CREATE TABLE t (| => keywords ; LIKE, -PERIOD FOR SYSTEM_TIME
        CREATE TABLE t (a INT, | => keywords ; ^PRIMARY KEY, -LIKE
        CREATE TABLE t (LIKE u | => nothing
        CREATE TABLE t (LIKE u) | => nothing
        CREATE TABLE t (KEY | => keywords ; USING BTREE
        CREATE TABLE t (KEY k | => keywords ; ^USING BTREE, USING HASH, -COMMENT, -ON
        CREATE TABLE t (KEY k USING | => keywords ; ^BTREE, HASH
        CREATE TABLE t (KEY k USING BTREE | => nothing
        CREATE TABLE t (KEY k (a | => keywords ; ^ASC, DESC
        CREATE TABLE t (KEY k (a(5) DESC | => nothing
        CREATE TABLE t (KEY k (a) | => keywords ; USING BTREE, COMMENT, VISIBLE, KEY_BLOCK_SIZE, -WITH PARSER, -ALGORITHM, -LOCK
        CREATE TABLE t (KEY k (a) USING BTREE | => keywords ; COMMENT, -ON, -USING HASH
        CREATE TABLE t (KEY k (a) COMMENT 'x' | => keywords ; VISIBLE, -COMMENT
        CREATE TABLE t (KEY k (a) VISIBLE | => keywords ; COMMENT, -INVISIBLE, -VISIBLE
        CREATE TABLE t (KEY k (a) KEY_BLOCK_SIZE | => nothing
        CREATE TABLE t (PRIMARY KEY (a) | => keywords ; COMMENT, USING BTREE
        CREATE TABLE t (FULLTEXT KEY | => nothing
        CREATE TABLE t (FULLTEXT KEY f | => nothing
        CREATE TABLE t (FULLTEXT KEY f (a) | => keywords ; WITH PARSER, COMMENT, -USING BTREE
        CREATE TABLE t (FULLTEXT KEY f (a) WITH PARSER | => nothing
        CREATE TABLE t (FULLTEXT KEY f (a) WITH PARSER ngram | => keywords ; COMMENT, -WITH PARSER
        CREATE TABLE t (SPATIAL INDEX s (a) | => keywords ; COMMENT, -USING BTREE, -WITH PARSER
        CREATE TABLE t (FOREIGN KEY | => nothing
        CREATE TABLE t (FOREIGN KEY f | => nothing
        CREATE TABLE t (FOREIGN KEY (a | => keywords ; none
        CREATE TABLE t (FOREIGN KEY (a) REFERENCES u (a) MATCH | => keywords ; ^FULL, PARTIAL
        CREATE TABLE t (FOREIGN KEY (a) REFERENCES u (a) MATCH FULL | => keywords ; ^ON DELETE, -MATCH FULL, -MATCH SIMPLE
        CREATE TABLE t (FOREIGN KEY (a) REFERENCES u (a) ON UPDATE SET NULL ON DELETE CASCADE | => keywords ; none
        CREATE TABLE t (CHECK (a > 0) | => keywords ; ^NOT ENFORCED, ENFORCED
        CREATE TABLE t (CHECK (a > 0) ENFORCED | => nothing
        CREATE INDEX i ON t ((a + 1) | => keywords ; ^ASC, DESC
        CREATE INDEX i ON t ((a + 1) DESC | => nothing
        CREATE INDEX i USING BTREE | => keywords ; ^ON
        CREATE INDEX i ON t (a) | => keywords ; COMMENT, ALGORITHM, LOCK, -WITH PARSER
        CREATE INDEX i ON t (a) ALGORITHM = INPLACE | => keywords ; LOCK, -ALGORITHM, -COMMENT, -USING BTREE
        CREATE FULLTEXT INDEX i | => keywords ; ^ON, -USING BTREE
        CREATE FULLTEXT INDEX i ON t (a) | => keywords ; WITH PARSER, -USING BTREE
        CREATE FULLTEXT INDEX i ON t (a | => keywords ; none
        DROP INDEX i ON t | => keywords ; ^ALGORITHM, LOCK
        DROP INDEX i ON t ALGORITHM = INPLACE | => keywords ; LOCK, -ALGORITHM
        """)
    }

    @Test func tableOptionsAndPartitions() {
        CompletionPositionTests.check("""
        CREATE TABLE t (a INT) ENGINE = InnoDB | => keywords ; DEFAULT CHARSET, -ENGINE
        CREATE TABLE t (a INT) DEFAULT CHARSET = utf8mb4 | => keywords ; COLLATE, -DEFAULT CHARSET, -CHARACTER SET, -CHARSET
        CREATE TABLE t (a INT) IGNORE | => keywords ; ^SELECT, AS, -ENGINE
        CREATE TABLE t (a INT) CHARACTER SET | => characterSet ; -DEFAULT
        CREATE TABLE t (a INT) PARTITION BY | => keywords ; ^RANGE, LIST COLUMNS, LINEAR KEY, -PARTITIONS, -SUBPARTITION BY
        CREATE TABLE t (a INT) PARTITION BY RANGE | => keywords ; ^COLUMNS
        CREATE TABLE t (a INT) PARTITION BY RANGE (| => column.ddl(t) ; -PARTITION
        CREATE TABLE t (a INT) PARTITION BY RANGE (a | => keywords ; DIV, -IN, -AND, -LIKE
        CREATE TABLE t (a INT) PARTITION BY RANGE (a) | => keywords ; ^PARTITIONS, SUBPARTITION BY, -RANGE, -SUBPARTITIONS
        CREATE TABLE t (a INT) PARTITION BY RANGE COLUMNS (a | => keywords ; none
        CREATE TABLE t (a INT) PARTITION BY RANGE COLUMNS (a, | => column.ddl(t)[a]
        CREATE TABLE t (a INT) PARTITION BY HASH (a) | => keywords ; ^PARTITIONS
        CREATE TABLE t (a INT) PARTITION BY KEY (| => column.ddl(t)
        CREATE TABLE t (a INT) PARTITION BY LINEAR | => keywords ; ^HASH, KEY
        CREATE TABLE t (a INT) PARTITION BY HASH (a) PARTITIONS | => nothing
        CREATE TABLE t (a INT) PARTITION BY HASH (a) PARTITIONS 4 | => keywords ; -PARTITIONS, AS, SELECT
        CREATE TABLE t (a INT) PARTITION BY LIST (a) SUBPARTITION BY | => keywords ; ^HASH, KEY, LINEAR HASH, -RANGE
        CREATE TABLE t (a INT) PARTITION BY LIST (a) SUBPARTITION BY HASH (a) | => keywords ; ^SUBPARTITIONS, -PARTITIONS
        CREATE TABLE t (a INT) PARTITION BY RANGE (a) (| => keywords ; ^PARTITION
        CREATE TABLE t (a INT) PARTITION BY RANGE (a) (PARTITION | => nothing
        CREATE TABLE t (a INT) PARTITION BY RANGE (a) (PARTITION p | => keywords ; ^VALUES LESS THAN, VALUES IN, ENGINE
        CREATE TABLE t (a INT) PARTITION BY RANGE (a) (PARTITION p VALUES | => keywords ; ^LESS THAN, IN
        CREATE TABLE t (a INT) PARTITION BY RANGE (a) (PARTITION p VALUES LESS THAN | => keywords ; ^MAXVALUE, -VALUES IN
        CREATE TABLE t (a INT) PARTITION BY RANGE (a) (PARTITION p VALUES LESS THAN (10) | => keywords ; ^ENGINE, COMMENT, -VALUES LESS THAN
        CREATE TABLE t (a INT) PARTITION BY RANGE (a) (PARTITION p VALUES LESS THAN (10) ENGINE = | => engine
        CREATE TABLE t (a INT) PARTITION BY RANGE (a) (PARTITION p VALUES LESS THAN (10), | => keywords ; ^PARTITION
        CREATE TABLE t (a INT) PARTITION BY RANGE (a) (PARTITION p VALUES LESS THAN (10) (| => keywords ; ^SUBPARTITION
        CREATE TABLE t (a INT) PARTITION BY RANGE (a) (PARTITION p VALUES LESS THAN (10)) | => keywords ; AS, SELECT, -RANGE, -PARTITIONS
        CREATE TABLE t (a INT) PARTITION BY RANGE (a) (PARTITION p VALUES LESS THAN (10)) AS SELECT | => operand(select) item @1
        """)
    }

    @Test func alterations() {
        CompletionPositionTests.check("""
        ALTER TABLE t | => keywords ; ADD PARTITION, DISCARD TABLESPACE, -AS, -SELECT, -IGNORE, -REPLACE
        ALTER TABLE t ADD a INT, | => keywords ; ^ADD COLUMN, ENGINE, -PARTITION BY, -ADD PARTITION, -DISCARD TABLESPACE, -REMOVE PARTITIONING
        ALTER TABLE t ADD a INT, ADD | => keywords ; ^COLUMN, -PARTITION
        ALTER TABLE t DROP a, DROP | => column.ddl(t) ; ^COLUMN, -PARTITION
        ALTER TABLE t ALTER a SET DEFAULT | => keywords ; ^NULL, -CURRENT_TIMESTAMP
        ALTER TABLE t ORDER BY | => column.ddl(t)
        ALTER TABLE t ORDER BY a | => keywords ; ^ASC, DESC
        ALTER TABLE t ORDER BY a, | => column.ddl(t)[a]
        ALTER TABLE t ADD FULLTEXT INDEX f | => nothing
        ALTER TABLE t DROP PARTITION | => nothing
        ALTER DATABASE d | => keywords ; CHARACTER SET, READ ONLY
        CREATE DATABASE d | => keywords ; CHARACTER SET, -READ ONLY
        CREATE DATABASE d CHARACTER SET utf8mb4 | => keywords ; COLLATE, -CHARACTER SET
        """)
    }

    @Test func prefixes() {
        CompletionPositionTests.check("""
        CREATE OR REPLACE | => keywords ; ^VIEW, ALGORITHM, DEFINER, SQL SECURITY DEFINER, -TABLE IF NOT EXISTS
        CREATE OR REPLACE ALGORITHM = MERGE | => keywords ; ^VIEW, DEFINER, SQL SECURITY DEFINER, -ALGORITHM, -TABLE, -TRIGGER
        CREATE ALGORITHM = MERGE DEFINER = a | => keywords ; ^VIEW, SQL SECURITY INVOKER, -DEFINER, -TRIGGER
        CREATE DEFINER = a | => keywords ; VIEW, PROCEDURE, FUNCTION, TRIGGER, EVENT, SQL SECURITY DEFINER, -TABLE, -ALGORITHM, -DEFINER
        CREATE DEFINER = a SQL SECURITY INVOKER | => keywords ; ^VIEW, -PROCEDURE, -SQL SECURITY DEFINER
        CREATE OR REPLACE ALGORITHM = MERGE VIEW | => nothing
        CREATE DEFINER = a TRIGGER | => keywords ; IF NOT EXISTS
        ALTER DEFINER = a | => keywords ; VIEW, EVENT, -TABLE
        CREATE ROLE r | => nothing
        CREATE USER u IDENTIFIED BY 'x' | => keywords ; REQUIRE SSL, DEFAULT ROLE, -IDENTIFIED BY
        ALTER USER u IDENTIFIED BY 'x' | => keywords ; PASSWORD EXPIRE, -IDENTIFIED WITH, -DEFAULT ROLE
        ALTER USER u DEFAULT ROLE r | => nothing
        DROP TABLE a, | => table.base ; none
        DROP VIEW IF EXISTS a, | => table.view ; none
        RENAME TABLE a TO b, | => table.target ; none
        """)
    }

    @Test func administration() {
        CompletionPositionTests.check("""
        SHOW | => keywords ; -TRIGGER, -EVENT, -COUNT
        SHOW INDEX FROM t | => keywords ; ^FROM, IN, WHERE, -LIKE
        SHOW COLUMNS FROM t | => keywords ; LIKE
        SET @a = 1, | => keywords ; SESSION, GLOBAL, NAMES, -TRANSACTION READ ONLY, -DEFAULT ROLE
        SET @a = 1, SESSION | => nothing
        SET @a = | => operand(other) ; NULL, -ON, -DEFAULT
        SET @@session.a = | => operand(other) ; ^DEFAULT, ON
        GRANT ALL ON *.| => nothing
        GRANT ALL ON *.* | => keywords ; ^TO
        BEGIN | => keywords ; ^WORK, NOT ATOMIC, -SELECT
        BEGIN WORK | => nothing
        CREATE PROCEDURE p() BEGIN | => statementStart @1 ; SELECT, -WORK
        FLUSH LOCAL | => keywords ; TABLES, -LOCAL, -NO_WRITE_TO_BINLOG
        CHECK | => keywords ; ^TABLE, -LOCAL TABLE
        CHECKSUM | => keywords ; ^TABLE, -LOCAL TABLE
        OPTIMIZE | => keywords ; ^TABLE, LOCAL TABLE
        GRANT SELECT, | => keywords ; ^SELECT, -ALL, -ALL PRIVILEGES, -PROXY
        GRANT SELECT (a, b) | => keywords ; ^ON
        GRANT SELECT (a, b), | => keywords ; ^SELECT
        GRANT ALL | => keywords ; ^PRIVILEGES, ON, -TO
        GRANT ALL PRIVILEGES | => keywords ; ^ON, -TO
        REVOKE ALL PRIVILEGES, | => keywords ; ^GRANT OPTION, -SELECT
        REVOKE ALL PRIVILEGES, GRANT OPTION | => keywords ; ^FROM, -ON
        GRANT SELECT ON t TO u | => keywords ; ^WITH GRANT OPTION, -WITH ADMIN OPTION
        GRANT reader TO u | => keywords ; ^WITH ADMIN OPTION, -WITH GRANT OPTION
        """)
    }
}
