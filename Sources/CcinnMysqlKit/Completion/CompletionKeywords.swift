import Foundation

/// What completion knows of the MySQL / MariaDB dialect beyond `SQLKeywords`: the keywords each position takes, the
/// likeliest first, and the words its grammar turns on. The only syntax file another dialect replaces.
enum CompletionKeywords {
    /// `A, B C, D` → the phrases, in order.
    static func list(_ text: String) -> [String] {
        text.split(separator: ",").map { (phrase: Substring) -> String in
            phrase.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }.filter { !$0.isEmpty }
    }

    static func words(_ text: String) -> Set<String> {
        Set(text.split(whereSeparator: \.isWhitespace).map(String.init))
    }

    // MARK: Words the grammar turns on

    /// No keyword is longer; longer words are names without a look.
    static let longestWord = 32

    /// Words that are never an unquoted name of a table or column; every other word may be one (`status`, `date`).
    static let endsName: Set<String> = SQLKeywords.reservedEverywhere.union(["EXCEPT", "INTERSECT", "LATERAL", "RETURNING", "WINDOW"])

    /// Words that are no alias when written without AS.
    static let endsAlias: Set<String> = endsName.union(["JSON_TABLE", "OVER", "PARTITION"])

    /// Reserved words that are functions when `(` follows.
    static let callableReserved: Set<String> = words("""
    CHAR CONVERT CURRENT_DATE CURRENT_TIME CURRENT_TIMESTAMP CURRENT_USER DEFAULT IF INSERT LEFT LOCALTIME LOCALTIMESTAMP MATCH \
    MOD REPEAT REPLACE RIGHT UTC_DATE UTC_TIME UTC_TIMESTAMP VALUES
    """)

    /// Reserved words that are whole operands.
    static let literalWords: Set<String> = words("""
    CURRENT_DATE CURRENT_TIME CURRENT_TIMESTAMP CURRENT_USER DEFAULT FALSE LOCALTIME LOCALTIMESTAMP MAXVALUE NULL TRUE UTC_DATE \
    UTC_TIME UTC_TIMESTAMP \\N
    """)

    /// Words before an operand that belong to it.
    static let operandPrefixes: Set<String> = words("ALL BINARY DISTINCT DISTINCTROW PRIOR")

    /// Reserved words between operands.
    static let operatorWords: Set<String> = words("BETWEEN COLLATE DIV IN IS LIKE MOD REGEXP RLIKE")

    /// Character set introducers.
    static let characterSetIntroducers: Set<String> = Set(characterSets.map { "_" + $0.uppercased() })

    /// Words that make one literal with the string after them (`DATE '2024-01-01'`); so do character set introducers
    /// (`_utf8mb4'x'`).
    static let literalPrefixes: Set<String> = words("DATE N TIME TIMESTAMP")

    /// The word of an ODBC escape (`{d '2024-01-01'}`).
    static let escapeWords: Set<String> = words("D FN OJ T TS")

    /// `FROM` inside these calls is part of the call (`EXTRACT(YEAR FROM d)`), not a FROM clause.
    static let callsWithFrom: Set<String> = words("EXTRACT OVERLAY POSITION SUBSTR SUBSTRING TRIM")

    /// `ORDER BY` inside these calls is part of the call.
    static let callsWithOrder: Set<String> = words("GROUP_CONCAT JSON_ARRAYAGG JSON_OBJECTAGG LISTAGG")

    /// Calls whose first argument is a unit.
    static let callsWithUnit: Set<String> = words("EXTRACT TIMESTAMPADD TIMESTAMPDIFF")

    static let aggregates: Set<String> = words("""
    ANY_VALUE AVG BIT_AND BIT_OR BIT_XOR COUNT GROUP_CONCAT JSON_ARRAYAGG JSON_OBJECTAGG LISTAGG MAX MIN STD STDDEV STDDEV_POP \
    STDDEV_SAMP ST_COLLECT SUM VARIANCE VAR_POP VAR_SAMP
    """)

    /// Functions that need OVER.
    static let windowFunctions: Set<String> = words("""
    CUME_DIST DENSE_RANK FIRST_VALUE LAG LAST_VALUE LEAD MEDIAN NTH_VALUE NTILE PERCENTILE_CONT PERCENTILE_DISC PERCENT_RANK RANK \
    ROW_NUMBER
    """)

    /// Words that end an unclosed parenthesis: no expression contains them.
    static let queryClauses: Set<String> = words("""
    CROSS EXCEPT FROM GROUP HAVING INNER INTERSECT INTO JOIN LIMIT NATURAL ORDER SELECT STRAIGHT_JOIN UNION WHERE WINDOW
    """)

    /// The clauses of a query, by the word they start with.
    enum Clause: Sendable {
        case from, `where`, groupBy, having, window, orderBy, limit, into, locking
    }

    static let clauses: [String: Clause] = [
        "FROM": .from, "WHERE": .where, "GROUP": .groupBy, "HAVING": .having, "WINDOW": .window, "ORDER": .orderBy,
        "LIMIT": .limit, "OFFSET": .limit, "INTO": .into, "FOR": .locking, "LOCK": .locking,
    ]

    static let setOperators: Set<String> = words("EXCEPT INTERSECT UNION")

    /// Reserved words that start a statement, wherever a clause of the statement before them would have to stand.
    static let reservedStatementStarts: Set<String> = words("""
    ALTER CALL CREATE DELETE DESCRIBE DROP EXPLAIN GRANT INSERT KILL REVOKE SELECT SHOW UPDATE
    """)

    static let intervalUnitWords: Set<String> = Set(intervalUnits)

    // MARK: Values of fixed lists

