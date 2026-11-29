import Foundation
import Testing
@testable import CcinnMysqlKit

/// What may stand at a cursor: the slot, its block, and the keywords.
@Suite("Completion position")
struct CompletionPositionTests {
    // MARK: Expressions

    @Test func operandsAndWhatFollowsThem() {
        Self.check("""
        SELECT * FROM t WHERE | => operand(where) item ; ^NOT, EXISTS, CASE, -AND, -IN
        SELECT * FROM t WHERE a | => keywords ; ^IN, LIKE, IS NULL, BETWEEN, AND, OR, GROUP BY, ORDER BY, LIMIT, -CASE
        SELECT * FROM t WHERE a = | => operand(where) cmp=a eq ; ^NULL, TRUE, CASE, ANY, -AND
        SELECT * FROM t WHERE a LIKE | => operand(where) cmp=a ; -ANY
        SELECT * FROM t WHERE a = 1 + | => operand(where) ; -ANY
        SELECT * FROM t WHERE a > NOW() - INTERVAL | => operand(where) ; -ANY
        SELECT * FROM t WHERE a = 1 | => keywords ; ^AND, OR, GROUP BY, ORDER BY, LIMIT, UNION ALL, -CASE, -WHERE
        SELECT * FROM t WHERE a = 1 AND | => operand(where) item
        SELECT * FROM t WHERE a = 1 OR b | => keywords ; ^IN
        SELECT * FROM t WHERE a = 1 XOR | => operand(where) item
        SELECT * FROM t WHERE a = 1 && | => operand(where) item
        SELECT * FROM t WHERE o.status = | => operand(where) cmp=o.status eq
        SELECT * FROM t WHERE shop.o.status <> | => operand(where) cmp=shop.o.status eq
        SELECT * FROM t WHERE `odd name` != | => operand(where) cmp=odd name eq
        SELECT * FROM t WHERE a <=> | => operand(where) cmp=a eq
        SELECT * FROM t WHERE a > | => operand(where) cmp=a
        SELECT * FROM t WHERE a + 1 = | => operand(where)
        SELECT * FROM t WHERE a + b = | => operand(where)
        SELECT * FROM t WHERE -a = | => operand(where)
        SELECT * FROM t WHERE LOWER(a) = | => operand(where)
        SELECT * FROM t WHERE 1 = | => operand(where)
        SELECT * FROM t WHERE a + | => operand(where)
        SELECT * FROM t WHERE a = b + | => operand(where)
        SELECT * FROM t WHERE NOT | => operand(where) item ; EXISTS
        SELECT * FROM t WHERE a NOT | => keywords ; ^IN, LIKE, BETWEEN, REGEXP, -AND
        SELECT * FROM t WHERE a IS | => keywords ; ^NULL, NOT NULL, TRUE
        SELECT * FROM t WHERE a IS NOT | => keywords ; ^NULL, TRUE
        SELECT * FROM t WHERE a IS NOT NULL | => keywords ; ^AND, OR, GROUP BY
        SELECT * FROM t WHERE a LIKE | => operand(where) cmp=a
        SELECT * FROM t WHERE a NOT LIKE | => operand(where) cmp=a
        SELECT * FROM t WHERE a LIKE 'x' | => keywords ; ^AND, ESCAPE
        SELECT * FROM t WHERE a LIKE 'x' ESCAPE | => operand(where)
        SELECT * FROM t WHERE a REGEXP | => operand(where) cmp=a
        SELECT * FROM t WHERE a SOUNDS | => keywords ; ^LIKE
        SELECT * FROM t WHERE a BETWEEN | => operand(where) cmp=a
        SELECT * FROM t WHERE a BETWEEN 1 | => keywords ; ^AND, -OR
        SELECT * FROM t WHERE a BETWEEN 1 AND | => operand(where) cmp=a
        SELECT * FROM t WHERE a BETWEEN 1 AND 2 | => keywords ; ^AND, OR, GROUP BY
        SELECT * FROM t WHERE a BETWEEN 1 AND 2 AND | => operand(where) item
        SELECT * FROM t WHERE (| => operand(where) item ; ^SELECT, WITH, VALUES, NOT
        SELECT * FROM t WHERE (a = 1 | => keywords ; ^AND, OR, -GROUP BY
        SELECT * FROM t WHERE (a = 1 OR | => operand(where) item
        SELECT * FROM t WHERE (a = 1) | => keywords ; ^AND, GROUP BY
        SELECT * FROM t WHERE a = (| => operand(where) cmp=a eq ; ^SELECT
        SELECT * FROM t WHERE a = (SELECT 1) | => keywords ; ^AND
        SELECT * FROM t WHERE f(a) | => keywords ; ^IN
        SELECT * FROM t WHERE 'x' | => keywords ; IN
        SELECT * FROM t WHERE 1 | => keywords
        SELECT * FROM t WHERE NULL | => keywords
        SELECT * FROM t WHERE @x | => keywords
        SELECT * FROM t WHERE ? | => keywords
        SELECT * FROM t WHERE a = :name | => keywords ; ^AND
        SELECT * FROM t WHERE a COLLATE | => collation
        SELECT * FROM t WHERE a COLLATE utf8mb4_bin | => keywords ; IN
        SELECT * FROM t WHERE a->'$.x' = | => operand(where)
        SELECT * FROM t WHERE a = 1) AND | => operand(where) item
        SELECT * FROM t WHERE x = CURRENT_DATE | => keywords ; ^AND
        SELECT * FROM t WHERE d > DATE '2024-01-01' | => keywords ; ^AND
        SELECT * FROM t WHERE 3 MEMBER | => keywords ; ^OF
        """)
    }

    @Test func membership() {
        Self.check("""
        SELECT * FROM t WHERE a IN | => nothing
        SELECT * FROM t WHERE a IN (| => operand(where) cmp=a eq ; ^SELECT, WITH, VALUES
        SELECT * FROM t WHERE o.a NOT IN (| => operand(where) cmp=o.a eq ; ^SELECT
        SELECT * FROM t WHERE a IN (1, | => operand(where) cmp=a eq ; -SELECT
        SELECT * FROM t WHERE a IN (1 | => keywords ; -GROUP BY
        SELECT * FROM t WHERE a IN (1, 2) | => keywords ; ^AND, GROUP BY
        SELECT * FROM t WHERE (a, b) IN (| => operand(where) ; ^SELECT
        SELECT * FROM t WHERE EXISTS | => nothing
        SELECT * FROM t WHERE EXISTS (| => keywords ; ^SELECT, WITH, VALUES, TABLE
        SELECT * FROM t WHERE NOT EXISTS (| => keywords ; ^SELECT
        SELECT * FROM t WHERE EXISTS (SELECT 1) | => keywords ; ^AND
        SELECT * FROM t WHERE a > ANY (| => keywords ; ^SELECT
        SELECT * FROM t WHERE a = ALL (SELECT 1) | => keywords ; ^AND
        """)
    }

