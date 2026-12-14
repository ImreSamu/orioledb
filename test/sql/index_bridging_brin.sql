CREATE SCHEMA index_bridging_brin;
SET SESSION search_path = 'index_bridging_brin';
CREATE EXTENSION orioledb;
\set VERBOSITY terse
CREATE EXTENSION pageinspect;
\set VERBOSITY default

-- Min/max summaries of a single-column integer BRIN index
CREATE FUNCTION brin_ranges(idx regclass)
	RETURNS TABLE (blknum bigint, lo int, hi int) AS $$
	SELECT blknum, m[1]::int, m[2]::int
	FROM brin_page_items(get_raw_page(idx::text, 2), idx),
		 regexp_match(value, '^\{(-?\d+) \.\. (-?\d+)\}$') m
	WHERE NOT empty;
$$ LANGUAGE sql;

-- Each range has one summary and the summaries do not overlap
CREATE FUNCTION brin_ranges_check(idx regclass)
	RETURNS TABLE (one_per_range bool, disjoint bool, lo int, hi int) AS $$
	SELECT count(*) = count(DISTINCT blknum),
		   bool_and(prev_hi IS NULL OR r.lo > prev_hi),
		   min(r.lo), max(r.hi)
	FROM (SELECT *, lag(hi) OVER (ORDER BY blknum) prev_hi
		  FROM brin_ranges(idx)) r;
$$ LANGUAGE sql;

-- Bitmap scans only, so the BRIN index is used
SET enable_seqscan = off;
SET enable_indexscan = off;
SET enable_bitmapscan = on;

-- Summarizing a range must only take the rows of that range
CREATE TABLE o_brin_summarize (id int PRIMARY KEY, v int) USING orioledb;
ALTER TABLE o_brin_summarize SET (index_bridging);
INSERT INTO o_brin_summarize VALUES (1, 1);
CREATE INDEX o_brin_summarize_ix ON o_brin_summarize
	USING brin (v) WITH (pages_per_range = 1);
INSERT INTO o_brin_summarize SELECT i, i FROM generate_series(2, 2000) i;
SELECT brin_summarize_new_values('o_brin_summarize_ix') > 0;
SELECT * FROM brin_ranges_check('o_brin_summarize_ix');
CREATE TABLE o_brin_summarize_ranges AS
	SELECT * FROM brin_ranges('o_brin_summarize_ix');
SELECT brin_desummarize_range('o_brin_summarize_ix', 2);
SELECT brin_summarize_range('o_brin_summarize_ix', 2);
SELECT count(*) FROM
	(SELECT * FROM brin_ranges('o_brin_summarize_ix')
	 EXCEPT SELECT * FROM o_brin_summarize_ranges) changed;
SELECT count(*) FROM o_brin_summarize o
	WHERE (SELECT count(*) FROM o_brin_summarize i WHERE i.v = o.v) <> 1;

-- Updates give rows new, higher bridge ctids: a build must still pass rows
-- in bridge ctid order
CREATE TABLE o_brin_build (id int PRIMARY KEY, v int) USING orioledb;
ALTER TABLE o_brin_build SET (index_bridging);
INSERT INTO o_brin_build SELECT i, i FROM generate_series(1, 3000) i;
CREATE INDEX o_brin_build_ix1 ON o_brin_build USING brin (v);
UPDATE o_brin_build SET v = v WHERE id <= 300;
UPDATE o_brin_build SET v = -id WHERE id BETWEEN 301 AND 310;
DROP INDEX o_brin_build_ix1;
CREATE INDEX o_brin_build_ix2 ON o_brin_build
	USING brin (v) WITH (pages_per_range = 1);
SELECT one_per_range FROM brin_ranges_check('o_brin_build_ix2');
EXPLAIN (COSTS OFF) SELECT * FROM o_brin_build WHERE v = 1;
SELECT count(*) FROM o_brin_build o
	WHERE (SELECT count(*) FROM o_brin_build i WHERE i.v = o.v) <> 1;
DROP INDEX o_brin_build_ix2;
CREATE INDEX CONCURRENTLY o_brin_build_ix3 ON o_brin_build
	USING brin (v) WITH (pages_per_range = 1);
SELECT count(*) FROM o_brin_build o
	WHERE (SELECT count(*) FROM o_brin_build i WHERE i.v = o.v) <> 1;
DROP INDEX o_brin_build_ix3;
-- Partial and expression indexes
CREATE INDEX o_brin_build_ix4 ON o_brin_build
	USING brin (v) WITH (pages_per_range = 1) WHERE id % 2 = 0;
SELECT count(*) FROM o_brin_build o
	WHERE id % 2 = 0 AND
		  (SELECT count(*) FROM o_brin_build i
		   WHERE i.v = o.v AND i.id % 2 = 0) <> 1;
DROP INDEX o_brin_build_ix4;
CREATE INDEX o_brin_build_ix5 ON o_brin_build
	USING brin ((v * 2)) WITH (pages_per_range = 1);
SELECT count(*) FROM o_brin_build o
	WHERE (SELECT count(*) FROM o_brin_build i WHERE i.v * 2 = o.v * 2) <> 1;