    static let intervalUnits: [String] = list("""
    DAY, HOUR, MINUTE, MONTH, WEEK, YEAR, SECOND, QUARTER, MICROSECOND, DAY_HOUR, DAY_MINUTE, DAY_SECOND, DAY_MICROSECOND, \
    HOUR_MINUTE, HOUR_SECOND, HOUR_MICROSECOND, MINUTE_SECOND, MINUTE_MICROSECOND, SECOND_MICROSECOND, YEAR_MONTH
    """)

    /// Types of columns, parameters and variables.
    static let dataTypes: [String] = list("""
    INT, BIGINT, VARCHAR, DECIMAL, DATETIME, TEXT, DATE, TIMESTAMP, TINYINT, CHAR, JSON, DOUBLE, BOOLEAN, ENUM, SMALLINT, MEDIUMINT, \
    FLOAT, TIME, YEAR, BLOB, MEDIUMTEXT, LONGTEXT, TINYTEXT, MEDIUMBLOB, LONGBLOB, TINYBLOB, BINARY, VARBINARY, BIT, SET, NUMERIC, \
    INTEGER, REAL, SERIAL, UUID, INET4, INET6, VECTOR, GEOMETRY, POINT, LINESTRING, POLYGON, MULTIPOINT, MULTILINESTRING, \
    MULTIPOLYGON, GEOMETRYCOLLECTION
    """)

    /// Words a type may start with, beyond those suggested.
    static let typeWords: Set<String> = Set(dataTypes).union(castTypes).union(words("""
    BOOL CHARACTER DEC FIXED FLOAT4 FLOAT8 INT1 INT2 INT3 INT4 INT8 LONG MIDDLEINT NATIONAL NUMBER NVARCHAR PRECISION RAW VARCHARACTER
    """))

    /// Types that have a sign.
    static let numericTypes: Set<String> = words("""
    BIGINT DEC DECIMAL DOUBLE FIXED FLOAT FLOAT4 FLOAT8 INT INT1 INT2 INT3 INT4 INT8 INTEGER MEDIUMINT MIDDLEINT NUMBER NUMERIC REAL \
    SMALLINT TINYINT
    """)
    /// Types that have a character set.
    static let textTypes: Set<String> = words("""
    CHAR CHARACTER ENUM LONG LONGTEXT MEDIUMTEXT SET TEXT TINYTEXT VARCHAR VARCHARACTER
    """)
    /// Types that need a length or their values.
    static let typesWithArguments: Set<String> = words("ENUM NVARCHAR SET VARBINARY VARCHAR VARCHARACTER VECTOR")

    /// Types of `CAST(… AS |`.
    static let castTypes: [String] = list("""
    SIGNED, UNSIGNED, CHAR, DECIMAL, DATE, DATETIME, JSON, TIME, DOUBLE, FLOAT, BINARY, YEAR, REAL, NCHAR, POINT, LINESTRING, POLYGON
    """)

    /// The storage engines of the servers supported, as they print them.
    static let engines: [String] = list("""
    InnoDB, MyISAM, MEMORY, ARCHIVE, CSV, BLACKHOLE, MERGE, FEDERATED, NDB, Aria, ColumnStore, RocksDB, S3, SPIDER
    """)

    static let characterSets: [String] = list("""
    utf8mb4, utf8mb3, utf8, latin1, ascii, binary, ucs2, utf16, utf16le, utf32, gbk, gb2312, gb18030, big5, sjis, cp932, ujis, eucjpms, \
    euckr, latin2, latin5, latin7, cp1250, cp1251, cp1256, cp1257, cp850, cp852, cp866, greek, hebrew, koi8r, koi8u, tis620
    """)

    static let collations: [String] = list("""
    utf8mb4_0900_ai_ci, utf8mb4_general_ci, utf8mb4_unicode_ci, utf8mb4_bin, utf8mb4_0900_as_cs, utf8mb4_0900_bin, \
    utf8mb4_unicode_520_ci, utf8mb4_uca1400_ai_ci, utf8mb3_general_ci, utf8mb3_unicode_ci, utf8mb3_bin, latin1_swedish_ci, \
    latin1_general_ci, latin1_bin, ascii_general_ci, ascii_bin, binary, gbk_chinese_ci, gbk_bin, gb18030_chinese_ci, big5_chinese_ci
    """)

    // MARK: Expressions

    static let queryStarters: [String] = list("SELECT, WITH, VALUES, TABLE")
    static let selectModifiers: [String] = list("""
    DISTINCT, ALL, STRAIGHT_JOIN, HIGH_PRIORITY, SQL_CALC_FOUND_ROWS, SQL_NO_CACHE, SQL_SMALL_RESULT, SQL_BIG_RESULT, SQL_BUFFER_RESULT
    """)
    static let selectModifierWords: Set<String> = Set(selectModifiers).union(["DISTINCTROW", "SQL_CACHE"])

    /// A condition starts.
    static let predicateStarters: [String] = list("""
    NOT, EXISTS, NOT EXISTS, CASE, NULL, TRUE, FALSE, INTERVAL, BINARY, CURRENT_DATE, CURRENT_TIMESTAMP, CURRENT_TIME, CURRENT_USER
    """)
    /// A value starts.
    static let valueStarters: [String] = list("""
    CASE, NULL, TRUE, FALSE, NOT, EXISTS, INTERVAL, BINARY, CURRENT_TIMESTAMP, CURRENT_DATE, CURRENT_TIME, CURRENT_USER
    """)
    /// The other side of a comparison starts.
    static let comparandStarters: [String] = list("""
    NULL, TRUE, FALSE, CURRENT_DATE, CURRENT_TIMESTAMP, CURRENT_TIME, CASE, INTERVAL, EXISTS, BINARY, CURRENT_USER
    """)
    static let quantifiers: [String] = list("ANY, ALL, SOME")
    private static let comparisons: [String] = list("""
    IN, LIKE, IS NULL, IS NOT NULL, BETWEEN, NOT IN, NOT LIKE, NOT BETWEEN, REGEXP, NOT REGEXP, RLIKE, IS TRUE, IS FALSE, IS NOT TRUE, \
    IS NOT FALSE
    """)
    private static let tests: [String] = comparisons.filter { $0.hasPrefix("IS ") }
    static let logicalOperators: [String] = list("AND, OR, XOR")