    /// After a finished predicate MySQL's grammar takes no other one on it, and no arithmetic.
    @Test func whatTheGrammarLetsFollow() {
        Self.check("""
        SELECT * FROM t WHERE a IS NULL | => keywords ; ^AND, IS NOT TRUE, -IN, -LIKE, -BETWEEN, -DIV, -COLLATE, -ESCAPE
        SELECT * FROM t WHERE a IS TRUE | => keywords ; ^AND, -IS NULL, -IN, -DIV
        SELECT * FROM t WHERE a IS NULL = | => operand(where)
        SELECT * FROM t WHERE a IN (1) | => keywords ; ^AND, IS NULL, -IN, -LIKE, -MOD
        SELECT * FROM t WHERE a LIKE 'x' | => keywords ; ^AND, ESCAPE, COLLATE, -IN, -DIV
        SELECT * FROM t WHERE a = 1 | => keywords ; -ESCAPE
        SELECT * FROM t WHERE a LIKE 'x' ESCAPE '!' | => keywords ; ^AND, -ESCAPE, -IN
        SELECT * FROM t WHERE a REGEXP 'x' | => keywords ; ^AND, DIV, -LIKE, -ESCAPE
        SELECT * FROM t WHERE a = ANY | => nothing
        SELECT * FROM t WHERE a > ALL | => nothing
        SELECT * FROM t WHERE a = ANY (SELECT 1) | => keywords ; ^AND, -IN
        SELECT * FROM t WHERE a LIKE 'x' AND b | => keywords ; ^IN, DIV
        SELECT a + | => operand(select) ; EXISTS, -NOT
        SELECT * FROM t WHERE a = | => operand(where) cmp=a eq ; EXISTS, -NOT, -NOT EXISTS
        SELECT * FROM t WHERE NOT | => operand(where) item ; NOT
        SELECT BINARY | => operand(select) ; -NOT
        SELECT CASE WHEN a THEN | => operand(select) ; NOT
        SELECT IF(a, | => operand(select) call=IF ; NOT
        SELECT INTERVAL(1, 2) | => keywords ; ^FROM
        SELECT INTERVAL 1 DAY | => keywords ; none
        SELECT a + INTERVAL 1 DAY | => keywords ; ^FROM, LIKE
        UPDATE t SET a = DEFAULT | => keywords ; ^WHERE, -IN, -AND
        INSERT INTO t VALUES (DEFAULT | => keywords ; none
        SELECT 1 UNION ALL | => keywords ; ^SELECT, -WITH
        SELECT a FROM t ORDER BY a | => keywords ; -UNION ALL
        SELECT a FROM t LIMIT 1 | => keywords ; -UNION, INTO OUTFILE
        SELECT * FROM (SELECT a FROM t | => alias(t) @1 ; UNION ALL, -INTO OUTFILE
        INSERT INTO t SELECT a FROM u | => alias(u) @1 ; -INTO OUTFILE
        SELECT COUNT(* | => keywords ; none
        """)
    }

    /// Every derived table must have an alias.
    @Test func derivedTablesNeedTheirAlias() {
        Self.check("""
        SELECT * FROM (SELECT 1) | => keywords ; ^AS, -WHERE, -JOIN
        SELECT * FROM (SELECT 1) d | => keywords ; ^WHERE, JOIN, -AS
        SELECT * FROM t JOIN (SELECT 1) | => keywords ; ^AS, -ON
        SELECT * FROM t JOIN (SELECT 1) d | => keywords ; ^ON, USING
        SELECT * FROM t JOIN LATERAL (SELECT 1) | => keywords ; ^AS, -ON
        SELECT * FROM ((SELECT 1) | => keywords ; UNION ALL, AS, -WHERE
        """)
    }

    /// Parentheses around a column change nothing; in rows, the columns at the same place are compared.
    @Test func comparedColumnsInParentheses() {
        Self.check("""
        SELECT * FROM t WHERE (o.status) = | => operand(where) cmp=o.status eq
        SELECT * FROM t WHERE ((o.status)) <> | => operand(where) cmp=o.status eq
        SELECT * FROM t WHERE (a) IN (| => operand(where) cmp=a eq
        SELECT * FROM t WHERE (a) LIKE | => operand(where) cmp=a
        SELECT * FROM t WHERE (a + 1) = | => operand(where)
        SELECT * FROM t WHERE (a, b) = | => operand(where)
        SELECT * FROM t WHERE (o.status, o.id) = (| => operand(where) cmp=o.status eq
        SELECT * FROM t WHERE (o.status, o.id) = (1, | => operand(where) cmp=o.id eq
        SELECT * FROM t WHERE (o.status, o.id) < (1, | => operand(where) cmp=o.id
        SELECT * FROM t WHERE (a, b + 1, c) = (1, | => operand(where)
        SELECT * FROM t WHERE (a, b + 1, c) = (1, 2, | => operand(where) cmp=c eq
        SELECT * FROM t WHERE (a, b) = (1, 2, | => operand(where)
        SELECT * FROM t WHERE ROW(a, b) = ROW(1, | => operand(where) cmp=b eq
        SELECT * FROM t WHERE (o.status, o.id) IN (| => operand(where)
        SELECT * FROM t WHERE (o.status, o.id) IN ((| => operand(where) cmp=o.status eq
        SELECT * FROM t WHERE (o.status, o.id) IN ((1, | => operand(where) cmp=o.id eq
        SELECT * FROM t WHERE (o.status, o.id) IN ((1, 2), (3, | => operand(where) cmp=o.id eq
        SELECT * FROM t WHERE (a, b) IN ((1, 2)) AND c = (| => operand(where) cmp=c eq
        SELECT * FROM t WHERE (a) | => keywords ; ^IN
        SELECT * FROM t WHERE (a = 1) | => keywords ; ^AND
        SELECT * FROM t WHERE (a + b) | => keywords ; ^IN
        SELECT * FROM t WHERE (a IS NULL OR b) | => keywords ; ^AND
        """)
    }

    @Test func caseExpressions() {
        Self.check("""
        SELECT CASE | => operand(select) ; ^WHEN
        SELECT CASE a | => keywords ; ^WHEN
        SELECT CASE WHEN | => operand(select) item ; ^NOT
        SELECT CASE WHEN a | => keywords ; ^IN, LIKE, AND, THEN, -FROM
        SELECT CASE WHEN a = | => operand(select) cmp=a eq
        SELECT CASE WHEN a = 1 | => keywords ; ^THEN, AND, OR
        SELECT CASE WHEN a THEN | => operand(select)
        SELECT CASE WHEN a THEN b | => keywords ; ^WHEN, ELSE, END
        SELECT CASE WHEN a THEN b ELSE | => operand(select)
        SELECT CASE WHEN a THEN b ELSE c | => keywords ; ^END
        SELECT CASE WHEN a THEN b END | => keywords ; ^FROM, AS
        SELECT CASE o.status WHEN | => operand(select) cmp=o.status eq
        SELECT CASE o.status WHEN 'x' | => keywords ; ^THEN
        SELECT CASE o.status WHEN 'x' THEN 1 WHEN | => operand(select) cmp=o.status eq
        SELECT CASE WHEN CASE WHEN a THEN b END = | => operand(select)
        SELECT * FROM t WHERE a = CASE WHEN x THEN 1 END | => keywords ; ^AND
        """)
    }

    @Test func calls() {
        Self.check("""
        SELECT COUNT(| => operand(select) call=COUNT ; ^DISTINCT
        SELECT COUNT(DISTINCT | => operand(select) call=COUNT ; -DISTINCT
        SELECT COUNT(DISTINCT a | => keywords
        SELECT IF(a, | => operand(select) call=IF
        SELECT IF(a = | => operand(select) cmp=a eq call=IF
        SELECT COALESCE(a, b) | => keywords ; ^FROM, AS
        SELECT ROUND(SUM(a), | => operand(select) call=ROUND
        SELECT COUNT(a + | => operand(select) call=COUNT
        SELECT shop.f(| => operand(select) call=F
        SELECT * FROM t WHERE DATE(| => operand(where) call=DATE
        SELECT CAST(| => operand(select) call=CAST
        SELECT CAST(a | => keywords ; ^AS
        SELECT CAST(a AS | => dataType ; ^SIGNED, UNSIGNED, CHAR
        SELECT CAST(a AS CHAR(10)) | => keywords ; ^FROM
        SELECT CAST(a AS SIGNED | => keywords ; none
        SELECT CAST(a AS CHAR | => keywords ; ^CHARACTER SET
        SELECT DATE_ADD(a, | => keywords ; ^INTERVAL
        SELECT JSON_VALUE(a, '$.x' | => keywords ; ^RETURNING, NULL ON EMPTY
        SELECT a-> | => nothing
        SELECT MATCH | => nothing
        SELECT SUBSTRING(a FROM 1 | => keywords ; ^FOR
        SELECT POSITION(a | => keywords ; ^IN, -LIKE
        SELECT TIMESTAMPADD(| => unit ; -DAY_HOUR
        SELECT CONVERT(a | => keywords ; ^USING
        SELECT CONVERT(a, | => dataType ; SIGNED
        SELECT CONVERT(a USING | => characterSet
        SELECT JSON_VALUE(a, '$.x' RETURNING | => dataType
        SELECT EXTRACT(| => unit ; DAY, HOUR
        SELECT EXTRACT(YEAR | => keywords ; ^FROM
        SELECT EXTRACT(YEAR FROM | => operand(select) call=EXTRACT
        SELECT TRIM(| => operand(select) call=TRIM ; ^BOTH
        SELECT TRIM(BOTH 'x' FROM | => operand(select) call=TRIM
        SELECT TRIM('x' | => keywords ; ^FROM
        SELECT SUBSTRING(name FROM | => operand(select) call=SUBSTRING
        SELECT POSITION('a' IN | => operand(select) call=POSITION
        SELECT TIMESTAMPDIFF(| => unit ; ^DAY
        SELECT TIMESTAMPDIFF(DAY, | => operand(select) call=TIMESTAMPDIFF
        SELECT DATE_ADD(a, INTERVAL | => operand(select) call=DATE_ADD
        SELECT DATE_ADD(a, INTERVAL 1 | => unit ; ^DAY, HOUR
        SELECT DATE_ADD(a, INTERVAL -1 | => unit
        SELECT DATE_ADD(a, INTERVAL 1 DAY | => keywords
        SELECT NOW() - INTERVAL 1 | => unit
        SELECT NOW() - INTERVAL 1 DAY | => keywords ; ^FROM
        SELECT GROUP_CONCAT(a | => keywords ; ^ORDER BY, SEPARATOR
        SELECT GROUP_CONCAT(a ORDER BY | => operand(select) item call=GROUP_CONCAT
        SELECT GROUP_CONCAT(a ORDER BY b | => keywords ; ^ASC, DESC, SEPARATOR
        SELECT GROUP_CONCAT(a SEPARATOR | => nothing
        SELECT * FROM t WHERE MATCH (| => operand(where) call=MATCH
        SELECT * FROM t WHERE MATCH (a) | => keywords ; ^AGAINST
        SELECT * FROM t WHERE MATCH (a) AGAINST ('x' | => keywords ; ^IN BOOLEAN MODE
        SELECT * FROM t WHERE MATCH (a) AGAINST ('x' IN | => keywords ; ^BOOLEAN MODE
        SELECT * FROM t WHERE MATCH (a) AGAINST ('x' IN BOOLEAN MODE) | => keywords ; ^AND
        SELECT ROW(| => operand(select) item
        """)
    }

