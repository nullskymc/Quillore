-- Regression test suite for api.sync_pull (v1 and v2)
-- Run against a fresh PostgreSQL 16 database:
--   psql -v ON_ERROR_STOP=1 -f src/server/sync/tests/test_sync_pull.sql

\set ON_ERROR_STOP on

-- Ensure required roles exist (mirrors init/00_roles.sh)
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'quillore_anon') THEN
        CREATE ROLE quillore_anon NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'quillore_api') THEN
        CREATE ROLE quillore_api NOLOGIN;
    END IF;
END
$$;

-- =============================================================================
-- Part 1: v1 schema (01_schema.sql)
-- =============================================================================
\ir ../init/01_schema.sql

DO $$
DECLARE
    v_res JSONB;
    v_cursor BIGINT;
    v_page INT;
    v_total_rows INT;
    v_all_seqs BIGINT[];
BEGIN
    -- 1.1 Empty database: sinceSeq=0 -> nextSeq=0, hasMore=false, all arrays empty
    v_res := api.sync_pull(0, 10);
    ASSERT (v_res->>'schemaVersion')::int = 1, 'v1 schemaVersion must be 1';
    ASSERT NOT (v_res ? 'userId'), 'v1 response must not include userId';
    ASSERT (v_res->>'sinceSeq')::bigint = 0, 'v1 empty sinceSeq mismatch';
    ASSERT (v_res->>'nextSeq')::bigint = 0, 'v1 empty nextSeq mismatch';
    ASSERT (v_res->>'hasMore')::boolean = FALSE, 'v1 empty hasMore must be false';
    ASSERT v_res->'changes'->'collections' = '[]'::jsonb, 'v1 empty collections must be []';
    ASSERT v_res->'changes'->'items'       = '[]'::jsonb, 'v1 empty items must be []';
    ASSERT v_res->'changes'->'attachments' = '[]'::jsonb, 'v1 empty attachments must be []';
    ASSERT v_res->'changes'->'notes'       = '[]'::jsonb, 'v1 empty notes must be []';
    ASSERT v_res->'changes'->'annotations' = '[]'::jsonb, 'v1 empty annotations must be []';

    -- 1.2 Empty page with non-zero sinceSeq preserves v_since
    v_res := api.sync_pull(42, 10);
    ASSERT (v_res->>'sinceSeq')::bigint = 42, 'v1 non-zero empty sinceSeq mismatch';
    ASSERT (v_res->>'nextSeq')::bigint = 42, 'v1 non-zero empty nextSeq must equal sinceSeq';
    ASSERT (v_res->>'hasMore')::boolean = FALSE, 'v1 non-zero empty hasMore must be false';

    -- Seed 10 interleaved rows across all 5 tables (seq 1..10)
    INSERT INTO quillore.collections (zotero_key, name, updated_at, updated_by, seq)
    VALUES ('C1', 'Col 1', 1001, 'dev1', 1),
           ('C2', 'Col 2', 1006, 'dev1', 6);

    INSERT INTO quillore.items (zotero_key, item_type, title, folder_rel_path, created_at, updated_at, updated_by, seq)
    VALUES ('I1', 'journalArticle', 'Item 1', 'p/1', 1002, 1002, 'dev1', 2),
           ('I2', 'journalArticle', 'Item 2', 'p/2', 1007, 1007, 'dev1', 7);

    INSERT INTO quillore.attachments (zotero_key, parent_item_key, filename, rel_path, updated_at, updated_by, seq)
    VALUES ('A1', 'I1', 'a1.pdf', 'p/1/a1.pdf', 1003, 'dev1', 3),
           ('A2', 'I2', 'a2.pdf', 'p/2/a2.pdf', 1008, 'dev1', 8);

    INSERT INTO quillore.notes (zotero_key, parent_item_key, title, markdown, updated_at, updated_by, seq)
    VALUES ('N1', 'I1', 'Note 1', 'md1', 1004, 'dev1', 4),
           ('N2', 'I2', 'Note 2', 'md2', 1009, 'dev1', 9);

    INSERT INTO quillore.annotations (zotero_key, attachment_key, parent_item_key, annotation_type, page_index, position_json, updated_at, updated_by, seq)
    VALUES ('AN1', 'A1', 'I1', 'highlight', 0, '{}'::jsonb, 1005, 'dev1', 5),
           ('AN2', 'A2', 'I2', 'highlight', 1, '{}'::jsonb, 1010, 'dev1', 10);

    -- 1.3 Exact-limit page (10 rows, limit=10): hasMore=false, nextSeq=10, ordered arrays
    v_res := api.sync_pull(0, 10);
    ASSERT (v_res->>'nextSeq')::bigint = 10, 'v1 exact-limit nextSeq must be 10';
    ASSERT (v_res->>'hasMore')::boolean = FALSE, 'v1 exact-limit hasMore must be false';
    ASSERT jsonb_array_length(v_res->'changes'->'collections') = 2, 'v1 exact-limit collections len';
    ASSERT jsonb_array_length(v_res->'changes'->'items')       = 2, 'v1 exact-limit items len';
    ASSERT jsonb_array_length(v_res->'changes'->'attachments') = 2, 'v1 exact-limit attachments len';
    ASSERT jsonb_array_length(v_res->'changes'->'notes')       = 2, 'v1 exact-limit notes len';
    ASSERT jsonb_array_length(v_res->'changes'->'annotations') = 2, 'v1 exact-limit annotations len';
    ASSERT v_res->'changes'->'collections'->0->>'zotero_key' = 'C1'
       AND v_res->'changes'->'collections'->1->>'zotero_key' = 'C2', 'v1 collections order mismatch';
    ASSERT v_res->'changes'->'items'->0->>'zotero_key' = 'I1'
       AND v_res->'changes'->'items'->1->>'zotero_key' = 'I2', 'v1 items order mismatch';
    ASSERT v_res->'changes'->'attachments'->0->>'zotero_key' = 'A1'
       AND v_res->'changes'->'attachments'->1->>'zotero_key' = 'A2', 'v1 attachments order mismatch';
    ASSERT v_res->'changes'->'notes'->0->>'zotero_key' = 'N1'
       AND v_res->'changes'->'notes'->1->>'zotero_key' = 'N2', 'v1 notes order mismatch';
    ASSERT v_res->'changes'->'annotations'->0->>'zotero_key' = 'AN1'
       AND v_res->'changes'->'annotations'->1->>'zotero_key' = 'AN2', 'v1 annotations order mismatch';

    -- 1.4 Overflow page (10 rows, limit=4): hasMore=true, nextSeq=4, 5th row excluded
    v_res := api.sync_pull(0, 4);
    ASSERT (v_res->>'nextSeq')::bigint = 4, 'v1 overflow nextSeq must be 4 (5th row excluded)';
    ASSERT (v_res->>'hasMore')::boolean = TRUE, 'v1 overflow hasMore must be true';
    ASSERT jsonb_array_length(v_res->'changes'->'collections') = 1, 'v1 overflow collections len';
    ASSERT jsonb_array_length(v_res->'changes'->'items')       = 1, 'v1 overflow items len';
    ASSERT jsonb_array_length(v_res->'changes'->'attachments') = 1, 'v1 overflow attachments len';
    ASSERT jsonb_array_length(v_res->'changes'->'notes')       = 1, 'v1 overflow notes len';
    ASSERT jsonb_array_length(v_res->'changes'->'annotations') = 0, 'v1 overflow annotations must exclude seq=5';

    -- 1.5 Multi-page pagination (limit=3 across 10 rows -> 4 pages: 3, 3, 3, 1)
    v_cursor := 0;
    v_page := 0;
    v_total_rows := 0;
    v_all_seqs := ARRAY[]::BIGINT[];
    LOOP
        v_page := v_page + 1;
        v_res := api.sync_pull(v_cursor, 3);
        v_total_rows := v_total_rows
            + jsonb_array_length(v_res->'changes'->'collections')
            + jsonb_array_length(v_res->'changes'->'items')
            + jsonb_array_length(v_res->'changes'->'attachments')
            + jsonb_array_length(v_res->'changes'->'notes')
            + jsonb_array_length(v_res->'changes'->'annotations');
        SELECT array_cat(v_all_seqs, COALESCE(array_agg(s ORDER BY s), ARRAY[]::BIGINT[]))
        INTO v_all_seqs
        FROM (
            SELECT (elem->>'seq')::bigint AS s
            FROM (
                SELECT jsonb_array_elements(v_res->'changes'->'collections') AS elem
                UNION ALL SELECT jsonb_array_elements(v_res->'changes'->'items')
                UNION ALL SELECT jsonb_array_elements(v_res->'changes'->'attachments')
                UNION ALL SELECT jsonb_array_elements(v_res->'changes'->'notes')
                UNION ALL SELECT jsonb_array_elements(v_res->'changes'->'annotations')
            ) u
        ) seqs;
        v_cursor := (v_res->>'nextSeq')::bigint;
        EXIT WHEN NOT (v_res->>'hasMore')::boolean;
    END LOOP;
    ASSERT v_page = 4, 'v1 pagination should take 4 pages';
    ASSERT v_total_rows = 10, 'v1 pagination total rows must be 10';
    ASSERT v_cursor = 10, 'v1 pagination final cursor must be 10';
    ASSERT v_all_seqs = ARRAY[1,2,3,4,5,6,7,8,9,10]::BIGINT[], 'v1 pagination seqs must be 1..10 without gaps or duplicates';

    -- 1.6 Empty page past latest seq
    v_res := api.sync_pull(10, 5);
    ASSERT (v_res->>'nextSeq')::bigint = 10, 'v1 past-end nextSeq must remain 10';
    ASSERT (v_res->>'hasMore')::boolean = FALSE, 'v1 past-end hasMore must be false';

    -- 1.7 Parameter clamping: NULL / 0 -> clamped to 1
    v_res := api.sync_pull(NULL, 0);
    ASSERT (v_res->>'sinceSeq')::bigint = 0, 'v1 null sinceSeq defaults to 0';
    ASSERT (v_res->>'nextSeq')::bigint = 1, 'v1 limit=0 clamps to 1';
    ASSERT (v_res->>'hasMore')::boolean = TRUE, 'v1 limit=0 clamped to 1 hasMore=true';

    RAISE NOTICE 'PASS: v1 api.sync_pull regression tests';