    /// The comparisons and tests that may follow.
    static func comparisons(_ reach: ExpressionState.Reach) -> [String] {
        switch reach {
        case .operand, .dateSum: comparisons
        case .sum, .pattern, .predicate: tests
        case .test, .nothing, .interval: []
        }
    }

    /// The other operators that may.
    static func otherOperators(_ reach: ExpressionState.Reach) -> [String] {
        switch reach {
        case .operand: ["DIV", "MOD", "COLLATE", "SOUNDS LIKE", "MEMBER OF"]
        case .dateSum: ["DIV", "MOD", "SOUNDS LIKE", "MEMBER OF"]
        case .sum: ["DIV", "MOD", "COLLATE"]
        case .pattern: ["ESCAPE", "COLLATE"]
        case .predicate, .test, .nothing, .interval: []
        }
    }
    static let afterNot: [String] = list("IN, LIKE, BETWEEN, REGEXP, RLIKE")
    static let afterIs = KeywordPhrases("NULL, NOT NULL, TRUE, FALSE, UNKNOWN, NOT TRUE, NOT FALSE, NOT UNKNOWN")
    static let sortDirections: [String] = list("ASC, DESC")

    /// Offered first inside a call.
    static let callOpeners: [String: [String]] = [
        "COUNT": ["DISTINCT"], "SUM": ["DISTINCT"], "AVG": ["DISTINCT"], "MIN": ["DISTINCT"], "MAX": ["DISTINCT"],
        "GROUP_CONCAT": ["DISTINCT"], "TRIM": ["BOTH", "LEADING", "TRAILING"],
    ]
    /// Offered first after an argument.
    static let callFollowers: [String: [String]] = [
        "CAST": ["AS"], "CONVERT": ["USING"], "EXTRACT": ["FROM"], "TRIM": ["FROM"], "SUBSTRING": ["FROM"],
        "SUBSTR": ["FROM"], "POSITION": ["IN"], "CHAR": ["USING"],
        "GROUP_CONCAT": ["ORDER BY", "SEPARATOR", "LIMIT"], "JSON_ARRAYAGG": ["ORDER BY"],
        "WEIGHT_STRING": ["AS"], "AGAINST": ["IN BOOLEAN MODE", "IN NATURAL LANGUAGE MODE", "WITH QUERY EXPANSION"],
    ]
    static let matchModes = KeywordPhrases("""
    IN BOOLEAN MODE, IN NATURAL LANGUAGE MODE, IN NATURAL LANGUAGE MODE WITH QUERY EXPANSION, WITH QUERY EXPANSION
    """)

    /// Functions that take no arguments.
    static let callsWithoutArguments: Set<String> = words("CUME_DIST DENSE_RANK PERCENT_RANK RANK ROW_NUMBER")
    /// Functions whose first argument is no condition.
    static let callsOfSums: Set<String> = words("AGAINST JSON_VALUE POSITION")
    /// Functions whose second argument is an interval.
    static let callsWithInterval: Set<String> = words("DATE_ADD DATE_SUB")
    /// After the path of JSON_VALUE and of a column of JSON_TABLE.
    static let jsonReplies = KeywordPhrases("DEFAULT, NULL ON EMPTY, ERROR ON EMPTY, NULL ON ERROR, ERROR ON ERROR")
    static let jsonOccasions = KeywordPhrases("ON EMPTY, ON ERROR")

    static let windowClauses: [String] = list("PARTITION BY, ORDER BY, ROWS BETWEEN, RANGE BETWEEN, ROWS, RANGE, GROUPS")
    static let windowFrames = KeywordPhrases("UNBOUNDED PRECEDING, UNBOUNDED FOLLOWING, CURRENT ROW")
    static let windowFrameStarts: [String] = list("BETWEEN, UNBOUNDED PRECEDING, CURRENT ROW")
    static let windowFrameBounds: [String] = list("UNBOUNDED PRECEDING, CURRENT ROW, UNBOUNDED FOLLOWING")

    /// What follows an item of a list that is, or starts with, a plain name.
    static let afterListedName: Set<String> = words(", ) = := ASC DESC WITH ;")

    // MARK: Queries

    static let setOperations: [String] = list("UNION ALL, UNION, EXCEPT, INTERSECT")
    static let afterSetOperator: [String] = list("ALL, SELECT, DISTINCT, VALUES, TABLE")
    static let afterSetQuantifier: [String] = list("SELECT, VALUES, TABLE")
    static let locking: [String] = list("FOR UPDATE, FOR SHARE, LOCK IN SHARE MODE")
    static let rowLocks: [String] = list("FOR UPDATE, FOR SHARE")
    static let joins = KeywordPhrases("""
    JOIN, LEFT JOIN, INNER JOIN, RIGHT JOIN, CROSS JOIN, LEFT OUTER JOIN, RIGHT OUTER JOIN, NATURAL JOIN, NATURAL LEFT JOIN, \
    NATURAL LEFT OUTER JOIN, NATURAL RIGHT JOIN, NATURAL RIGHT OUTER JOIN, NATURAL INNER JOIN, STRAIGHT_JOIN
    """)
    /// Joins suggested whole.
    static let joinPhrases: [String] = list("JOIN, LEFT JOIN, INNER JOIN, RIGHT JOIN, CROSS JOIN, NATURAL JOIN, STRAIGHT_JOIN")
    static let indexHints: [String] = list("FORCE INDEX, USE INDEX, IGNORE INDEX")
    static let indexHintPurposes = KeywordPhrases("FOR JOIN, FOR ORDER BY, FOR GROUP BY")
    static let intoTargets: [String] = list("OUTFILE, DUMPFILE")
    static let shareLock = KeywordPhrases("LOCK IN SHARE MODE")
    static let forLocks = KeywordPhrases("UPDATE, SHARE")
    static let lockOptions = KeywordPhrases("NOWAIT, SKIP LOCKED")
    static let rowFormatOptions = KeywordPhrases("""
    CHARACTER SET, FIELDS TERMINATED BY, FIELDS ENCLOSED BY, FIELDS OPTIONALLY ENCLOSED BY, FIELDS ESCAPED BY, COLUMNS TERMINATED BY, \
    COLUMNS ENCLOSED BY, COLUMNS OPTIONALLY ENCLOSED BY, COLUMNS ESCAPED BY, LINES TERMINATED BY, LINES STARTING BY, TERMINATED BY, \
    ENCLOSED BY, OPTIONALLY ENCLOSED BY, ESCAPED BY, STARTING BY
    """)