    @Test func windows() {
        Self.check("""
        SELECT ROW_NUMBER() | => keywords ; ^OVER
        SELECT SUM(a) | => keywords ; ^FROM, OVER
        SELECT SUM(a) OVER | => window
        SELECT SUM(a) OVER (| => window ; ^PARTITION BY, ORDER BY, ROWS
        SELECT SUM(a) OVER (PARTITION | => keywords ; ^BY
        SELECT SUM(a) OVER (PARTITION BY | => operand(window) item
        SELECT SUM(a) OVER (PARTITION BY a | => keywords ; ^ORDER BY, -FROM
        SELECT SUM(a) OVER (PARTITION BY a, | => operand(window) item listed=a
        SELECT SUM(a) OVER (PARTITION BY a ORDER BY | => operand(window) item
        SELECT SUM(a) OVER (ORDER BY a | => keywords ; ^ASC, DESC, ROWS
        SELECT SUM(a) OVER (ORDER BY a DESC | => keywords ; ^ROWS BETWEEN, -ASC
        SELECT SUM(a) OVER (ORDER BY a ROWS | => keywords ; ^BETWEEN, UNBOUNDED PRECEDING
        SELECT SUM(a) OVER (ORDER BY a ROWS BETWEEN | => keywords ; ^UNBOUNDED PRECEDING, CURRENT ROW
        SELECT SUM(a) OVER (ORDER BY a ROWS BETWEEN 1 | => keywords ; ^PRECEDING, FOLLOWING
        SELECT SUM(a) OVER (ORDER BY a ROWS BETWEEN UNBOUNDED PRECEDING | => keywords ; ^AND
        SELECT SUM(a) OVER (ORDER BY a ROWS BETWEEN UNBOUNDED PRECEDING AND | => keywords ; ^CURRENT ROW, -UNBOUNDED PRECEDING
        SELECT SUM(a) OVER (ORDER BY a ROWS BETWEEN 1 PRECEDING AND CURRENT ROW | => keywords ; none
        SELECT SUM(a) OVER (ORDER BY a RANGE INTERVAL 1 | => unit
        SELECT RANK(| => nothing
        SELECT RANK() | => keywords ; ^OVER, -FROM
        SELECT SUM(a) OVER (ORDER BY a) | => keywords ; ^FROM, AS
        SELECT SUM(a) OVER w | => keywords ; ^FROM, AS
        SELECT a FROM t WINDOW | => nothing
        SELECT a FROM t WINDOW w | => keywords ; ^AS
        SELECT a FROM t WINDOW w AS (| => window ; ^PARTITION BY
        """)
    }

    // MARK: Queries

    @Test func selectLists() {
        Self.check("""
        SELECT | FROM a => operand(select) item ; ^DISTINCT, CASE
        SELECT DISTINCT | FROM a => operand(select) item ; -DISTINCT
        SELECT a | => keywords ; ^FROM, AS, -CASE
        SELECT a, | => operand(select) item listed=a ; -DISTINCT
        SELECT a, | , b, t.c, f(d) FROM t => operand(select) item listed=a,b,t.c
        SELECT a, cu|, b FROM t => operand(select) item listed=a,b
        SELECT * | => keywords ; ^FROM, -AS, -LIKE
        SELECT t.* | => keywords ; ^FROM
        SELECT a AS | => nothing
        SELECT a AS x | => keywords ; ^FROM, -AS
        SELECT a x | => keywords ; ^FROM, -AS
        SELECT 'a' | => keywords ; ^FROM, AS
        SELECT a + | => operand(select)
        SELECT (| => operand(select) item ; ^SELECT
        SELECT (SELECT | => operand(select) item @1
        SELECT (SELECT 1) | => keywords ; ^FROM, AS
        SELECT o.| FROM orders o => member(o).column
        SELECT shop.o.| => member(shop.o).column
        SELECT o.na| FROM orders o => member(o).column
        SELECT a = | => operand(select) cmp=a eq
        SELECT @a := | => operand(select)
        SELECT a fr| => keywords ; ^FROM
        """)
    }

    @Test func sources() {
        Self.check("""
        SELECT * FROM | => table.from ; none
        SELECT * FROM a, | => table.from ; LATERAL
        SELECT * FROM a JOIN | => table.join
        SELECT * FROM a JOIN | WHERE x = 1 => table.join
        SELECT * FROM a o LEFT JOIN | => table.join
        SELECT * FROM a LEFT OUTER JOIN us| => table.join
        SELECT * FROM a STRAIGHT_JOIN | => table.join
        SELECT * FROM a NATURAL JOIN | => table.join
        SELECT * FROM a LEFT | => keywords ; ^JOIN, OUTER JOIN
        SELECT * FROM a o INNER | => keywords ; ^JOIN
        SELECT * FROM a o NATURAL | => keywords ; ^JOIN, LEFT JOIN
        SELECT * FROM (| => table.from ; ^SELECT, WITH, VALUES
        SELECT * FROM (a JOIN | => table.join
        SELECT * FROM (a JOIN b | => alias(b) ; ^ON, USING
        SELECT * FROM (a JOIN b ON a.x = b.x) | => keywords ; ^WHERE, JOIN
        SELECT * FROM a | => alias(a) ; ^WHERE, JOIN, LEFT JOIN, GROUP BY, ORDER BY, LIMIT, AS, FORCE INDEX
        SELECT * FROM shop.a | => alias(shop.a)
        SELECT * FROM shop.| => member(shop).table.from
        SELECT * FROM a JOIN shop.| => member(shop).table.join
        SELECT * FROM a AS | => alias(a) ; none
        SELECT * FROM a x | => keywords ; ^WHERE, JOIN, FORCE INDEX, -AS
        SELECT * FROM a JOIN b | => alias(b) ; ^ON, USING, WHERE, AS
        SELECT * FROM a LEFT JOIN b | => alias(b) ; ^ON, USING, JOIN, AS, -WHERE, -GROUP BY
        SELECT * FROM a LEFT JOIN b x | => keywords ; ^ON, -WHERE, -ORDER BY
        SELECT * FROM a LEFT JOIN b JOIN c ON b.x = c.x | => keywords ; ^AND, ON, -WHERE
        SELECT * FROM a LEFT JOIN b JOIN c ON b.x = c.x ON a.x = b.x | => keywords ; ^AND, WHERE
        SELECT * FROM a RIGHT JOIN b USING (x) | => keywords ; ^WHERE
        SELECT * FROM a JOIN b x | => keywords ; ^ON, USING, -AS
        SELECT * FROM a CROSS JOIN b x | => keywords ; ^WHERE, -ON
        SELECT * FROM (SELECT 1) AS | => nothing
        SELECT * FROM (SELECT 1) d | => keywords ; ^WHERE, JOIN
        SELECT * FROM a, LATERAL | => nothing
        SELECT * FROM a, LATERAL (| => keywords ; ^SELECT
        SELECT * FROM a PARTITION (| => nothing
        SELECT * FROM a FORCE | => keywords ; ^INDEX, KEY
        SELECT * FROM a FORCE INDEX | => keywords ; FOR JOIN
        SELECT * FROM a FORCE INDEX (| => index(a)
        SELECT * FROM shop.a x USE INDEX (i, | => index(shop.a)
        SELECT * FROM a IGNORE INDEX FOR ORDER BY (| => index(a)
        SELECT * FROM a FORCE INDEX (i) | => keywords ; ^WHERE, FORCE INDEX, -AS, -PARTITION
        SELECT * FROM 2024| => table.from
        SELECT * FROM JSON_TABLE(| => operand(from) call=JSON_TABLE
        SELECT * FROM JSON_TABLE(a, '$' COLUMNS (x | => dataType ; INT
        SELECT * FROM a FOR SYSTEM_TIME | => keywords ; ^AS OF
        """)
    }

