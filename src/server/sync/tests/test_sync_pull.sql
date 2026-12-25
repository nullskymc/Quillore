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

    -- 1.8 Covering indexes & wide TOASTable payloads across all 5 tables
    ASSERT (
        SELECT COUNT(*) = 5
        FROM pg_indexes
        WHERE schemaname = 'quillore'
          AND indexname IN (
              'idx_collections_seq', 'idx_items_seq', 'idx_attachments_seq',
              'idx_notes_seq', 'idx_annotations_seq'
          )
          AND indexdef ILIKE '%INCLUDE (zotero_key)%'
    ), 'v1 sequence indexes must include zotero_key';

    INSERT INTO quillore.collections (zotero_key, name, updated_at, updated_by, seq)
    VALUES ('C_TOAST', 'Toast Collection ' || repeat('x', 500), 1101, 'dev1', 11);

    INSERT INTO quillore.items (
        zotero_key, item_type, title, creators_json, abstract, folder_rel_path,
        extra, raw_zotero_json, collection_keys, tags, created_at, updated_at, updated_by, seq
    )
    VALUES (
        'I_TOAST', 'journalArticle', 'Toast Item',
        '[{"creatorType":"author","lastName":"Toast"}]'::jsonb,
        (SELECT string_agg(md5(('v1-abs-' || k)::text), ' ') FROM generate_series(1, 120) AS k),
        'p/toast',
        (SELECT string_agg(md5(('v1-ext-' || k)::text), E'\n') FROM generate_series(1, 60) AS k),
        jsonb_build_object('key', 'I_TOAST', 'blob', (SELECT string_agg(md5(('v1-raw-' || k)::text), ' ') FROM generate_series(1, 120) AS k)),
        '["C_TOAST"]'::jsonb, '["toast","v1"]'::jsonb, 1102, 1102, 'dev1', 12
    );

    INSERT INTO quillore.attachments (
        zotero_key, parent_item_key, filename, rel_path, title, url, linked_path,
        updated_at, updated_by, seq
    )
    VALUES (
        'A_TOAST', 'I_TOAST', 'toast.pdf', 'p/toast/toast.pdf',
        'Toast Attachment ' || repeat('a', 500),
        'https://example.org/' || repeat('u', 400),
        '/vault/' || repeat('p', 400),
        1103, 'dev1', 13
    );

    INSERT INTO quillore.notes (
        zotero_key, parent_item_key, title, markdown, html_raw, updated_at, updated_by, seq
    )
    VALUES (
        'N_TOAST', 'I_TOAST', 'Toast Note',
        (SELECT string_agg('# ' || md5(('v1-md-' || k)::text), E'\n') FROM generate_series(1, 120) AS k),
        (SELECT string_agg('<p>' || md5(('v1-html-' || k)::text) || '</p>', '') FROM generate_series(1, 120) AS k),
        1104, 'dev1', 14
    );

    INSERT INTO quillore.annotations (
        zotero_key, attachment_key, parent_item_key, annotation_type, page_index,
        text, comment, position_json, updated_at, updated_by, seq
    )
    VALUES (
        'AN_TOAST', 'A_TOAST', 'I_TOAST', 'highlight', 3,
        (SELECT string_agg(md5(('v1-txt-' || k)::text), ' ') FROM generate_series(1, 100) AS k),
        (SELECT string_agg(md5(('v1-cmt-' || k)::text), ' ') FROM generate_series(1, 60) AS k),
        jsonb_build_object('pageIndex', 3, 'payload', (SELECT string_agg(md5(('v1-pos-' || k)::text), '-') FROM generate_series(1, 100) AS k)),
        1105, 'dev1', 15
    );

    -- Page 1 of TOASTed rows (limit=3 -> seq 11, 12, 13; seq 14 lookahead excluded)
    v_res := api.sync_pull(10, 3);
    ASSERT (v_res->>'nextSeq')::bigint = 13, 'v1 toast page 1 nextSeq must be 13';
    ASSERT (v_res->>'hasMore')::boolean = TRUE, 'v1 toast page 1 hasMore must be true';
    ASSERT v_res->'changes'->'collections'->0 = (SELECT to_jsonb(c) FROM quillore.collections c WHERE c.zotero_key = 'C_TOAST'),
        'v1 toast collection exact row parity mismatch';
    ASSERT v_res->'changes'->'items'->0 = (SELECT to_jsonb(i) FROM quillore.items i WHERE i.zotero_key = 'I_TOAST'),
        'v1 toast item exact row parity mismatch';
    ASSERT v_res->'changes'->'attachments'->0 = (SELECT to_jsonb(a) FROM quillore.attachments a WHERE a.zotero_key = 'A_TOAST'),
        'v1 toast attachment exact row parity mismatch';
    ASSERT v_res->'changes'->'notes' = '[]'::jsonb, 'v1 toast page 1 must exclude lookahead note';
    ASSERT v_res->'changes'->'annotations' = '[]'::jsonb, 'v1 toast page 1 must exclude annotation';

    -- Page 2 of TOASTed rows (limit=3 -> seq 14, 15)
    v_res := api.sync_pull(13, 3);
    ASSERT (v_res->>'nextSeq')::bigint = 15, 'v1 toast page 2 nextSeq must be 15';
    ASSERT (v_res->>'hasMore')::boolean = FALSE, 'v1 toast page 2 hasMore must be false';
    ASSERT v_res->'changes'->'notes'->0 = (SELECT to_jsonb(n) FROM quillore.notes n WHERE n.zotero_key = 'N_TOAST'),
        'v1 toast note exact row parity mismatch';
    ASSERT v_res->'changes'->'annotations'->0 = (SELECT to_jsonb(an) FROM quillore.annotations an WHERE an.zotero_key = 'AN_TOAST'),
        'v1 toast annotation exact row parity mismatch';

    -- Clean up temporary v1 TOAST rows so Part 2 backfill sees the original 10 rows (seq 1..10)
    DELETE FROM quillore.collections WHERE seq > 10;
    DELETE FROM quillore.items       WHERE seq > 10;
    DELETE FROM quillore.attachments WHERE seq > 10;
    DELETE FROM quillore.notes       WHERE seq > 10;
    DELETE FROM quillore.annotations WHERE seq > 10;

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

    -- 2.6 Covering indexes & wide TOASTable payloads across all 5 tables for 'user-toast'
    ASSERT (
        SELECT COUNT(*) = 5
        FROM pg_indexes
        WHERE schemaname = 'quillore'
          AND indexname IN (
              'idx_collections_user_seq', 'idx_items_user_seq', 'idx_attachments_user_seq',
              'idx_notes_user_seq', 'idx_annotations_user_seq'
          )
          AND indexdef ILIKE '%INCLUDE (zotero_key)%'
    ), 'v2 (user_id, seq) indexes must include zotero_key';

    -- Seed 10 wide TOASTable rows (2 per table, interleaved seq 101..110) for 'user-toast'
    INSERT INTO quillore.collections (user_id, zotero_key, name, updated_at, updated_by, seq)
    VALUES
        ('user-toast', 'TC1', 'Toast Col 1 ' || repeat('c', 500), 3101, 'dev3', 101),
        ('user-toast', 'TC2', 'Toast Col 2 ' || repeat('d', 500), 3106, 'dev3', 106);

    INSERT INTO quillore.items (
        user_id, zotero_key, item_type, title, creators_json, abstract, folder_rel_path,
        extra, raw_zotero_json, collection_keys, tags, created_at, updated_at, updated_by, seq
    )
    VALUES
        ('user-toast', 'TI1', 'journalArticle', 'Toast Item 1',
         '[{"creatorType":"author","lastName":"One"}]'::jsonb,
         (SELECT string_agg(md5(('ti1-abs-' || k)::text), ' ') FROM generate_series(1, 120) AS k),
         'u3/1',
         (SELECT string_agg(md5(('ti1-ext-' || k)::text), E'\n') FROM generate_series(1, 60) AS k),
         jsonb_build_object('key', 'TI1', 'blob', (SELECT string_agg(md5(('ti1-raw-' || k)::text), ' ') FROM generate_series(1, 120) AS k)),
         '["TC1"]'::jsonb, '["toast","p1"]'::jsonb, 3102, 3102, 'dev3', 102),
        ('user-toast', 'TI2', 'journalArticle', 'Toast Item 2',
         '[{"creatorType":"author","lastName":"Two"}]'::jsonb,
         (SELECT string_agg(md5(('ti2-abs-' || k)::text), ' ') FROM generate_series(1, 120) AS k),
         'u3/2',
         (SELECT string_agg(md5(('ti2-ext-' || k)::text), E'\n') FROM generate_series(1, 60) AS k),
         jsonb_build_object('key', 'TI2', 'blob', (SELECT string_agg(md5(('ti2-raw-' || k)::text), ' ') FROM generate_series(1, 120) AS k)),
         '["TC2"]'::jsonb, '["toast","p2"]'::jsonb, 3107, 3107, 'dev3', 107);

    INSERT INTO quillore.attachments (
        user_id, zotero_key, parent_item_key, filename, rel_path, title, url, linked_path,
        updated_at, updated_by, seq
    )
    VALUES
        ('user-toast', 'TA1', 'TI1', 'ta1.pdf', 'u3/1/ta1.pdf', 'Toast Att 1 ' || repeat('a', 500),
         'https://example.org/1/' || repeat('u', 400), '/vault/1/' || repeat('p', 400), 3103, 'dev3', 103),
        ('user-toast', 'TA2', 'TI2', 'ta2.pdf', 'u3/2/ta2.pdf', 'Toast Att 2 ' || repeat('b', 500),
         'https://example.org/2/' || repeat('v', 400), '/vault/2/' || repeat('q', 400), 3108, 'dev3', 108);

    INSERT INTO quillore.notes (
        user_id, zotero_key, parent_item_key, title, markdown, html_raw, updated_at, updated_by, seq
    )
    VALUES
        ('user-toast', 'TN1', 'TI1', 'Toast Note 1',
         (SELECT string_agg('# ' || md5(('tn1-md-' || k)::text), E'\n') FROM generate_series(1, 120) AS k),
         (SELECT string_agg('<p>' || md5(('tn1-html-' || k)::text) || '</p>', '') FROM generate_series(1, 120) AS k),
         3104, 'dev3', 104),
        ('user-toast', 'TN2', 'TI2', 'Toast Note 2',
         (SELECT string_agg('# ' || md5(('tn2-md-' || k)::text), E'\n') FROM generate_series(1, 120) AS k),
         (SELECT string_agg('<p>' || md5(('tn2-html-' || k)::text) || '</p>', '') FROM generate_series(1, 120) AS k),
         3109, 'dev3', 109);

    INSERT INTO quillore.annotations (
        user_id, zotero_key, attachment_key, parent_item_key, annotation_type, page_index,
        text, comment, position_json, updated_at, updated_by, seq
    )
    VALUES
        ('user-toast', 'TAN1', 'TA1', 'TI1', 'highlight', 1,
         (SELECT string_agg(md5(('tan1-txt-' || k)::text), ' ') FROM generate_series(1, 100) AS k),
         (SELECT string_agg(md5(('tan1-cmt-' || k)::text), ' ') FROM generate_series(1, 60) AS k),
         jsonb_build_object('pageIndex', 1, 'payload', (SELECT string_agg(md5(('tan1-pos-' || k)::text), '-') FROM generate_series(1, 100) AS k)),
         3105, 'dev3', 105),
        ('user-toast', 'TAN2', 'TA2', 'TI2', 'highlight', 2,
         (SELECT string_agg(md5(('tan2-txt-' || k)::text), ' ') FROM generate_series(1, 100) AS k),
         (SELECT string_agg(md5(('tan2-cmt-' || k)::text), ' ') FROM generate_series(1, 60) AS k),
         jsonb_build_object('pageIndex', 2, 'payload', (SELECT string_agg(md5(('tan2-pos-' || k)::text), '-') FROM generate_series(1, 100) AS k)),
         3110, 'dev3', 110);

    PERFORM set_config('request.jwt.claims', '{"sub":"user-toast","role":"quillore_api"}', true);

    -- Page 1 (limit=4 -> seq 101..104: TC1, TI1, TA1, TN1; TAN1 lookahead excluded)
    v_res := api.sync_pull(0, 4);
    ASSERT (v_res->>'nextSeq')::bigint = 104, 'v2 toast page 1 nextSeq must be 104';
    ASSERT (v_res->>'hasMore')::boolean = TRUE, 'v2 toast page 1 hasMore must be true';
    ASSERT v_res->'changes'->'collections'->0 = (SELECT to_jsonb(c) - 'user_id' FROM quillore.collections c WHERE c.user_id = 'user-toast' AND c.zotero_key = 'TC1'),
        'v2 toast TC1 exact parity mismatch';
    ASSERT v_res->'changes'->'items'->0 = (SELECT to_jsonb(i) - 'user_id' FROM quillore.items i WHERE i.user_id = 'user-toast' AND i.zotero_key = 'TI1'),
        'v2 toast TI1 exact parity mismatch';
    ASSERT v_res->'changes'->'attachments'->0 = (SELECT to_jsonb(a) - 'user_id' FROM quillore.attachments a WHERE a.user_id = 'user-toast' AND a.zotero_key = 'TA1'),
        'v2 toast TA1 exact parity mismatch';
    ASSERT v_res->'changes'->'notes'->0 = (SELECT to_jsonb(n) - 'user_id' FROM quillore.notes n WHERE n.user_id = 'user-toast' AND n.zotero_key = 'TN1'),
        'v2 toast TN1 exact parity mismatch';
    ASSERT v_res->'changes'->'annotations' = '[]'::jsonb, 'v2 toast page 1 must exclude TAN1';
    FOR v_elem IN
        SELECT jsonb_array_elements(v_res->'changes'->'collections')
        UNION ALL SELECT jsonb_array_elements(v_res->'changes'->'items')
        UNION ALL SELECT jsonb_array_elements(v_res->'changes'->'attachments')
        UNION ALL SELECT jsonb_array_elements(v_res->'changes'->'notes')
        UNION ALL SELECT jsonb_array_elements(v_res->'changes'->'annotations')
    LOOP
        ASSERT NOT (v_elem ? 'user_id'), 'v2 toast page 1 must omit user_id';
    END LOOP;

    -- Page 2 (limit=4 -> seq 105..108: TAN1, TC2, TI2, TA2)
    v_res := api.sync_pull(104, 4);
    ASSERT (v_res->>'nextSeq')::bigint = 108, 'v2 toast page 2 nextSeq must be 108';
    ASSERT (v_res->>'hasMore')::boolean = TRUE, 'v2 toast page 2 hasMore must be true';
    ASSERT v_res->'changes'->'annotations'->0 = (SELECT to_jsonb(an) - 'user_id' FROM quillore.annotations an WHERE an.user_id = 'user-toast' AND an.zotero_key = 'TAN1'),
        'v2 toast TAN1 exact parity mismatch';
    ASSERT v_res->'changes'->'collections'->0 = (SELECT to_jsonb(c) - 'user_id' FROM quillore.collections c WHERE c.user_id = 'user-toast' AND c.zotero_key = 'TC2'),
        'v2 toast TC2 exact parity mismatch';
    ASSERT v_res->'changes'->'items'->0 = (SELECT to_jsonb(i) - 'user_id' FROM quillore.items i WHERE i.user_id = 'user-toast' AND i.zotero_key = 'TI2'),
        'v2 toast TI2 exact parity mismatch';
    ASSERT v_res->'changes'->'attachments'->0 = (SELECT to_jsonb(a) - 'user_id' FROM quillore.attachments a WHERE a.user_id = 'user-toast' AND a.zotero_key = 'TA2'),
        'v2 toast TA2 exact parity mismatch';
    ASSERT v_res->'changes'->'notes' = '[]'::jsonb, 'v2 toast page 2 must exclude TN2';
    FOR v_elem IN
        SELECT jsonb_array_elements(v_res->'changes'->'collections')
        UNION ALL SELECT jsonb_array_elements(v_res->'changes'->'items')
        UNION ALL SELECT jsonb_array_elements(v_res->'changes'->'attachments')
        UNION ALL SELECT jsonb_array_elements(v_res->'changes'->'notes')
        UNION ALL SELECT jsonb_array_elements(v_res->'changes'->'annotations')
    LOOP
        ASSERT NOT (v_elem ? 'user_id'), 'v2 toast page 2 must omit user_id';
    END LOOP;

    -- Page 3 (limit=4 -> seq 109..110: TN2, TAN2)
    v_res := api.sync_pull(108, 4);
    ASSERT (v_res->>'nextSeq')::bigint = 110, 'v2 toast page 3 nextSeq must be 110';
    ASSERT (v_res->>'hasMore')::boolean = FALSE, 'v2 toast page 3 hasMore must be false';
    ASSERT v_res->'changes'->'notes'->0 = (SELECT to_jsonb(n) - 'user_id' FROM quillore.notes n WHERE n.user_id = 'user-toast' AND n.zotero_key = 'TN2'),
        'v2 toast TN2 exact parity mismatch';
    ASSERT v_res->'changes'->'annotations'->0 = (SELECT to_jsonb(an) - 'user_id' FROM quillore.annotations an WHERE an.user_id = 'user-toast' AND an.zotero_key = 'TAN2'),
        'v2 toast TAN2 exact parity mismatch';
    ASSERT v_res->'changes'->'collections' = '[]'::jsonb
       AND v_res->'changes'->'items'       = '[]'::jsonb
       AND v_res->'changes'->'attachments' = '[]'::jsonb, 'v2 toast page 3 unexpected entities';
    FOR v_elem IN
        SELECT jsonb_array_elements(v_res->'changes'->'notes')
        UNION ALL SELECT jsonb_array_elements(v_res->'changes'->'annotations')
    LOOP
        ASSERT NOT (v_elem ? 'user_id'), 'v2 toast page 3 must omit user_id';
    END LOOP;

    -- Full single-page pull of all 10 TOASTed rows verifies intra-entity ordering (seq ASC)
    v_res := api.sync_pull(0, 10);
    ASSERT (v_res->>'nextSeq')::bigint = 110 AND (v_res->>'hasMore')::boolean = FALSE, 'v2 toast full pull cursor';
    ASSERT v_res->'changes'->'collections'->0->>'zotero_key' = 'TC1'
       AND v_res->'changes'->'collections'->1->>'zotero_key' = 'TC2', 'v2 toast collections order';
    ASSERT v_res->'changes'->'items'->0->>'zotero_key' = 'TI1'
       AND v_res->'changes'->'items'->1->>'zotero_key' = 'TI2', 'v2 toast items order';
    ASSERT v_res->'changes'->'attachments'->0->>'zotero_key' = 'TA1'
       AND v_res->'changes'->'attachments'->1->>'zotero_key' = 'TA2', 'v2 toast attachments order';
    ASSERT v_res->'changes'->'notes'->0->>'zotero_key' = 'TN1'
       AND v_res->'changes'->'notes'->1->>'zotero_key' = 'TN2', 'v2 toast notes order';
    ASSERT v_res->'changes'->'annotations'->0->>'zotero_key' = 'TAN1'
       AND v_res->'changes'->'annotations'->1->>'zotero_key' = 'TAN2', 'v2 toast annotations order';

    RAISE NOTICE 'PASS: v2 api.sync_pull regression tests';
END
$$;