    private static let sortedEnd: [String] = locking + list("INTO OUTFILE")
    private static let queryEnd: [String] = setOperations + sortedEnd
    /// What a query can have only where it is the whole statement.
    static let statementOnly: Set<String> = Set(list("INTO, INTO OUTFILE"))
    static let afterOutput: [String] = list("FROM, AS, INTO, WHERE, GROUP BY, HAVING, ORDER BY, LIMIT") + setOperations
    static let afterSource: [String] = list("WHERE") + joinPhrases + list("GROUP BY, ORDER BY, LIMIT, HAVING, WINDOW") + queryEnd
    static let afterWhere: [String] = list("GROUP BY, ORDER BY, LIMIT, HAVING, WINDOW") + queryEnd
    static let afterGroupBy: [String] = list("HAVING, ORDER BY, LIMIT, WITH ROLLUP, WINDOW") + queryEnd
    static let afterHaving: [String] = list("ORDER BY, LIMIT, WINDOW") + queryEnd
    static let afterWindow: [String] = list("ORDER BY, LIMIT") + queryEnd
    static let afterOrderBy: [String] = list("LIMIT") + sortedEnd
    static let afterLimit: [String] = list("OFFSET") + sortedEnd
    static let afterOffset: [String] = sortedEnd
    /// After a query that is an operand of a set operation, or the whole of one.
    static let afterQuery: [String] = setOperations + list("ORDER BY, LIMIT")
    static let afterCommonTables: [String] = list("SELECT, UPDATE, DELETE FROM, VALUES, TABLE")
    /// After INTO, where the FROM clause is still to come.
    static let afterInto: [String] = list("FROM, WHERE, GROUP BY, HAVING, ORDER BY, LIMIT") + locking

    // MARK: Changes

    static let insertPrefixes: [String] = list("INTO, IGNORE INTO, IGNORE, LOW_PRIORITY, HIGH_PRIORITY, DELAYED")
    static let replacePrefixes: [String] = list("INTO, LOW_PRIORITY, DELAYED")
    static let insertModifierWords: Set<String> = words("DELAYED HIGH_PRIORITY IGNORE LOW_PRIORITY QUICK")
    static let afterInsertTarget: [String] = list("VALUES, SELECT, SET, WITH, TABLE, PARTITION")
    static let afterInsertColumns: [String] = list("VALUES, SELECT, WITH, TABLE")
    static let afterInsertRows: [String] = list("ON DUPLICATE KEY UPDATE, AS, RETURNING")
    static let insertTail: [String] = list("ON DUPLICATE KEY UPDATE, RETURNING")
    static let onDuplicateKey = KeywordPhrases("ON DUPLICATE KEY UPDATE")
    static let updatePrefixes: [String] = list("LOW_PRIORITY, IGNORE")
    static let afterUpdateSource: [String] = list("SET") + joinPhrases
    static let afterAssignment: [String] = list("WHERE, ORDER BY, LIMIT")
    static let deletePrefixes: [String] = list("FROM, LOW_PRIORITY, QUICK, IGNORE")
    static let afterDeleteSource: [String] = list("WHERE, USING, ORDER BY, LIMIT, RETURNING")
    static let afterChangeWhere: [String] = list("ORDER BY, LIMIT")
    static let loadPrefixes = KeywordPhrases("INFILE, LOCAL, LOW_PRIORITY, CONCURRENT")
    static let intoTable = KeywordPhrases("INTO TABLE")
    static let rowFormatStarts: [String] = rowFormatOptions.texts.filter { $0.hasPrefix("FIELDS") || $0.hasPrefix("LINES") }

    // MARK: Statements

    static let statementStarters: [String] = SQLKeywords.statementStarters
    /// In the body of a routine or trigger: what only a body has, and the statements it mostly consists of.
    static let bodyStarters: [String] = list("""
    SELECT, INSERT INTO, UPDATE, DELETE FROM, SET, CALL, IF, CASE, WHILE, LOOP, REPEAT, BEGIN, RETURN, LEAVE, ITERATE, OPEN, FETCH, CLOSE, \
    SIGNAL SQLSTATE, RESIGNAL, GET DIAGNOSTICS
    """)
    /// What procedures and events can run besides; triggers and functions, parts of a statement, cannot.
    static let procedureStarters: [String] = statementStarters.filter { (starter: String) -> Bool in
        !bodyStarters.contains(starter) && !["USE", "LOCK TABLES", "UNLOCK TABLES"].contains(starter)
    }
    static let functionStarters: [String] = list("WITH, REPLACE INTO")
    /// Statements that enclose others and end with END and their name.
    static let compounds: [String] = list("IF, CASE, WHILE, LOOP, REPEAT")
    /// After a statement inside one of them, or in BEGIN.
    static let bodyClosers: [String: [String]] = [
        "BEGIN": list("END"), "BEGIN HANDLER": list("END"), "IF": list("ELSEIF, ELSE, END IF"), "CASE": list("WHEN, ELSE, END CASE"), "WHILE": list("END WHILE"),
        "LOOP": list("END LOOP"), "REPEAT": list("UNTIL"), "IF ELSE": list("END IF"), "CASE ELSE": list("END CASE"),
    ]
    /// After the condition of one of them.
    static let bodyFollowers: [String: [String]] = [
        "IF": list("THEN"), "ELSEIF": list("THEN"), "WHEN": list("THEN"), "WHILE": list("DO"), "CASE": list("WHEN"),
        "UNTIL": list("END REPEAT"),
    ]
    /// After `label:`.
    static let labelled: [String] = list("BEGIN, LOOP, REPEAT, WHILE")
    static let explainable: [String] = list("""
    SELECT, WITH, INSERT INTO, REPLACE INTO, UPDATE, DELETE FROM, TABLE, ANALYZE, FORMAT=TREE, FORMAT=JSON, FORMAT=TRADITIONAL, \
    FOR CONNECTION
    """)
    static let explained: [String] = list("SELECT, WITH, INSERT INTO, REPLACE INTO, UPDATE, DELETE FROM, TABLE")
    static let explainFormats: [String] = list("TREE, JSON, TRADITIONAL")