    @Test func joinConditions() {
        Self.check("""
        SELECT * FROM a JOIN b ON | => join(on) item ; ^NOT
        SELECT * FROM a JOIN b ON | WHERE x = 1 => join(on) item
        SELECT * FROM a JOIN b ON (| => join(on) item ; ^SELECT
        SELECT * FROM a JOIN b ON a.x | => keywords ; ^IN
        SELECT * FROM a JOIN b ON a.x = | => operand(on) cmp=a.x eq
        SELECT * FROM a JOIN b ON a.x = b.x | => keywords ; ^AND, OR, JOIN, LEFT JOIN, WHERE, GROUP BY, ORDER BY
        SELECT * FROM a JOIN b ON a.x = b.x AND | => operand(on) item
        SELECT * FROM a JOIN b ON a.| => member(a).column
        SELECT * FROM a JOIN b USING | => nothing
        SELECT * FROM a JOIN b USING (| => column.using
        SELECT * FROM a JOIN b USING (x, | => column.using[x]
        SELECT * FROM a JOIN b USING (x) | => keywords ; ^WHERE
        UPDATE a JOIN b ON | => join(on) item
        """)
    }

    @Test func clauses() {
        Self.check("""
        SELECT a FROM t GROUP | => keywords ; ^BY
        SELECT a FROM t GROUP BY | => operand(groupBy) item
        SELECT a FROM t GROUP BY a | => keywords ; ^HAVING, ORDER BY, LIMIT, WITH ROLLUP, -GROUP BY
        SELECT a FROM t GROUP BY a, | => operand(groupBy) item listed=a
        SELECT a FROM t GROUP BY a, |, t.b, DATE(c) ORDER BY x => operand(groupBy) item listed=a,t.b
        SELECT a FROM t GROUP BY DATE(| => operand(groupBy) call=DATE
        SELECT a FROM t GROUP BY a WITH | => keywords ; ^ROLLUP
        SELECT a FROM t HAVING | => operand(having) item
        SELECT a FROM t HAVING COUNT(*) > 1 | => keywords ; ^AND, OR, ORDER BY
        SELECT a FROM t ORDER | => keywords ; ^BY
        SELECT a FROM t ORDER BY | => operand(orderBy) item
        SELECT a FROM t ORDER BY a | => keywords ; ^ASC, DESC, LIMIT
        SELECT a FROM t ORDER BY a DESC | => keywords ; ^LIMIT, -ASC, -DESC
        SELECT a FROM t ORDER BY a DESC, | => operand(orderBy) item listed=a
        SELECT a FROM t ORDER BY a, | , b DESC LIMIT 1 => operand(orderBy) item listed=a,b
        SELECT a FROM t LIMIT | => nothing
        SELECT a FROM t LIMIT 1 | => keywords ; ^OFFSET, FOR UPDATE
        SELECT a FROM t LIMIT 1, | => nothing
        SELECT a FROM t LIMIT 1 OFFSET | => nothing
        SELECT a FROM t LIMIT 1 OFFSET 2 | => keywords ; -OFFSET, FOR UPDATE
        SELECT a FROM t FOR | => keywords ; ^UPDATE, SHARE
        SELECT a FROM t FOR UPDATE | => keywords ; SKIP LOCKED, NOWAIT
        SELECT a FROM t x, u FOR UPDATE OF | => table.source
        SELECT a FROM t FOR UPDATE OF t | => keywords ; ^NOWAIT, SKIP LOCKED, -OF
        SELECT a FROM t FOR UPDATE SKIP LOCKED | => keywords ; -NOWAIT, -SKIP LOCKED
        SELECT a FROM t LOCK | => keywords ; ^IN SHARE MODE
        SELECT a FROM t LOCK IN | => keywords ; ^SHARE MODE
        SELECT a INTO | => keywords ; ^OUTFILE
        """)
    }

    @Test func setOperations() {
        Self.check("""
        SELECT a FROM t UNION | => keywords ; ^ALL, SELECT
        SELECT a FROM t UNION ALL | => keywords ; ^SELECT
        SELECT a FROM t1 UNION SELECT | FROM t2 => operand(select) item @1
        SELECT a FROM t1 UNION SELECT b FROM t2 WHERE | => operand(where) item @1
        SELECT a FROM t1 UNION SELECT b FROM t2 ORDER BY | => operand(orderBy) item result
        (SELECT a FROM t1) UNION (SELECT b FROM t2) ORDER BY | => operand(orderBy) item result
        (SELECT a FROM t1) UNION (SELECT b FROM t2 ORDER BY | => operand(orderBy) item @1
        (SELECT a FROM t1) | => keywords ; ^UNION ALL, UNION, ORDER BY
        (| => keywords ; ^SELECT
        SELECT * FROM (SELECT a FROM t1 UNION SELECT | FROM t2) d => operand(select) item @2
        SELECT * FROM t WHERE id IN (SELECT 1 EXCEPT | => keywords ; ^ALL, SELECT
        TABLE | => table.from
        TABLE t | => keywords ; ORDER BY, LIMIT
        VALUES | => keywords ; ^ROW
        VALUES ROW(| => operand(values)
        VALUES ROW(1) | => keywords ; UNION
        """)
    }

    @Test func commonTables() {
        Self.check("""
        WITH | => keywords ; ^RECURSIVE
        WITH RECURSIVE | => nothing
        WITH r | => keywords ; ^AS
        WITH r (| => nothing
        WITH r (a) | => keywords ; ^AS
        WITH r AS | => nothing
        WITH r AS (| => keywords ; ^SELECT, WITH, VALUES
        WITH r AS (SELECT | FROM t) SELECT 1 => operand(select) item @1
        WITH r AS (SELECT 1) | => keywords ; ^SELECT, UPDATE, DELETE FROM
        WITH r AS (SELECT 1), | => nothing
        WITH r AS (SELECT 1) SELECT | FROM r => operand(select) item
        WITH r AS (SELECT 1) SELECT * FROM | => table.from
        WITH r AS (SELECT 1) UPDATE | => table.target
        """)
    }