-- The same without a primary key: bridge entries refer to the surrogate ctid
CREATE TABLE o_brin_build_noPK (v int) USING orioledb;
ALTER TABLE o_brin_build_noPK SET (index_bridging);
INSERT INTO o_brin_build_noPK SELECT i FROM generate_series(1, 3000) i;
CREATE INDEX o_brin_build_noPK_ix1 ON o_brin_build_noPK USING brin (v);
UPDATE o_brin_build_noPK SET v = v WHERE v <= 300;
UPDATE o_brin_build_noPK SET v = -v WHERE v BETWEEN 301 AND 310;
DROP INDEX o_brin_build_noPK_ix1;
CREATE INDEX o_brin_build_noPK_ix2 ON o_brin_build_noPK
	USING brin (v) WITH (pages_per_range = 1);
SELECT one_per_range FROM brin_ranges_check('o_brin_build_noPK_ix2');
SELECT count(*) FROM o_brin_build_noPK o
	WHERE (SELECT count(*) FROM o_brin_build_noPK i WHERE i.v = o.v) <> 1;

-- Other bridged access methods built from the reordered rows
CREATE TABLE o_brin_build_gin (id int PRIMARY KEY, a int[]) USING orioledb;
ALTER TABLE o_brin_build_gin SET (index_bridging);
INSERT INTO o_brin_build_gin SELECT i, ARRAY[i] FROM generate_series(1, 3000) i;
CREATE INDEX o_brin_build_gin_ix1 ON o_brin_build_gin USING brin (id);
UPDATE o_brin_build_gin SET a = ARRAY[-id] WHERE id <= 300;
CREATE INDEX o_brin_build_gin_ix2 ON o_brin_build_gin USING gin (a);
SELECT count(*) FROM o_brin_build_gin o
	WHERE (SELECT count(*) FROM o_brin_build_gin i WHERE i.a @> o.a) <> 1;

-- Bridge ctids beyond the primary tree's leaf pages must still be scanned
CREATE TABLE o_brin_nblocks (id int PRIMARY KEY, v int) USING orioledb;
ALTER TABLE o_brin_nblocks SET (index_bridging);
INSERT INTO o_brin_nblocks SELECT i, i FROM generate_series(1, 2000) i;
CREATE INDEX o_brin_nblocks_ix ON o_brin_nblocks
	USING brin (v) WITH (pages_per_range = 1);
DO $$
BEGIN
	FOR k IN 1..20 LOOP
		UPDATE o_brin_nblocks SET v = v + 0 * k;
	END LOOP;
END $$;
UPDATE o_brin_nblocks SET v = v + 100000;
SELECT count(*) FROM o_brin_nblocks WHERE v > 100000;
SELECT brin_summarize_new_values('o_brin_nblocks_ix') > 0;
SELECT count(*) FROM o_brin_nblocks WHERE v > 100000;
REINDEX INDEX o_brin_nblocks_ix;
SELECT count(*) FROM o_brin_nblocks WHERE v > 100000;
SELECT count(*) FROM o_brin_nblocks o
	WHERE (SELECT count(*) FROM o_brin_nblocks i WHERE i.v = o.v) <> 1;

-- The planner costs the leaf pages a scan reads, not the bridge ctid span
VACUUM ANALYZE o_brin_nblocks;
RESET enable_seqscan;
CREATE FUNCTION seq_scan_cost(rel regclass) RETURNS float AS $$
DECLARE
	plan json;
BEGIN
	EXECUTE format('EXPLAIN (FORMAT JSON) SELECT * FROM %s', rel) INTO plan;
	RETURN (plan->0->'Plan'->>'Total Cost')::float;
END $$ LANGUAGE plpgsql;
SELECT relpages::bigint * current_setting('block_size')::int >
		   pg_relation_size(oid) AS span_beyond_leaves,
	   seq_scan_cost(oid) < pg_relation_size(oid) /
		   current_setting('block_size')::int +
		   reltuples * current_setting('cpu_tuple_cost')::float + 1
		   AS leaves_costed
	FROM pg_class WHERE oid = 'o_brin_nblocks'::regclass;
SET enable_seqscan = off;

-- Parallel build of the same kind of table
SET max_parallel_maintenance_workers = 2;
SET min_parallel_table_scan_size = 0;
CREATE TABLE o_brin_parallel (id int PRIMARY KEY, v int) USING orioledb
	WITH (parallel_workers = 2);
ALTER TABLE o_brin_parallel SET (index_bridging);
INSERT INTO o_brin_parallel SELECT i, i FROM generate_series(1, 15000) i;
CREATE INDEX o_brin_parallel_ix1 ON o_brin_parallel USING brin (v);
UPDATE o_brin_parallel SET v = v WHERE id <= 1500;
DROP INDEX o_brin_parallel_ix1;
CREATE INDEX o_brin_parallel_ix2 ON o_brin_parallel
	USING brin (v) WITH (pages_per_range = 1);
SELECT one_per_range FROM brin_ranges_check('o_brin_parallel_ix2');
SELECT count(*) FROM o_brin_parallel o
	WHERE (SELECT count(*) FROM o_brin_parallel i WHERE i.v = o.v) <> 1;
RESET min_parallel_table_scan_size;
RESET max_parallel_maintenance_workers;

RESET enable_bitmapscan;
RESET enable_indexscan;
RESET enable_seqscan;

DROP EXTENSION pageinspect;
DROP EXTENSION orioledb CASCADE;
DROP SCHEMA index_bridging_brin CASCADE;
RESET search_path;