    static let showTargets = KeywordPhrases(SQLKeywords.showTargets + list("""
    COLUMNS IN, FULL COLUMNS IN, FIELDS FROM, INDEXES FROM, KEYS FROM, INDEX IN, CREATE DATABASE, CREATE USER, SCHEMAS, \
    EXTENDED COLUMNS FROM, STORAGE ENGINES, ENGINE, FULL TRIGGERS, PROCEDURE CODE, FUNCTION CODE, PROFILE, BINLOG EVENTS, \
    RELAYLOG EVENTS, SLAVE HOSTS, SESSION STATUS, LOCAL VARIABLES, CREATE SCHEMA, CREATE SEQUENCE
    """))
    /// What `SHOW … FROM db` lists of a database.
    static let showsOfDatabase: Set<String> = Set(list("""
    TABLES, FULL TABLES, TABLE STATUS, OPEN TABLES, TRIGGERS, FULL TRIGGERS, EVENTS
    """))
    static let showsWithFilter: Set<String> = Set(list("""
    DATABASES, SCHEMAS, VARIABLES, GLOBAL VARIABLES, SESSION VARIABLES, LOCAL VARIABLES, STATUS, GLOBAL STATUS, SESSION STATUS, \
    PROCEDURE STATUS, FUNCTION STATUS, CHARACTER SET, COLLATION
    """))
    static let showFilters: [String] = list("LIKE, WHERE")
    static let engineReports: [String] = list("STATUS, MUTEX, LOGS")

    static let setScopes = KeywordPhrases("""
    SESSION, GLOBAL, NAMES, CHARACTER SET, TRANSACTION ISOLATION LEVEL, TRANSACTION READ ONLY, TRANSACTION READ WRITE, \
    SESSION TRANSACTION ISOLATION LEVEL, SESSION TRANSACTION READ ONLY, SESSION TRANSACTION READ WRITE, \
    GLOBAL TRANSACTION ISOLATION LEVEL, GLOBAL TRANSACTION READ ONLY, GLOBAL TRANSACTION READ WRITE, PERSIST, PERSIST_ONLY, LOCAL, \
    PASSWORD, CHARSET, DEFAULT ROLE, ROLE, STATEMENT
    """)
    /// After the first of several settings.
    static let listedSetScopes = KeywordPhrases("SESSION, GLOBAL, NAMES, CHARACTER SET, PERSIST, PERSIST_ONLY, LOCAL, CHARSET")
    static let isolationLevels = KeywordPhrases("REPEATABLE READ, READ COMMITTED, READ UNCOMMITTED, SERIALIZABLE")
    static let settingValues: [String] = list("DEFAULT, ON, OFF, NULL")
    /// Reserved words that are values of variables.
    static let settingWords: Set<String> = words("ALL BINARY ON READ ROW WRITE")
    static let setNamesOptions: [String] = list("COLLATE")

    static let startTargets = KeywordPhrases("""
    TRANSACTION, TRANSACTION READ ONLY, TRANSACTION READ WRITE, TRANSACTION WITH CONSISTENT SNAPSHOT, REPLICA, SLAVE, GROUP_REPLICATION
    """)
    static let stopTargets = KeywordPhrases("REPLICA, SLAVE, GROUP_REPLICATION")
    static let killTargets = KeywordPhrases("QUERY, CONNECTION, HARD, SOFT, USER")
    static let beginTargets = KeywordPhrases("WORK, NOT ATOMIC")
    static let commitOptions = KeywordPhrases("WORK, AND CHAIN, AND NO CHAIN, RELEASE, NO RELEASE")
    static let rollbackOptions = KeywordPhrases("TO SAVEPOINT, TO, WORK, AND CHAIN, AND NO CHAIN, RELEASE, NO RELEASE")
    static let releaseTargets = KeywordPhrases("SAVEPOINT")
    static let flushTargets = KeywordPhrases("""
    TABLES, PRIVILEGES, LOGS, STATUS, TABLES WITH READ LOCK, TABLE, HOSTS, BINARY LOGS, ENGINE LOGS, ERROR LOGS, GENERAL LOGS, \
    SLOW LOGS, RELAY LOGS, USER_RESOURCES, OPTIMIZER_COSTS, LOCAL, NO_WRITE_TO_BINLOG
    """)
    static let afterFlushTable = KeywordPhrases("WITH READ LOCK, FOR EXPORT")
    static let lockTargets = KeywordPhrases("TABLES, TABLE, INSTANCE FOR BACKUP")
    static let unlockTargets = KeywordPhrases("TABLES, TABLE, INSTANCE")
    static let lockModes = KeywordPhrases("READ, WRITE, READ LOCAL, LOW_PRIORITY WRITE")
    static let maintenanceTargets = KeywordPhrases("TABLE, TABLES, LOCAL TABLE, NO_WRITE_TO_BINLOG TABLE")
    static let afterMaintained: [String: [String]] = [
        "CHECK": list("FOR UPGRADE, QUICK, FAST, MEDIUM, EXTENDED, CHANGED"), "CHECKSUM": list("QUICK, EXTENDED"),
        "REPAIR": list("QUICK, EXTENDED, USE_FRM"), "ANALYZE": list("UPDATE HISTOGRAM ON, DROP HISTOGRAM ON, PERSISTENT FOR ALL"),
        "OPTIMIZE": list("NOWAIT, WAIT"),
    ]