END
$$;

-- =============================================================================
-- Part 2: v2 multi-user schema (02_multiuser.sql)
-- =============================================================================
\ir ../init/02_multiuser.sql

DO $$
DECLARE
    v_res JSONB;
    v_cursor BIGINT;
    v_page INT;
    v_total_rows INT;
    v_elem JSONB;
BEGIN
    -- Existing v1 rows were backfilled to 'quillore-owner'.
    -- Add rows for 'user-2' to test strict per-user isolation and skewed single-table overflow.
    INSERT INTO quillore.collections (user_id, zotero_key, name, updated_at, updated_by, seq)
    VALUES ('user-2', 'U2_C1', 'U2 Col 1', 2001, 'dev2', 11),
           ('user-2', 'U2_C2', 'U2 Col 2', 2002, 'dev2', 12),
           ('user-2', 'U2_C3', 'U2 Col 3', 2003, 'dev2', 13),
           ('user-2', 'U2_C4', 'U2 Col 4', 2004, 'dev2', 14),
           ('user-2', 'U2_C5', 'U2 Col 5', 2005, 'dev2', 15);

    INSERT INTO quillore.items (user_id, zotero_key, item_type, title, folder_rel_path, created_at, updated_at, updated_by, seq)
    VALUES ('user-2', 'U2_I1', 'book', 'U2 Book', 'u2/1', 2006, 2006, 'dev2', 16);

    -- 2.1 Empty user (no rows for 'user-empty')
    PERFORM set_config('request.jwt.claims', '{"sub":"user-empty","role":"quillore_api"}', true);
    v_res := api.sync_pull(0, 10);
    ASSERT (v_res->>'schemaVersion')::int = 2, 'v2 schemaVersion must be 2';
    ASSERT v_res->>'userId' = 'user-empty', 'v2 userId mismatch';
    ASSERT (v_res->>'sinceSeq')::bigint = 0, 'v2 empty sinceSeq mismatch';
    ASSERT (v_res->>'nextSeq')::bigint = 0, 'v2 empty nextSeq must be 0';
    ASSERT (v_res->>'hasMore')::boolean = FALSE, 'v2 empty hasMore must be false';
    ASSERT v_res->'changes'->'collections' = '[]'::jsonb, 'v2 empty collections';
    ASSERT v_res->'changes'->'items'       = '[]'::jsonb, 'v2 empty items';
    ASSERT v_res->'changes'->'attachments' = '[]'::jsonb, 'v2 empty attachments';
    ASSERT v_res->'changes'->'notes'       = '[]'::jsonb, 'v2 empty notes';
    ASSERT v_res->'changes'->'annotations' = '[]'::jsonb, 'v2 empty annotations';

    -- 2.2 Backfilled user 'quillore-owner': exact limit (10 rows), isolation from 'user-2', user_id omitted
    PERFORM set_config('request.jwt.claims', '{"sub":"quillore-owner","role":"quillore_api"}', true);
    v_res := api.sync_pull(0, 10);
    ASSERT (v_res->>'schemaVersion')::int = 2, 'v2 owner schemaVersion must be 2';
    ASSERT v_res->>'userId' = 'quillore-owner', 'v2 owner userId mismatch';
    ASSERT (v_res->>'nextSeq')::bigint = 10, 'v2 owner exact-limit nextSeq must be 10';
    ASSERT (v_res->>'hasMore')::boolean = FALSE, 'v2 owner must not see user-2 rows';
    FOR v_elem IN
        SELECT jsonb_array_elements(v_res->'changes'->'collections')
        UNION ALL SELECT jsonb_array_elements(v_res->'changes'->'items')
        UNION ALL SELECT jsonb_array_elements(v_res->'changes'->'attachments')
        UNION ALL SELECT jsonb_array_elements(v_res->'changes'->'notes')
        UNION ALL SELECT jsonb_array_elements(v_res->'changes'->'annotations')
    LOOP
        ASSERT NOT (v_elem ? 'user_id'), 'v2 row_data must omit user_id';
    END LOOP;

    -- 2.3 Overflow page for 'quillore-owner' (limit=5 -> seq 1..5, hasMore=true, seq 6 excluded)
    v_res := api.sync_pull(0, 5);
    ASSERT (v_res->>'nextSeq')::bigint = 5, 'v2 overflow nextSeq must be 5';
    ASSERT (v_res->>'hasMore')::boolean = TRUE, 'v2 overflow hasMore must be true';
    ASSERT jsonb_array_length(v_res->'changes'->'collections') = 1, 'v2 overflow collections len';
    ASSERT jsonb_array_length(v_res->'changes'->'items')       = 1, 'v2 overflow items len';
    ASSERT jsonb_array_length(v_res->'changes'->'attachments') = 1, 'v2 overflow attachments len';
    ASSERT jsonb_array_length(v_res->'changes'->'notes')       = 1, 'v2 overflow notes len';
    ASSERT jsonb_array_length(v_res->'changes'->'annotations') = 1, 'v2 overflow annotations len';

    -- 2.4 Skewed single-table overflow for 'user-2' (5 collections + 1 item, limit=3 -> 2 pages)
    PERFORM set_config('request.jwt.claims', '{"sub":"user-2","role":"quillore_api"}', true);
    v_res := api.sync_pull(0, 3);
    ASSERT (v_res->>'nextSeq')::bigint = 13, 'v2 user-2 page 1 nextSeq must be 13';
    ASSERT (v_res->>'hasMore')::boolean = TRUE, 'v2 user-2 page 1 hasMore must be true';
    ASSERT jsonb_array_length(v_res->'changes'->'collections') = 3, 'v2 user-2 page 1 collections len';
    ASSERT jsonb_array_length(v_res->'changes'->'items') = 0, 'v2 user-2 page 1 items len';
    ASSERT v_res->'changes'->'collections'->0->>'zotero_key' = 'U2_C1'
       AND v_res->'changes'->'collections'->1->>'zotero_key' = 'U2_C2'
       AND v_res->'changes'->'collections'->2->>'zotero_key' = 'U2_C3', 'v2 user-2 page 1 order mismatch';

    -- Page 2 exact-limit (3 remaining rows: seq 14, 15, 16)
    v_res := api.sync_pull(13, 3);
    ASSERT (v_res->>'nextSeq')::bigint = 16, 'v2 user-2 page 2 nextSeq must be 16';
    ASSERT (v_res->>'hasMore')::boolean = FALSE, 'v2 user-2 page 2 hasMore must be false';
    ASSERT jsonb_array_length(v_res->'changes'->'collections') = 2, 'v2 user-2 page 2 collections len';
    ASSERT jsonb_array_length(v_res->'changes'->'items') = 1, 'v2 user-2 page 2 items len';
    ASSERT v_res->'changes'->'collections'->0->>'zotero_key' = 'U2_C4'
       AND v_res->'changes'->'collections'->1->>'zotero_key' = 'U2_C5', 'v2 user-2 page 2 collections order';
    ASSERT v_res->'changes'->'items'->0->>'zotero_key' = 'U2_I1', 'v2 user-2 page 2 items key';

    -- 2.5 Full pagination loop for 'user-2' with limit=2 (3 pages)
    v_cursor := 0;
    v_page := 0;
    v_total_rows := 0;
    LOOP
        v_page := v_page + 1;
        v_res := api.sync_pull(v_cursor, 2);
        v_total_rows := v_total_rows
            + jsonb_array_length(v_res->'changes'->'collections')
            + jsonb_array_length(v_res->'changes'->'items')
            + jsonb_array_length(v_res->'changes'->'attachments')
            + jsonb_array_length(v_res->'changes'->'notes')
            + jsonb_array_length(v_res->'changes'->'annotations');
        v_cursor := (v_res->>'nextSeq')::bigint;
        EXIT WHEN NOT (v_res->>'hasMore')::boolean;
    END LOOP;
    ASSERT v_page = 3, 'v2 user-2 pagination with limit=2 should take 3 pages';
    ASSERT v_total_rows = 6, 'v2 user-2 pagination total rows must be 6';
    ASSERT v_cursor = 16, 'v2 user-2 pagination final cursor must be 16';

    RAISE NOTICE 'PASS: v2 api.sync_pull regression tests';
END
$$;