    @Test func blocksAroundTheCursor() {
        Self.check("""
        SELECT a FROM t WHERE id IN (SELECT id FROM u WHERE | => operand(where) item @1
        SELECT a FROM t WHERE id IN (SELECT id FROM u WHERE |) AND b = 1 => operand(where) item @1
        SELECT a FROM t WHERE id IN (SELECT id FROM u) AND | => operand(where) item
        SELECT a FROM t WHERE id IN (| GROUP BY a => operand(where) cmp=id eq
        SELECT a FROM t WHERE id IN ( GROUP BY | => operand(groupBy) item
        SELECT (SELECT | FROM u) FROM t => operand(select) item @1
        SELECT |, (SELECT 1 FROM u) FROM t => operand(select) item
        SELECT * FROM (SELECT * FROM t WHERE |) d JOIN u => operand(where) item @1
        SELECT * FROM (SELECT * FROM t) d WHERE | => operand(where) item
        INSERT INTO t SELECT | FROM a => operand(select) item @1
        SELECT * FROM a SELECT | FROM b => operand(select) item @1
        SELECT SUM(a FROM t WHERE | => operand(where) item
        SELECT a FROM (SELECT city AS a FROM orders UNION SELECT name FROM customers) u WHERE | => operand(where) item
        SELECT a FROM (SELECT city AS a FROM orders UNION SELECT name FROM customers ORDER BY 1) u WHERE | => operand(where) item
        SELECT a FROM t WHERE b IN (SELECT 1 UNION ALL SELECT 2 EXCEPT SELECT 3) AND | => operand(where) item
        SELECT a FROM ((SELECT 1) UNION SELECT 2) u WHERE | => operand(where) item
        SELECT a FROM ((SELECT 1) UNION (SELECT 2)) u WHERE | => operand(where) item
        SELECT a FROM (SELECT 1 UNION VALUES ROW(1)) u WHERE | => operand(where) item
        SELECT a FROM (SELECT 1 UNION TABLE t) u WHERE | => operand(where) item
        WITH RECURSIVE r AS (SELECT id FROM customers UNION ALL SELECT id FROM orders) SELECT * FROM r WHERE | => operand(where) item
        WITH r AS (SELECT 1 UNION SELECT 2), s AS (SELECT | FROM t) SELECT 1 => operand(select) item @3
        INSERT INTO t SELECT 1 UNION SELECT 2 ON DUPLICATE KEY UPDATE | => column.set
        INSERT INTO t SELECT a FROM u c ON DUPLICATE KEY UPDATE | => column.set
        INSERT INTO t SELECT a FROM u c ON DUPLICATE KEY UPDATE b = | => operand(set) cmp=b eq @2
        INSERT INTO t SELECT a FROM u c ON DUPLICATE KEY UPDATE b = c.| => member(c).column @2
        INSERT INTO t SELECT a FROM u c ON DUPLICATE KEY UPDATE b = c.x, | => column.set[b]
        INSERT INTO t SELECT a FROM u GROUP BY a ON DUPLICATE KEY UPDATE b = | => operand(set) cmp=b eq
        INSERT INTO t VALUES (1) ON DUPLICATE KEY UPDATE b = | => operand(set) cmp=b eq
        CREATE VIEW v AS SELECT 1 UNION SELECT 2 WITH | => keywords
        """)
    }

    // MARK: Changes

    @Test func inserts() {
        Self.check("""
        INSERT | => keywords ; ^INTO, IGNORE INTO
        INSERT IGNORE | => keywords ; ^INTO
        INSERT INTO | => table.target
        INSERT INTO shop.| => member(shop).table.target
        INSERT INTO t | => keywords ; ^VALUES, SELECT, SET, WITH, PARTITION
        INSERT INTO t (| => column.insert ; ^SELECT
        INSERT INTO t (a, | => column.insert[a] ; none
        INSERT INTO t (a, |, b) VALUES (1) => column.insert[a,b]
        INSERT INTO t (a | => keywords
        INSERT INTO t (a, b) | => keywords ; ^VALUES, SELECT
        INSERT INTO t (a, b) VALUES | => keywords ; ROW
        INSERT INTO t (a, b) VALUES (| => operand(values) cmp=a eq ; ^DEFAULT
        INSERT INTO t (a, b) VALUES (1, | => operand(values) cmp=b eq
        INSERT INTO t VALUES (| => operand(values)
        INSERT INTO t VALUES (1), (| => operand(values)
        INSERT INTO t VALUES (1) | => keywords ; ^ON DUPLICATE KEY UPDATE, AS
        INSERT INTO t VALUES (1) ON | => keywords ; ^DUPLICATE KEY UPDATE
        INSERT INTO t VALUES (1) ON DUPLICATE KEY UPDATE | => column.set
        INSERT INTO t VALUES (1) ON DUPLICATE KEY UPDATE a = | => operand(set) cmp=a eq
        INSERT INTO t VALUES (1) ON DUPLICATE KEY UPDATE a = VALUES(| => operand(set) call=VALUES
        INSERT INTO t VALUES (1) ON DUPLICATE KEY UPDATE a = 1, | => column.set[a]
        INSERT INTO t SELECT * FROM u | => alias(u) @1 ; ^WHERE, ON DUPLICATE KEY UPDATE
        INSERT INTO t SELECT * FROM u WHERE a = 1 | => keywords @1 ; ^AND, ON DUPLICATE KEY UPDATE
        INSERT INTO t SELECT * FROM u WHERE a IN (SELECT 1 FROM v WHERE b = 1 | => keywords @2 ; ^AND, -ON DUPLICATE KEY UPDATE
        INSERT INTO t SET | => column.set
        INSERT INTO t SET a = 1 | => keywords ; ON DUPLICATE KEY UPDATE
        INSERT INTO t VALUES (1) RETURNING | => operand(returning) item
        REPLACE INTO t | => keywords ; ^VALUES
        LOAD DATA LOCAL INFILE 'x' INTO TABLE | => table.target
        LOAD DATA INFILE 'x' INTO TABLE t (| => column.insert
        """)
    }

    @Test func updatesAndDeletes() {
        Self.check("""
        UPDATE | => table.target
        UPDATE t | => alias(t) ; ^SET, JOIN, AS
        UPDATE t x | => keywords ; ^SET, -AS
        UPDATE t, | => table.from
        UPDATE t JOIN | => table.join
        UPDATE t JOIN u ON t.a = u.a | => keywords ; ^AND, SET
        UPDATE t SET | => column.set
        UPDATE t SET a | => nothing
        UPDATE t SET t.| => member(t).column
        UPDATE t SET a = | => operand(set) cmp=a eq ; ^DEFAULT
        UPDATE t SET a = 1 | => keywords ; ^WHERE, ORDER BY, LIMIT
        UPDATE t SET a = 1, | => column.set[a]
        UPDATE t SET a = 1, |, c = 2 WHERE x => column.set[a,c]
        UPDATE t SET |, b = IF(x, 1, 2), c = 2 WHERE d, e => column.set[b,c]
        UPDATE t SET a = b | => keywords ; ^WHERE
        UPDATE t SET a = 1 WHERE | => operand(where) item
        UPDATE t SET a = 1 WHERE b = 1 | => keywords ; ^AND, ORDER BY, LIMIT, -GROUP BY, -HAVING
        UPDATE t SET a = 1 ORDER BY | => operand(orderBy) item
        DELETE | => table.source ; ^FROM
        DELETE | FROM a x JOIN b => table.source
        DELETE FROM | => table.target
        DELETE FROM a, | => table.target ; none
        DELETE FROM a, b | => keywords ; ^USING, -WHERE
        DELETE FROM t | => alias(t) ; ^WHERE, USING, ORDER BY, LIMIT, AS, -JOIN, -GROUP BY
        DELETE FROM t WHERE | => operand(where) item
        DELETE FROM t WHERE a = 1 | => keywords ; ^AND, ORDER BY, LIMIT, RETURNING
        DELETE FROM t USING | => table.from
        DELETE FROM t USING t JOIN | => table.join
        DELETE a, | => table.source
        DELETE a FROM t a WHERE a.x = 1 | => keywords ; ^AND, -ORDER BY, -LIMIT
        DELETE FROM t x | => keywords ; ^WHERE, PARTITION, -USING, -FORCE INDEX
        UPDATE t JOIN u ON t.a = u.a SET t.b = 1 | => keywords ; ^WHERE, -ORDER BY
        REPLACE INTO t VALUES (1) | => keywords ; -ON DUPLICATE KEY UPDATE
        DELETE a | => keywords ; ^FROM
        DELETE a FROM t a | => keywords ; JOIN, WHERE
        DELETE FROM t WHERE a = 1 RETURNING | => operand(returning) item
        """)
    }

    // MARK: Definitions