    static let privileges = KeywordPhrases("""
    SELECT, INSERT, UPDATE, DELETE, ALL PRIVILEGES, ALL, CREATE, ALTER, DROP, INDEX, EXECUTE, REFERENCES, CREATE VIEW, SHOW VIEW, TRIGGER, \
    EVENT, CREATE ROUTINE, ALTER ROUTINE, CREATE TEMPORARY TABLES, LOCK TABLES, USAGE, PROCESS, RELOAD, SHUTDOWN, SUPER, FILE, \
    SHOW DATABASES, REPLICATION CLIENT, REPLICATION SLAVE, CREATE USER, CREATE ROLE, DROP ROLE, GRANT OPTION, PROXY
    """)
    /// After the first of several privileges.
    static let listedPrivileges: [String] = privileges.texts.filter { !["ALL", "ALL PRIVILEGES", "PROXY"].contains($0) }
    static let grantObjects: [String] = list("TABLE, FUNCTION, PROCEDURE")
    static let privilegeGrantOptions: [String] = list("WITH GRANT OPTION, AS, REQUIRE SSL")
    static let roleGrantOptions: [String] = list("WITH ADMIN OPTION")
    static let grantOptions = KeywordPhrases(privilegeGrantOptions + roleGrantOptions)

    // MARK: Definitions

    static let createObjects = KeywordPhrases("""
    TABLE, VIEW, INDEX, DATABASE, UNIQUE INDEX, PROCEDURE, FUNCTION, TRIGGER, EVENT, USER, ROLE, TEMPORARY TABLE, OR REPLACE VIEW, \
    OR REPLACE TABLE, OR REPLACE, TABLE IF NOT EXISTS, DATABASE IF NOT EXISTS, SCHEMA, SCHEMA IF NOT EXISTS, TEMPORARY TABLE IF NOT EXISTS, \
    VIEW IF NOT EXISTS, EVENT IF NOT EXISTS, TRIGGER IF NOT EXISTS, PROCEDURE IF NOT EXISTS, FUNCTION IF NOT EXISTS, USER IF NOT EXISTS, \
    ROLE IF NOT EXISTS, INDEX IF NOT EXISTS, FULLTEXT INDEX, SPATIAL INDEX, SEQUENCE, SERVER, TABLESPACE, AGGREGATE FUNCTION, DEFINER, \
    ALGORITHM, SQL SECURITY DEFINER, SQL SECURITY INVOKER, UNIQUE, FULLTEXT, SPATIAL, TEMPORARY
    """)
    /// Words before the kind of object in CREATE and DROP.
    static let objectModifiers: Set<String> = words("AGGREGATE FULLTEXT OR REPLACE SPATIAL TEMPORARY UNIQUE")
    static let viewAlgorithms: [String] = list("MERGE, TEMPTABLE, UNDEFINED")
    static let security = KeywordPhrases("SQL SECURITY DEFINER, SQL SECURITY INVOKER")
    static let views = KeywordPhrases("VIEW")
    /// What has a definer.
    static let definedObjects = KeywordPhrases("""
    VIEW, PROCEDURE, FUNCTION, TRIGGER, EVENT, PROCEDURE IF NOT EXISTS, FUNCTION IF NOT EXISTS, TRIGGER IF NOT EXISTS, EVENT IF NOT EXISTS, \
    AGGREGATE FUNCTION
    """)
    static let alteredDefinitions = KeywordPhrases("VIEW, EVENT")
    /// After OR REPLACE. MySQL replaces views only.
    static let replacedObjects = KeywordPhrases("""
    VIEW, TABLE, PROCEDURE, FUNCTION, TRIGGER, EVENT, INDEX, UNIQUE INDEX, DATABASE, USER, ROLE, SEQUENCE, TEMPORARY TABLE
    """)
    static let alterObjects = KeywordPhrases("""
    TABLE, DATABASE, VIEW, EVENT, PROCEDURE, FUNCTION, USER, SCHEMA, SEQUENCE, SERVER, TABLESPACE, INSTANCE, IGNORE TABLE, ONLINE TABLE, \
    DEFINER, ALGORITHM, SQL SECURITY DEFINER, SQL SECURITY INVOKER, TABLE IF EXISTS
    """)
    static let dropObjects = KeywordPhrases("""
    TABLE, VIEW, INDEX, DATABASE, PROCEDURE, FUNCTION, TRIGGER, EVENT, USER, ROLE, TEMPORARY TABLE, TABLE IF EXISTS, VIEW IF EXISTS, \
    DATABASE IF EXISTS, TEMPORARY TABLE IF EXISTS, SCHEMA, SCHEMA IF EXISTS, INDEX IF EXISTS, PROCEDURE IF EXISTS, FUNCTION IF EXISTS, \
    TRIGGER IF EXISTS, EVENT IF EXISTS, USER IF EXISTS, ROLE IF EXISTS, PREPARE, SEQUENCE, SEQUENCE IF EXISTS, SERVER, TABLESPACE, TABLES
    """)
    static let ifExists = KeywordPhrases("IF EXISTS")
    static let ifNotExists = KeywordPhrases("IF NOT EXISTS")
    static let dropBehaviours: [String] = list("CASCADE, RESTRICT")
    static let renameObjects = KeywordPhrases("TABLE, TABLES, USER")
    static let indexMethods = KeywordPhrases("BTREE, HASH, RTREE")
    static let afterIndexName: [String] = list("ON, USING BTREE, USING HASH")
    static let indexMethodOptions: [String] = list("USING BTREE, USING HASH")
    static let indexOptions: [String] = list("COMMENT, VISIBLE, INVISIBLE, KEY_BLOCK_SIZE")
    /// Of CREATE INDEX and DROP INDEX, after the index's own.
    static let indexStatementOptions: [String] = list("ALGORITHM, LOCK")
    static let allIndexOptions = KeywordPhrases("""
    USING BTREE, USING HASH, USING RTREE, WITH PARSER, COMMENT, VISIBLE, INVISIBLE, KEY_BLOCK_SIZE, ALGORITHM, LOCK
    """)
    static let indexOptionsWithValue: Set<String> = Set(list("WITH PARSER, COMMENT, KEY_BLOCK_SIZE, ALGORITHM, LOCK"))
    static let characterSetOption = KeywordPhrases("CHARACTER SET, CHARSET")
    static let databaseOptions = KeywordPhrases("""
    CHARACTER SET, COLLATE, DEFAULT CHARACTER SET, DEFAULT COLLATE, CHARSET, DEFAULT CHARSET, ENCRYPTION, COMMENT
    """)
    static let alteredDatabaseOptions = KeywordPhrases(databaseOptions.texts + ["READ ONLY"])
    static let triggerTimes = KeywordPhrases("""
    BEFORE INSERT ON, BEFORE UPDATE ON, BEFORE DELETE ON, AFTER INSERT ON, AFTER UPDATE ON, AFTER DELETE ON
    """)
    static let triggerRows = KeywordPhrases("FOR EACH ROW")
    static let triggerOrders = KeywordPhrases("FOLLOWS, PRECEDES")
    static let checkOptions = KeywordPhrases("WITH CHECK OPTION, WITH CASCADED CHECK OPTION, WITH LOCAL CHECK OPTION")
    static let routineOptions = KeywordPhrases("""
    DETERMINISTIC, NOT DETERMINISTIC, READS SQL DATA, MODIFIES SQL DATA, NO SQL, CONTAINS SQL, SQL SECURITY DEFINER, \
    SQL SECURITY INVOKER, COMMENT, LANGUAGE SQL
    """)
    static let alteredRoutineOptions = KeywordPhrases(routineOptions.texts.filter { !$0.hasSuffix("DETERMINISTIC") })
    static let parameterModes: Set<String> = words("IN INOUT OUT")
    static let parameterModeList: [String] = list("IN, OUT, INOUT")
    static let eventOptions = KeywordPhrases("""
    ON SCHEDULE EVERY, ON SCHEDULE AT, STARTS, ENDS, ON COMPLETION PRESERVE, ON COMPLETION NOT PRESERVE, RENAME TO, ENABLE, DISABLE, \
    DISABLE ON SLAVE, DISABLE ON REPLICA, COMMENT, DO
    """)