    @Test func createTables() {
        Self.check("""
        CREATE | => keywords ; ^TABLE, VIEW, INDEX, DATABASE, OR REPLACE VIEW, UNIQUE INDEX
        CREATE OR | => keywords ; ^REPLACE
        CREATE OR REPLACE | => keywords ; ^VIEW
        CREATE TEMPORARY | => keywords ; ^TABLE
        CREATE TABLE | => keywords ; ^IF NOT EXISTS
        CREATE TABLE IF NOT EXISTS | => nothing
        CREATE TABLE shop.| => nothing
        CREATE TABLE t | => keywords ; LIKE, AS
        CREATE TABLE t LIKE | => table.base
        CREATE TABLE t (| => keywords ; ^PRIMARY KEY, INDEX, UNIQUE KEY, FOREIGN KEY, CONSTRAINT
        CREATE TABLE t (id | => dataType ; ^INT, BIGINT, VARCHAR
        CREATE TABLE t (id INT | => keywords ; ^NOT NULL, DEFAULT, AUTO_INCREMENT, COMMENT, UNSIGNED
        CREATE TABLE t (id DECIMAL(10, 2) | => keywords ; ^NOT NULL
        CREATE TABLE t (id INT NOT | => keywords ; NULL
        CREATE TABLE t (id INT NOT NULL | => keywords ; DEFAULT, AUTO_INCREMENT
        CREATE TABLE t (id INT DEFAULT | => keywords ; ^CURRENT_TIMESTAMP, NULL
        CREATE TABLE t (id INT COMMENT | => nothing
        CREATE TABLE t (id VARCHAR(10) CHARACTER SET | => characterSet
        CREATE TABLE t (id VARCHAR(10) COLLATE | => collation
        CREATE TABLE t (id INT, | => keywords ; ^PRIMARY KEY
        CREATE TABLE t (id INT, PRIMARY KEY (| => column.ddl(t)
        CREATE TABLE t (id INT, a INT, KEY k (id, | => column.ddl(t)[id]
        CREATE TABLE t (id INT, CONSTRAINT c | => keywords ; ^PRIMARY KEY, FOREIGN KEY, CHECK
        CREATE TABLE t (id INT, FOREIGN KEY (id) | => keywords ; ^REFERENCES
        CREATE TABLE t (id INT, FOREIGN KEY (id) REFERENCES | => table.base
        CREATE TABLE t (id INT, FOREIGN KEY (id) REFERENCES p (| => column.ddl(p)
        CREATE TABLE t (id INT, FOREIGN KEY (id) REFERENCES p (id) | => keywords ; ^ON DELETE, ON UPDATE
        CREATE TABLE t (id INT, FOREIGN KEY (id) REFERENCES p (id) ON | => keywords ; ^DELETE, UPDATE
        CREATE TABLE t (id INT, FOREIGN KEY (id) REFERENCES p (id) ON DELETE | => keywords ; ^CASCADE, SET NULL
        CREATE TABLE t (id INT, CHECK (| => operand(other) item
        CREATE TABLE t (id INT, b INT AS (| => operand(other) item
        CREATE TABLE t (id INT) | => keywords ; ^ENGINE, DEFAULT CHARSET, COLLATE, COMMENT
        CREATE TABLE t (id INT) ENGINE | => engine
        CREATE TABLE t (id INT) ENGINE = | => engine
        CREATE TABLE t (id INT) ENGINE=InnoDB | => keywords ; DEFAULT CHARSET
        CREATE TABLE t (id INT) DEFAULT | => keywords ; CHARSET, CHARACTER SET, COLLATE
        CREATE TABLE t (id INT) DEFAULT CHARSET = | => characterSet
        CREATE TABLE t (id INT) CHARACTER SET | => characterSet
        CREATE TABLE t (id INT) COLLATE | => collation
        CREATE TABLE t (id INT) COLLATE=| => collation
        CREATE TABLE t (id INT) ROW_FORMAT = | => keywords ; ^DYNAMIC
        CREATE TABLE t (id INT) COMMENT = | => nothing
        CREATE TABLE t (id INT) PARTITION | => keywords ; ^BY
        CREATE TABLE t (id INT) PARTITION BY | => keywords ; ^RANGE, HASH
        CREATE TABLE t (id INT) PARTITION BY RANGE (| => column.ddl(t)
        CREATE TABLE t AS | => keywords ; ^SELECT
        CREATE TABLE t AS SELECT | FROM u => operand(select) item @1
        """)
    }

    @Test func createsOfOtherObjects() {
        Self.check("""
        CREATE DATABASE | => keywords ; ^IF NOT EXISTS
        CREATE DATABASE d | => keywords ; CHARACTER SET, COLLATE
        CREATE DATABASE d CHARACTER SET | => characterSet
        CREATE VIEW v | => keywords ; ^AS
        CREATE VIEW v AS | => keywords ; ^SELECT
        CREATE VIEW v AS SELECT * FROM t WHERE a = 1 | => keywords @1 ; ^AND, WITH CHECK OPTION
        CREATE OR REPLACE VIEW v AS SELECT a FROM | => table.from @1
        CREATE UNIQUE | => keywords ; ^INDEX
        CREATE INDEX | => keywords
        CREATE INDEX i | => keywords ; ^ON
        CREATE INDEX i ON | => table.base
        CREATE INDEX i USING BTREE ON us| => table.base
        CREATE INDEX i ON t | => nothing
        CREATE INDEX i ON t (| => column.ddl(t)
        CREATE INDEX i ON shop.t (a, | => column.ddl(shop.t)[a]
        CREATE INDEX i ON t (a | => keywords ; ^ASC, DESC
        CREATE INDEX i ON t (a) | => keywords ; COMMENT
        CREATE TRIGGER t | => keywords ; ^BEFORE INSERT ON
        CREATE TRIGGER t BEFORE | => keywords ; ^INSERT ON
        CREATE TRIGGER t BEFORE INSERT ON | => table.base
        CREATE DEFINER = CURRENT_USER TRIGGER t BEFORE UPDATE ON us| => table.base
        CREATE DEFINER = `a`@`%` PROCEDURE | => keywords
        CREATE TRIGGER t BEFORE INSERT ON o | => keywords ; ^FOR EACH ROW
        CREATE TRIGGER t BEFORE INSERT ON o FOR EACH ROW | => statementStart ; ^BEGIN
        CREATE TRIGGER t AFTER INSERT ON o FOR EACH ROW UPDATE s JOIN i ON | => join(on) item @1
        CREATE TRIGGER t AFTER INSERT ON o FOR EACH ROW SET NEW.| => member(NEW).column @1
        CREATE PROCEDURE p(| => keywords ; ^IN, OUT
        CREATE PROCEDURE p(IN a | => dataType
        CREATE PROCEDURE p() BEGIN | => statementStart @1 ; SELECT
        CREATE PROCEDURE p() BEGIN SELECT | FROM t => operand(select) item @1
        CREATE FUNCTION f(a INT) RETURNS | => dataType
        CREATE EVENT e ON | => keywords ; ^SCHEDULE EVERY
        CREATE EVENT e ON SCHEDULE EVERY | => operand(other)
        CREATE EVENT e ON SCHEDULE EVERY 1 | => unit ; DAY
        CREATE EVENT e ON SCHEDULE EVERY 1 DAY DO | => statementStart
        CREATE USER 'a'@'%' IDENTIFIED | => keywords ; BY, WITH
        IF a = 1 THEN SELECT * FROM | => table.from
        BEGIN | => keywords ; ^WORK
        DECLARE x | => dataType
        """)
    }

    @Test func alterTables() {
        Self.check("""
        ALTER | => keywords ; ^TABLE
        ALTER TABLE | => table.base
        ALTER TABLE t | => keywords ; ^ADD COLUMN, DROP COLUMN, MODIFY COLUMN, CHANGE COLUMN, RENAME COLUMN, ADD INDEX, ENGINE
        ALTER TABLE t ADD | => keywords ; ^COLUMN, INDEX, UNIQUE INDEX, PRIMARY KEY, CONSTRAINT
        ALTER TABLE t ADD COLUMN | => keywords ; IF NOT EXISTS
        ALTER TABLE t ADD COLUMN x | => dataType
        ALTER TABLE t ADD x | => dataType
        ALTER TABLE t ADD COLUMN x INT | => keywords ; ^NOT NULL, AFTER, FIRST
        ALTER TABLE t ADD COLUMN x INT AFTER | => column.ddl(t)
        ALTER TABLE t ADD INDEX i (| => column.ddl(t)
        ALTER TABLE t ADD UNIQUE (a, | => column.ddl(t)[a]
        ALTER TABLE t ADD PRIMARY KEY (| => column.ddl(t)
        ALTER TABLE t ADD CONSTRAINT c FOREIGN KEY (| => column.ddl(t)
        ALTER TABLE t ADD FOREIGN KEY (a) REFERENCES | => table.base
        ALTER TABLE t DROP | => column.ddl(t) ; ^COLUMN, INDEX, PRIMARY KEY, FOREIGN KEY
        ALTER TABLE t DROP COLUMN | => column.ddl(t)
        ALTER TABLE t DROP INDEX | => index(t)
        ALTER TABLE t DROP PRIMARY | => keywords ; ^KEY
        ALTER TABLE t DROP FOREIGN KEY | => keywords
        ALTER TABLE t MODIFY | => column.ddl(t) ; ^COLUMN
        ALTER TABLE t MODIFY COLUMN | => column.ddl(t)
        ALTER TABLE t MODIFY a | => dataType
        ALTER TABLE t CHANGE | => column.ddl(t) ; ^COLUMN
        ALTER TABLE t CHANGE a | => nothing
        ALTER TABLE t CHANGE a b | => dataType
        ALTER TABLE t RENAME | => keywords ; ^COLUMN, TO, INDEX
        ALTER TABLE t RENAME COLUMN | => column.ddl(t)
        ALTER TABLE t RENAME COLUMN a | => keywords ; ^TO
        ALTER TABLE t RENAME COLUMN a TO | => nothing
        ALTER TABLE t RENAME TO | => database new
        ALTER TABLE t RENAME INDEX | => index(t)
        ALTER TABLE t ALTER COLUMN | => column.ddl(t)
        ALTER TABLE t ALTER a | => keywords ; ^SET DEFAULT
        ALTER TABLE t CONVERT | => keywords ; ^TO CHARACTER SET
        ALTER TABLE t CONVERT TO CHARACTER SET | => characterSet
        ALTER TABLE t ENGINE = | => engine
        ALTER TABLE t ALGORITHM = | => keywords ; ^INSTANT
        ALTER TABLE t ORDER BY | => column.ddl(t)
        ALTER TABLE t ADD COLUMN a INT, | => keywords ; ^ADD COLUMN
        ALTER TABLE t ADD COLUMN a INT, DROP COLUMN | => column.ddl(t)
        ALTER TABLE shop.t DROP COLUMN | => column.ddl(shop.t)
        ALTER VIEW | => table.view
        ALTER DATABASE | => database
        """)
    }

    @Test func dropsAndTheLike() {
        Self.check("""
        DROP | => keywords ; ^TABLE, VIEW, INDEX, DATABASE, PROCEDURE
        DROP TABLE | => table.base ; ^IF EXISTS
        DROP TABLE IF EXISTS | => table.base ; none
        DROP TABLE IF | => keywords ; ^EXISTS
        DROP TABLE a, | => table.base
        DROP TABLE a | => keywords ; CASCADE
        DROP TEMPORARY TABLE | => table.base
        DROP VIEW | => table.view
        DROP VIEW IF EXISTS a, | => table.view
        DROP DATABASE | => database
        DROP PROCEDURE | => procedure
        DROP TRIGGER | => keywords ; IF EXISTS
        DROP INDEX | ON shop.t => index(shop.t)
        DROP INDEX | => keywords ; IF EXISTS
        DROP INDEX i | => keywords ; ^ON
        DROP INDEX i ON us| => table.base
        TRUNCATE | => table.base ; ^TABLE
        TRUNCATE TABLE | => table.base
        TRUNCATE t | => nothing
        RENAME | => keywords ; ^TABLE
        RENAME TABLE | => table.target
        RENAME TABLE a | => keywords ; ^TO
        RENAME TABLE a TO | => database new
        RENAME TABLE a TO b, | => table.target
        RENAME TABLE a TO shop.| => nothing
        """)
    }

    // MARK: Administration

    @Test func shows() {
        Self.check("""
        SHOW | => keywords ; ^DATABASES, TABLES, ENGINE INNODB STATUS, CREATE TABLE
        SHOW FULL | => keywords ; TABLES, COLUMNS FROM, PROCESSLIST
        SHOW TABLES | => keywords ; ^FROM, IN, LIKE, WHERE
        SHOW TABLES FROM | => database
        SHOW TABLES FROM shop | => keywords ; ^LIKE, WHERE, -FROM
        SHOW TABLES LIKE | => nothing
        SHOW TABLES LIKE 'u%' | => nothing
        SHOW TABLES WHERE | => operand(where) item
        SHOW TABLE STATUS | => keywords ; ^FROM
        SHOW COLUMNS | => keywords ; FROM
        SHOW COLUMNS FROM | => table.target
        SHOW FULL COLUMNS FROM t | => keywords ; ^FROM, LIKE, WHERE
        SHOW COLUMNS FROM t FROM | => database
        SHOW COLUMNS IN | => table.target
        show index from | => table.target
        SHOW INDEX FROM shop.| => member(shop).table.target
        SHOW CREATE | => keywords ; ^TABLE, VIEW
        SHOW CREATE TABLE | => table.target
        SHOW CREATE VIEW | => table.view
        SHOW CREATE PROCEDURE | => procedure
        SHOW CREATE DATABASE | => database
        SHOW CREATE TRIGGER | => nothing
        SHOW ENGINE | => engine ; INNODB STATUS
        SHOW ENGINE INNODB | => keywords ; ^STATUS
        SHOW VARIABLES | => keywords ; ^LIKE, WHERE, -FROM
        SHOW GLOBAL | => keywords ; VARIABLES, STATUS
        SHOW GRANTS | => keywords ; FOR
        SHOW FULL PROCESSLIST | => nothing
        SHOW WARNINGS | => keywords ; ^LIMIT
        SHOW PROCEDURE STATUS | => keywords ; ^LIKE
        SHOW CHARACTER SET | => keywords ; LIKE
        """)
    }

    @Test func sessionsAndTransactions() {
        Self.check("""
        | => statementStart ; ^SELECT
        SELECT 1; | => statementStart
        USE | => database
        CALL | => procedure
        CALL shop.| => member(shop).procedure
        CALL p(| => operand(call)
        CALL p(1, | => operand(call)
        CALL p | => nothing
        SET | => keywords ; SESSION, GLOBAL, NAMES, TRANSACTION ISOLATION LEVEL
        SET NAMES | => characterSet
        SET NAMES utf8mb4 | => keywords ; ^COLLATE
        SET CHARACTER SET | => characterSet
        SET SESSION | => keywords ; TRANSACTION ISOLATION LEVEL, -NAMES
        SET GLOBAL max_connections | => nothing
        SET TRANSACTION | => keywords ; ISOLATION LEVEL, READ ONLY
        SET SESSION TRANSACTION ISOLATION LEVEL | => keywords ; ^REPEATABLE READ, READ COMMITTED
        SET sql_mode = | => operand(other) ; ^DEFAULT
        SET @a = | => operand(other)
        SET a = 1, | => keywords ; SESSION
        START | => keywords ; ^TRANSACTION
        START TRANSACTION | => keywords ; READ ONLY, WITH CONSISTENT SNAPSHOT
        KILL | => keywords ; ^QUERY, CONNECTION
        KILL QUERY | => nothing
        COMMIT | => keywords ; AND CHAIN
        ROLLBACK TO | => keywords ; SAVEPOINT
        DO | => operand(other) item
        """)
    }

    @Test func explains() {
        Self.check("""
        EXPLAIN | => explainTarget ; ^SELECT, ANALYZE, FORMAT=JSON
        EXPLAIN us| => explainTarget
        DESC | => explainTarget
        DESCRIBE t | => column.ddl(t)
        EXPLAIN shop.| => member(shop).table.target
        EXPLAIN SELECT | FROM t => operand(select) item
        EXPLAIN ANALYZE | => keywords ; ^SELECT
        EXPLAIN FORMAT | => nothing
        EXPLAIN FORMAT = | => keywords ; ^TREE, JSON
        EXPLAIN FORMAT=JSON | => keywords ; ^SELECT
        EXPLAIN FORMAT=JSON SELECT * FROM | => table.from
        ANALYZE | => keywords ; ^TABLE, SELECT
        """)
    }