    /// What a definition in `CREATE TABLE t (` may start with besides a column's name.
    static let tableElements = KeywordPhrases("""
    PRIMARY KEY, INDEX, KEY, UNIQUE KEY, UNIQUE INDEX, UNIQUE, FOREIGN KEY, CONSTRAINT, CHECK, FULLTEXT INDEX, FULLTEXT KEY, FULLTEXT, \
    SPATIAL INDEX, SPATIAL KEY, SPATIAL, PERIOD FOR SYSTEM_TIME
    """)
    /// The same before any column; `(LIKE other)` is a whole definition.
    static let firstTableElements: [String] = tableElements.texts.map { $0.hasPrefix("PERIOD") ? "LIKE" : $0 }
    static let constraints = KeywordPhrases("PRIMARY KEY, UNIQUE KEY, UNIQUE INDEX, UNIQUE, FOREIGN KEY, CHECK")
    static let columnAttributes = KeywordPhrases("""
    NOT NULL, DEFAULT, COMMENT, AUTO_INCREMENT, PRIMARY KEY, UNIQUE KEY, UNSIGNED, NULL, COLLATE, CHARACTER SET, \
    ON UPDATE CURRENT_TIMESTAMP, DEFAULT CURRENT_TIMESTAMP, GENERATED ALWAYS AS, AS, STORED, VIRTUAL, UNIQUE, KEY, CHARSET, \
    REFERENCES, CHECK, CONSTRAINT, INVISIBLE, VISIBLE, ZEROFILL, SIGNED, BINARY, COLUMN_FORMAT, STORAGE, SRID, PERSISTENT, \
    ENFORCED, NOT ENFORCED, ON UPDATE, WITH SYSTEM VERSIONING, WITHOUT SYSTEM VERSIONING
    """)
    /// After `AS (expression)` of a column.
    static let generatedKinds: [String] = list("STORED, VIRTUAL, PERSISTENT")
    /// After `CHECK (condition)`.
    static let enforcements: [String] = list("NOT ENFORCED, ENFORCED")
    static let enforcement = KeywordPhrases(enforcements)
    static let columnPlaces: [String] = list("AFTER, FIRST")
    static let columnDefaults: [String] = list("NULL, CURRENT_TIMESTAMP, TRUE, FALSE")
    static let alterColumnDefaults: [String] = list("NULL, TRUE, FALSE")
    static let referenceOptions = KeywordPhrases("ON DELETE, ON UPDATE, MATCH FULL, MATCH PARTIAL, MATCH SIMPLE")
    static let referenceActions = KeywordPhrases("CASCADE, SET NULL, RESTRICT, NO ACTION, SET DEFAULT")
    static let tableOptions = KeywordPhrases("""
    ENGINE, DEFAULT CHARSET, COLLATE, COMMENT, AUTO_INCREMENT, ROW_FORMAT, CHARACTER SET, CHARSET, DEFAULT CHARACTER SET, \
    DEFAULT COLLATE, KEY_BLOCK_SIZE, COMPRESSION, ENCRYPTION, MAX_ROWS, MIN_ROWS, AVG_ROW_LENGTH, CHECKSUM, DATA DIRECTORY, \
    INDEX DIRECTORY, DELAY_KEY_WRITE, INSERT_METHOD, PACK_KEYS, STATS_AUTO_RECALC, STATS_PERSISTENT, STATS_SAMPLE_PAGES, TABLESPACE, \
    UNION, WITH SYSTEM VERSIONING, TRANSACTIONAL, PAGE_CHECKSUM, AUTOEXTEND_SIZE
    """)
    /// What may end a CREATE TABLE.
    static let tableTail: [String] = list("PARTITION BY") + tableQuery
    static let tableQuery: [String] = list("AS, SELECT, IGNORE, REPLACE")
    static let rowFormats: [String] = list("DYNAMIC, COMPACT, COMPRESSED, REDUNDANT, FIXED, PAGE, DEFAULT")
    static let partitionings = KeywordPhrases("""
    RANGE, RANGE COLUMNS, LIST, LIST COLUMNS, HASH, KEY, LINEAR HASH, LINEAR KEY, SYSTEM_TIME
    """)
    static let subpartitionings = KeywordPhrases("HASH, KEY, LINEAR HASH, LINEAR KEY")
    static let partitionValues = KeywordPhrases("VALUES LESS THAN, VALUES LESS THAN MAXVALUE, VALUES IN")
    static let partitionOptions = KeywordPhrases("ENGINE, COMMENT, DATA DIRECTORY, INDEX DIRECTORY, MAX_ROWS, MIN_ROWS, TABLESPACE")