    @Test func tableListsAndPrivileges() {
        Self.check("""
        LOCK | => keywords ; ^TABLES
        LOCK TABLES | => table.target
        LOCK TABLES orders READ, us| => table.target
        LOCK TABLES orders | => alias(orders) ; ^READ, WRITE
        LOCK TABLES orders o | => keywords ; ^READ, WRITE
        UNLOCK | => keywords ; ^TABLES
        UNLOCK TABLES | => nothing
        FLUSH | => keywords ; ^TABLES, PRIVILEGES
        FLUSH TABLES | => table.target ; ^WITH READ LOCK
        FLUSH TABLES orders, us| => table.target
        FLUSH TABLES a | => keywords ; ^WITH READ LOCK
        FLUSH TABLES a, b WITH | => keywords ; ^READ LOCK
        ANALYZE TABLE | => table.target
        OPTIMIZE TABLE a, | => table.target
        CHECK TABLE a | => keywords ; QUICK
        CHECKSUM TABLE | => table.target
        REPAIR | => keywords ; ^TABLE
        ANALYZE TABLE t UPDATE HISTOGRAM ON | => column.ddl(t)
        GRANT | => keywords ; ^SELECT, INSERT, ALL PRIVILEGES
        GRANT SELECT | => keywords ; ^ON
        GRANT SELECT, | => keywords ; ^SELECT
        GRANT ALL | => keywords ; ^PRIVILEGES, ON
        GRANT SELECT ON t TO 'a'@'%' | => keywords ; ^WITH GRANT OPTION
        GRANT SELECT ON t TO 'a'@'%' WITH | => keywords ; ^GRANT OPTION
        GRANT SELECT ON us| => table.target
        GRANT SELECT ON shop.| => member(shop).table.target
        GRANT SELECT ON t | => keywords ; ^TO
        GRANT SELECT ON t TO | => nothing
        GRANT EXECUTE ON PROCEDURE | => procedure
        REVOKE ALL ON us| => table.target
        REVOKE SELECT ON t | => keywords ; ^FROM
        """)
    }

    // MARK: Odd cursors

    @Test func insideTokensNothingIsOffered() {
        let text = "SELECT 'abc' FROM t"
        #expect(Self.locate(text, cursor: 9).slot == .nothing)
        let comment = "SELECT a /* x */ FROM t"
        let lexer = SQLLexer(comment)
        let outline = SQLOutline.parse(tokens: lexer.tokens(), lexer: lexer)
        let inComment = CompletionPosition.locate(tokens: lexer.tokens(), lexer: lexer, cursor: 12, outline: outline)
        #expect(inComment.slot == .nothing, "comments among the tokens do no harm")
        let after = CompletionPosition.locate(tokens: lexer.tokens(), lexer: lexer, cursor: 17, outline: outline)
        #expect(after.keywords.first == "FROM")
    }

    @Test func cursorsOutsideTheTextAreClamped() {
        #expect(Self.locate("SELECT a FROM t WHERE ", cursor: 10_000).slot != .nothing)
        #expect(Self.locate("SELECT a FROM t", cursor: -5).slot == .statementStart)
    }

    @Test func aClauseWordTouchingADotIsAName() {
        #expect(Self.describe(Self.locate("SELECT o.from", cursor: 9)) == "member(o).column")
        #expect(Self.describe(Self.locate("SELECT * FROM t WHERE order.", cursor: 28)) == "member(order).column")
    }

    // MARK: Descriptions

    /// Cases as text, one per line: `SQL with | at the cursor => slot ; keywords`. A keyword is expected among those
    /// offered, `-keyword` is not, `^keyword` comes first; `none` expects none.
    static func check(_ table: String, sourceLocation: SourceLocation = #_sourceLocation) {
        for line in table.components(separatedBy: "\n") {
            let halves = line.components(separatedBy: " => ")
            guard halves.count == 2, let expectation = halves.last, let marked = halves.first else {
                Issue.record("no case: \(line)", sourceLocation: sourceLocation)
                continue
            }
            let parts = expectation.components(separatedBy: " ; ")
            let position = locate(marked)
            let found: String = describe(position)
            let expected: String = parts[0].trimmingCharacters(in: .whitespaces)
            #expect(found == expected, "\(marked)", sourceLocation: sourceLocation)
            if parts.count > 1 { checkKeywords(position, parts[1], marked, sourceLocation) }
        }
    }

    private static func checkKeywords(_ position: CompletionPosition, _ expectation: String, _ marked: String,
                                      _ sourceLocation: SourceLocation) {
        for item in expectation.components(separatedBy: ", ") {
            let offered: String = position.keywords.joined(separator: ", ")
            if item == "none" {
                #expect(position.keywords.isEmpty, "\(marked): \(offered)", sourceLocation: sourceLocation)
            } else if item.hasPrefix("^") {
                let keyword = String(item.dropFirst())
                #expect(position.keywords.first == keyword, "\(marked): \(offered)", sourceLocation: sourceLocation)
            } else if item.hasPrefix("-") {
                let keyword = String(item.dropFirst())
                #expect(!position.keywords.contains(keyword), "\(marked): \(offered)", sourceLocation: sourceLocation)
            } else {
                #expect(position.keywords.contains(item), "\(marked) lacks \(item): \(offered)", sourceLocation: sourceLocation)
            }
        }
    }

    /// `|` marks the caret; the name it is in or after is the one being completed.
    static func locate(_ marked: String) -> CompletionPosition {
        let caret = (marked as NSString).range(of: "|").location
        guard caret != NSNotFound else { return .nothing }
        let text = (marked as NSString).replacingCharacters(in: NSRange(location: caret, length: 1), with: "")
        let name = SQLLexer(text).tokens().first { (token: SQLToken) -> Bool in
            let isName = token.kind == .identifier || token.kind == .keyword || token.kind == .quotedIdentifier || token.kind == .number
            return isName && token.range.lowerBound < caret && caret <= token.range.upperBound
        }
        return locate(text, cursor: name?.range.lowerBound ?? caret)
    }

    static func locate(_ text: String, cursor: Int) -> CompletionPosition {
        let lexer = SQLLexer(text)
        let tokens = SQLOutlineTests.significantTokens(of: lexer)
        let outline = SQLOutline.parse(tokens: tokens, lexer: lexer)
        return CompletionPosition.locate(tokens: tokens, lexer: lexer, cursor: cursor, outline: outline)
    }

    /// The slot in short; ` @n` when the cursor is in block n > 0.
    static func describe(_ position: CompletionPosition) -> String {
        var text = describe(position.slot)
        if position.isNewName { text += " new" }
        if position.block > 0 { text += " @\(position.block)" }
        return text
    }

    private static func describe(_ slot: CompletionPosition.Slot) -> String {
        switch slot {
        case .nothing: "nothing"
        case .keywords: "keywords"
        case .statementStart: "statementStart"
        case .explainTarget: "explainTarget"
        case let .table(role): "table.\(role)"
        case .database: "database"
        case .procedure: "procedure"
        case let .tableAlias(path): "alias(\(path.joined(separator: ".")))"
        case let .operand(operand): "operand" + describe(operand)
        case let .joinCondition(operand): "join" + describe(operand)
        case let .column(role, listed): "column.\(describe(role))" + (listed.isEmpty ? "" : "[\(listed.joined(separator: ","))]")
        case let .index(table): "index(\(table.joined(separator: ".")))"
        case let .member(path, member): "member(\(path.joined(separator: "."))).\(describe(member))"
        case .dataType: "dataType"
        case .characterSet: "characterSet"
        case .collation: "collation"
        case .engine: "engine"
        case .intervalUnit: "unit"
        case .window: "window"
        }
    }

    private static func describe(_ role: CompletionPosition.ColumnRole) -> String {
        switch role {
        case .insertColumn: "insert"
        case .setTarget: "set"
        case .using: "using"
        case let .ddl(table): "ddl(\(table.joined(separator: ".")))"
        }
    }

    private static func describe(_ member: CompletionPosition.Member) -> String {
        switch member {
        case .column: "column"
        case let .table(role): "table.\(role)"
        case .procedure: "procedure"
        }
    }

    private static func describe(_ operand: CompletionPosition.Operand) -> String {
        var parts: [String] = ["(\(operand.clause))"]
        if operand.startsItem { parts.append("item") }
        if let path = operand.comparedWith { parts.append("cmp=" + path.joined(separator: ".")) }
        if operand.isEquality { parts.append("eq") }
        if let call = operand.call { parts.append("call=" + call) }
        if !operand.listed.isEmpty {
            let names: [String] = operand.listed.map { $0.joined(separator: ".") }
            parts.append("listed=" + names.joined(separator: ","))
        }
        if operand.ordersSetOperation { parts.append("result") }
        return parts.joined(separator: " ")
    }
}