    static let alterTableActions = KeywordPhrases("""
    ADD COLUMN, DROP COLUMN, MODIFY COLUMN, CHANGE COLUMN, RENAME COLUMN, ADD INDEX, ADD UNIQUE INDEX, ADD PRIMARY KEY, ADD FOREIGN KEY, \
    ADD CONSTRAINT, DROP INDEX, DROP PRIMARY KEY, DROP FOREIGN KEY, ALTER COLUMN, RENAME TO, RENAME INDEX, CONVERT TO CHARACTER SET, \
    ADD, DROP, MODIFY, CHANGE, RENAME, ALTER, ADD KEY, ADD UNIQUE KEY, ADD UNIQUE, ADD FULLTEXT INDEX, ADD FULLTEXT KEY, ADD FULLTEXT, \
    ADD SPATIAL INDEX, ADD SPATIAL KEY, ADD SPATIAL, ADD CHECK, ADD PARTITION, DROP KEY, DROP CONSTRAINT, DROP CHECK, DROP PARTITION, \
    RENAME AS, RENAME KEY, ALTER INDEX, ALTER CHECK, ALTER CONSTRAINT, DISABLE KEYS, ENABLE KEYS, ORDER BY, FORCE, ALGORITHM, LOCK, \
    TRUNCATE PARTITION, REORGANIZE PARTITION, EXCHANGE PARTITION, ANALYZE PARTITION, CHECK PARTITION, OPTIMIZE PARTITION, \
    REBUILD PARTITION, REPAIR PARTITION, COALESCE PARTITION, REMOVE PARTITIONING, DISCARD TABLESPACE, IMPORT TABLESPACE, \
    WITH VALIDATION, WITHOUT VALIDATION, ADD COLUMN IF NOT EXISTS, DROP COLUMN IF EXISTS, MODIFY COLUMN IF EXISTS, \
    CHANGE COLUMN IF EXISTS, ADD INDEX IF NOT EXISTS, DROP INDEX IF EXISTS, ADD KEY IF NOT EXISTS, DROP FOREIGN KEY IF EXISTS, \
    DROP CONSTRAINT IF EXISTS
    """)
    /// Those that are the whole of an ALTER TABLE.
    static let loneAlterations: Set<String> = Set(alterTableActions.texts.filter { (action: String) -> Bool in
        action.hasSuffix("PARTITION") || action.hasSuffix("TABLESPACE") || action == "REMOVE PARTITIONING"
    })
    static let alterColumnActions = KeywordPhrases("SET DEFAULT, DROP DEFAULT, SET VISIBLE, SET INVISIBLE")
    static let alterIndexActions: [String] = list("VISIBLE, INVISIBLE")
    static let alterAlgorithms: [String] = list("INSTANT, INPLACE, COPY, DEFAULT, NOCOPY")
    static let alterLocks: [String] = list("NONE, SHARED, DEFAULT, EXCLUSIVE")

    /// In their order; those from `mixedAccountOptions` on are in any.
    static let accountOptions = KeywordPhrases("""
    IDENTIFIED BY, IDENTIFIED WITH, DEFAULT ROLE, REQUIRE SSL, PASSWORD EXPIRE, ACCOUNT LOCK, ACCOUNT UNLOCK
    """)
    static let mixedAccountOptions = 4
    static let accountOptionsWithValue: Set<String> = Set(list("IDENTIFIED BY, IDENTIFIED WITH, DEFAULT ROLE"))
}

/// Phrases of a fixed grammar, with their words, to be matched word by word.
struct KeywordPhrases: Sendable {
    let texts: [String]
    let words: [[String]]
    /// The first word of every phrase.
    let starts: Set<String>

    init(_ text: String) {
        self.init(CompletionKeywords.list(text))
    }

    init(_ phrases: [String]) {
        texts = phrases
        words = phrases.map { (phrase: String) -> [String] in phrase.split(separator: " ").map(String.init) }
        starts = Set(words.compactMap(\.first))
    }
}
