-- Regression test suite and benchmark for api.sync_push (v1 and v2)
-- Run against a fresh PostgreSQL 16 database:
--   psql -v ON_ERROR_STOP=1 -f src/server/sync/tests/test_sync_push.sql

\set ON_ERROR_STOP on
SET work_mem = '4MB';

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
    v_muts JSONB;
    v_seq_col BIGINT;
    v_seq_item BIGINT;
    v_seq_att BIGINT;
    v_seq_note BIGINT;
    v_seq_ann BIGINT;
    v_err BOOLEAN;
    v_large_text TEXT := repeat('Lorem ipsum dolor sit amet, consectetur adipiscing elit. ', 400);
    v_t0 TIMESTAMPTZ;
    v_ms_200_ins NUMERIC;
    v_ms_2000_ins NUMERIC;
    v_ms_2000_upd NUMERIC;
BEGIN
    -- 1.1 Validation errors (ERRCODE = '22023')
    v_err := FALSE;
    BEGIN
        PERFORM api.sync_push('dev1', NULL);
    EXCEPTION WHEN SQLSTATE '22023' THEN
        v_err := TRUE;
    END;
    ASSERT v_err, 'v1 NULL p_mutations must raise 22023';

    v_err := FALSE;
    BEGIN
        PERFORM api.sync_push('dev1', '{}'::jsonb);
    EXCEPTION WHEN SQLSTATE '22023' THEN
        v_err := TRUE;
    END;
    ASSERT v_err, 'v1 non-array p_mutations must raise 22023';

    v_err := FALSE;
    BEGIN
        PERFORM api.sync_push('dev1', '[{"entity":"collections","key":""}]'::jsonb);
    EXCEPTION WHEN SQLSTATE '22023' THEN
        v_err := TRUE;
    END;
    ASSERT v_err, 'v1 empty key must raise 22023';

    v_err := FALSE;
    BEGIN
        PERFORM api.sync_push('dev1', '[{"entity":"bogus","key":"K1"}]'::jsonb);
    EXCEPTION WHEN SQLSTATE '22023' THEN
        v_err := TRUE;
    END;
    ASSERT v_err, 'v1 unknown entity must raise 22023';

    v_err := FALSE;
    BEGIN
        SELECT jsonb_agg(jsonb_build_object(
            'entity', 'collections', 'key', 'V1_OVER_' || g, 'baseSeq', 0, 'updatedAt', 100 + g,
            'payload', jsonb_build_object('name', 'C' || g)
        )) INTO v_muts FROM generate_series(1, 2001) g;
        PERFORM api.sync_push('dev1', v_muts);
    EXCEPTION WHEN SQLSTATE '22023' THEN
        v_err := TRUE;
    END;
    ASSERT v_err, 'v1 >2000 mutations must raise 22023';

    v_err := FALSE;
    BEGIN
        SELECT jsonb_agg(jsonb_build_object(
            'entity', 'collections', 'key', 'V1_WAVE_OVER', 'baseSeq', 0, 'updatedAt', 100 + g,
            'payload', jsonb_build_object('name', 'W' || g)
        )) INTO v_muts FROM generate_series(1, 33) g;
        PERFORM api.sync_push('dev1', v_muts);
    EXCEPTION WHEN SQLSTATE '22023' THEN
        v_err := TRUE;
    END;
    ASSERT v_err, 'v1 >32 duplicate-key waves must raise 22023';

    -- 1.2 Empty batch
    v_res := api.sync_push('dev1', '[]'::jsonb);
    ASSERT (v_res->>'schemaVersion')::int = 1, 'v1 schemaVersion must be 1';
    ASSERT NOT (v_res ? 'userId'), 'v1 response must not include userId';
    ASSERT (v_res->>'serverSeq')::bigint = 0, 'v1 empty serverSeq must be 0';
    ASSERT v_res->'applied' = '[]'::jsonb, 'v1 empty applied must be []';
    ASSERT v_res->'conflicts' = '[]'::jsonb, 'v1 empty conflicts must be []';

    -- 1.3 Full upsert across all 5 entities (with large TOASTable columns)
    v_muts := jsonb_build_array(
        jsonb_build_object(
            'entity', 'collections', 'key', 'C1', 'baseSeq', 0, 'updatedAt', 1000,
            'payload', jsonb_build_object('parent_key', NULL, 'name', 'ML Papers')
        ),
        jsonb_build_object(
            'entity', 'items', 'key', 'I1', 'baseSeq', 0, 'updatedAt', 1001,
            'payload', jsonb_build_object(
                'item_type', 'conferencePaper',
                'title', 'Attention Is All You Need',
                'creators_json', jsonb_build_array(jsonb_build_object('firstName', 'Ashish', 'lastName', 'Vaswani')),
                'abstract', v_large_text,
                'folder_rel_path', 'library/vaswani2017',
                'raw_zotero_json', jsonb_build_object('raw', v_large_text),
                'starred', true,
                'collection_keys', jsonb_build_array('C1'),
                'tags', jsonb_build_array('transformers'),
                'created_at', 900
            )
        ),
        jsonb_build_object(
            'entity', 'attachments', 'key', 'A1', 'baseSeq', 0, 'updatedAt', 1002,
            'payload', jsonb_build_object(
                'parent_item_key', 'I1', 'filename', 'paper.pdf', 'rel_path', 'library/vaswani2017/paper.pdf',
                'last_read_page', 5
            )
        ),
        jsonb_build_object(
            'entity', 'notes', 'key', 'N1', 'baseSeq', 0, 'updatedAt', 1003,
            'payload', jsonb_build_object(
                'parent_item_key', 'I1', 'title', 'Note 1', 'markdown', v_large_text, 'html_raw', '<p>' || v_large_text || '</p>'
            )
        ),
        jsonb_build_object(
            'entity', 'annotations', 'key', 'AN1', 'baseSeq', 0, 'updatedAt', 1004,
            'payload', jsonb_build_object(
                'attachment_key', 'A1', 'parent_item_key', 'I1', 'annotation_type', 'underline',
                'color', '#00ff00', 'page_index', 2, 'text', 'quote', 'comment', 'note',
                'position_json', jsonb_build_object('pageIndex', 2, 'rects', jsonb_build_array(jsonb_build_array(1,2,3,4)))
            )
        )
    );
    v_res := api.sync_push('dev1', v_muts);
    ASSERT jsonb_array_length(v_res->'applied') = 5, 'v1 initial push applied len must be 5';
    ASSERT v_res->'conflicts' = '[]'::jsonb, 'v1 initial push conflicts must be []';
    ASSERT v_res->'applied'->0->>'entity' = 'collections' AND v_res->'applied'->0->>'key' = 'C1', 'v1 applied[0] order';
    ASSERT v_res->'applied'->1->>'entity' = 'items'       AND v_res->'applied'->1->>'key' = 'I1', 'v1 applied[1] order';
    ASSERT v_res->'applied'->2->>'entity' = 'attachments' AND v_res->'applied'->2->>'key' = 'A1', 'v1 applied[2] order';
    ASSERT v_res->'applied'->3->>'entity' = 'notes'       AND v_res->'applied'->3->>'key' = 'N1', 'v1 applied[3] order';
    ASSERT v_res->'applied'->4->>'entity' = 'annotations' AND v_res->'applied'->4->>'key' = 'AN1', 'v1 applied[4] order';

    v_seq_col  := (v_res->'applied'->0->>'seq')::bigint;
    v_seq_item := (v_res->'applied'->1->>'seq')::bigint;
    v_seq_att  := (v_res->'applied'->2->>'seq')::bigint;
    v_seq_note := (v_res->'applied'->3->>'seq')::bigint;
    v_seq_ann  := (v_res->'applied'->4->>'seq')::bigint;
    ASSERT v_seq_col < v_seq_item AND v_seq_item < v_seq_att AND v_seq_att < v_seq_note AND v_seq_note < v_seq_ann,
        'v1 seqs must be strictly increasing';
    ASSERT (v_res->>'serverSeq')::bigint = v_seq_ann, 'v1 serverSeq must match last seq';

    -- 1.4 Partial-payload upserts preserve fallback columns across all 5 entities
    v_muts := jsonb_build_array(
        jsonb_build_object('entity', 'collections', 'key', 'C1', 'baseSeq', v_seq_col,  'updatedAt', 2000, 'payload', jsonb_build_object('parent_key', 'P0')),
        jsonb_build_object('entity', 'items',       'key', 'I1', 'baseSeq', v_seq_item, 'updatedAt', 2001, 'payload', jsonb_build_object('year', 2017)),
        jsonb_build_object('entity', 'attachments', 'key', 'A1', 'baseSeq', v_seq_att,  'updatedAt', 2002, 'payload', jsonb_build_object('last_read_page', 9)),
        jsonb_build_object('entity', 'notes',       'key', 'N1', 'baseSeq', v_seq_note, 'updatedAt', 2003, 'payload', jsonb_build_object('title', 'Note 1 Edited', 'markdown', 'short')),
        jsonb_build_object('entity', 'annotations', 'key', 'AN1','baseSeq', v_seq_ann,  'updatedAt', 2004, 'payload', jsonb_build_object('comment', 'edited'))
    );
    v_res := api.sync_push('dev1', v_muts);
    ASSERT jsonb_array_length(v_res->'applied') = 5, 'v1 partial upsert applied len must be 5';
    ASSERT v_res->'conflicts' = '[]'::jsonb, 'v1 partial upsert conflicts must be []';
    ASSERT (SELECT name FROM quillore.collections WHERE zotero_key = 'C1') = 'ML Papers', 'v1 collection fallback name preserved';
    ASSERT (SELECT item_type FROM quillore.items WHERE zotero_key = 'I1') = 'conferencePaper', 'v1 item fallback item_type preserved';
    ASSERT (SELECT title FROM quillore.items WHERE zotero_key = 'I1') = 'Attention Is All You Need', 'v1 item fallback title preserved';
    ASSERT (SELECT folder_rel_path FROM quillore.items WHERE zotero_key = 'I1') = 'library/vaswani2017', 'v1 item fallback folder_rel_path preserved';
    ASSERT (SELECT parent_item_key FROM quillore.attachments WHERE zotero_key = 'A1') = 'I1', 'v1 attachment fallback parent_item_key preserved';
    ASSERT (SELECT filename FROM quillore.attachments WHERE zotero_key = 'A1') = 'paper.pdf', 'v1 attachment fallback filename preserved';
    ASSERT (SELECT rel_path FROM quillore.attachments WHERE zotero_key = 'A1') = 'library/vaswani2017/paper.pdf', 'v1 attachment fallback rel_path preserved';
    ASSERT (SELECT parent_item_key FROM quillore.notes WHERE zotero_key = 'N1') = 'I1', 'v1 note fallback parent_item_key preserved';
    ASSERT (SELECT attachment_key FROM quillore.annotations WHERE zotero_key = 'AN1') = 'A1', 'v1 annotation fallback attachment_key preserved';
    ASSERT (SELECT parent_item_key FROM quillore.annotations WHERE zotero_key = 'AN1') = 'I1', 'v1 annotation fallback parent_item_key preserved';
    ASSERT (SELECT annotation_type FROM quillore.annotations WHERE zotero_key = 'AN1') = 'underline', 'v1 annotation fallback annotation_type preserved';

    -- 1.5 Stale-update conflicts across all 5 entities return exact serverRow and skip modification
    v_muts := jsonb_build_array(
        jsonb_build_object('entity', 'collections', 'key', 'C1',  'baseSeq', 0, 'updatedAt', 1500, 'payload', jsonb_build_object('name', 'Stale')),
        jsonb_build_object('entity', 'items',       'key', 'I1',  'baseSeq', 0, 'updatedAt', 1500, 'payload', jsonb_build_object('title', 'Stale')),
        jsonb_build_object('entity', 'attachments', 'key', 'A1',  'baseSeq', 0, 'updatedAt', 1500, 'payload', jsonb_build_object('filename', 'stale.pdf')),
        jsonb_build_object('entity', 'notes',       'key', 'N1',  'baseSeq', 0, 'updatedAt', 1500, 'payload', jsonb_build_object('title', 'Stale')),
        jsonb_build_object('entity', 'annotations', 'key', 'AN1', 'baseSeq', 0, 'updatedAt', 1500, 'payload', jsonb_build_object('comment', 'stale'))
    );
    v_res := api.sync_push('dev2', v_muts);
    ASSERT v_res->'applied' = '[]'::jsonb, 'v1 stale conflicts must have empty applied';
    ASSERT jsonb_array_length(v_res->'conflicts') = 5, 'v1 stale conflicts len must be 5';
    ASSERT v_res->'conflicts'->0->>'reason' = 'stale_update' AND v_res->'conflicts'->0->'serverRow'->>'name' = 'ML Papers', 'v1 col conflict serverRow';
    ASSERT v_res->'conflicts'->1->>'reason' = 'stale_update' AND v_res->'conflicts'->1->'serverRow'->>'title' = 'Attention Is All You Need', 'v1 item conflict serverRow';
    ASSERT v_res->'conflicts'->2->>'reason' = 'stale_update' AND v_res->'conflicts'->2->'serverRow'->>'filename' = 'paper.pdf', 'v1 att conflict serverRow';
    ASSERT v_res->'conflicts'->3->>'reason' = 'stale_update' AND v_res->'conflicts'->3->'serverRow'->>'title' = 'Note 1 Edited', 'v1 note conflict serverRow';
    ASSERT v_res->'conflicts'->4->>'reason' = 'stale_update' AND v_res->'conflicts'->4->'serverRow'->>'comment' = 'edited', 'v1 ann conflict serverRow';

    -- 1.6 Empty-payload tombstone deletes preserve existing columns
    v_muts := jsonb_build_array(
        jsonb_build_object('entity', 'collections', 'key', 'C1',  'baseSeq', 0, 'updatedAt', 3000, 'deletedAt', 3000, 'payload', '{}'::jsonb),
        jsonb_build_object('entity', 'items',       'key', 'I1',  'baseSeq', 0, 'updatedAt', 3001, 'deletedAt', 3001, 'payload', '{}'::jsonb),
        jsonb_build_object('entity', 'attachments', 'key', 'A1',  'baseSeq', 0, 'updatedAt', 3002, 'deletedAt', 3002, 'payload', '{}'::jsonb),
        jsonb_build_object('entity', 'notes',       'key', 'N1',  'baseSeq', 0, 'updatedAt', 3003, 'deletedAt', 3003, 'payload', '{}'::jsonb),
        jsonb_build_object('entity', 'annotations', 'key', 'AN1', 'baseSeq', 0, 'updatedAt', 3004, 'deletedAt', 3004, 'payload', '{}'::jsonb)
    );
    v_res := api.sync_push('dev1', v_muts);
    ASSERT jsonb_array_length(v_res->'applied') = 5, 'v1 tombstones applied len must be 5';
    ASSERT (SELECT deleted_at FROM quillore.collections WHERE zotero_key = 'C1') = 3000
       AND (SELECT name FROM quillore.collections WHERE zotero_key = 'C1') = 'ML Papers', 'v1 col tombstone preserved name';
    ASSERT (SELECT deleted_at FROM quillore.items WHERE zotero_key = 'I1') = 3001
       AND (SELECT title FROM quillore.items WHERE zotero_key = 'I1') = 'Attention Is All You Need', 'v1 item tombstone preserved title';
    ASSERT (SELECT deleted_at FROM quillore.attachments WHERE zotero_key = 'A1') = 3002
       AND (SELECT filename FROM quillore.attachments WHERE zotero_key = 'A1') = 'paper.pdf', 'v1 att tombstone preserved filename';
    ASSERT (SELECT deleted_at FROM quillore.notes WHERE zotero_key = 'N1') = 3003
       AND (SELECT title FROM quillore.notes WHERE zotero_key = 'N1') = 'Note 1 Edited', 'v1 note tombstone preserved title';
    ASSERT (SELECT deleted_at FROM quillore.annotations WHERE zotero_key = 'AN1') = 3004
       AND (SELECT comment FROM quillore.annotations WHERE zotero_key = 'AN1') = 'edited', 'v1 ann tombstone preserved comment';

    -- 1.7 Intra-batch duplicate keys (insert then update then stale conflict)
    v_muts := jsonb_build_array(
        jsonb_build_object('entity', 'collections', 'key', 'DUP1', 'baseSeq', 0, 'updatedAt', 4000, 'payload', jsonb_build_object('name', 'First')),
        jsonb_build_object('entity', 'collections', 'key', 'DUP1', 'baseSeq', 0, 'updatedAt', 4100, 'payload', jsonb_build_object('name', 'Second')),
        jsonb_build_object('entity', 'collections', 'key', 'DUP1', 'baseSeq', 0, 'updatedAt', 4050, 'payload', jsonb_build_object('name', 'StaleThird'))
    );
    v_res := api.sync_push('dev1', v_muts);
    ASSERT jsonb_array_length(v_res->'applied') = 2, 'v1 intra-batch duplicate applied len must be 2';
    ASSERT jsonb_array_length(v_res->'conflicts') = 1, 'v1 intra-batch duplicate conflicts len must be 1';
    ASSERT v_res->'conflicts'->0->'serverRow'->>'name' = 'Second', 'v1 intra-batch conflict sees Second';
    ASSERT (SELECT name FROM quillore.collections WHERE zotero_key = 'DUP1') = 'Second', 'v1 intra-batch final row is Second';

    -- 1.8 v1 Benchmarks: 200 inserts, 2000 inserts, 2000 updates (with large TOASTable columns)
    SELECT jsonb_agg(jsonb_build_object(
        'entity', 'items', 'key', 'V1_B200_' || g, 'baseSeq', 0, 'updatedAt', 5000 + g,
        'payload', jsonb_build_object(
            'item_type', 'journalArticle', 'title', 'Paper ' || g,
            'folder_rel_path', 'lib/p' || g, 'abstract', v_large_text,
            'raw_zotero_json', jsonb_build_object('id', g, 'blob', v_large_text),
            'created_at', 5000 + g
        )
    )) INTO v_muts FROM generate_series(1, 200) g;
    v_t0 := clock_timestamp();
    v_res := api.sync_push('bench-v1', v_muts);
    v_ms_200_ins := ROUND(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0)) * 1000, 2);
    ASSERT jsonb_array_length(v_res->'applied') = 200, 'v1 bench 200 applied len';

    SELECT jsonb_agg(jsonb_build_object(
        'entity', 'items', 'key', 'V1_B2000_' || g, 'baseSeq', 0, 'updatedAt', 6000 + g,
        'payload', jsonb_build_object(
            'item_type', 'journalArticle', 'title', 'Paper ' || g,
            'folder_rel_path', 'lib/p' || g, 'abstract', v_large_text,
            'raw_zotero_json', jsonb_build_object('id', g, 'blob', v_large_text),
            'created_at', 6000 + g
        )
    )) INTO v_muts FROM generate_series(1, 2000) g;
    v_t0 := clock_timestamp();
    v_res := api.sync_push('bench-v1', v_muts);
    v_ms_2000_ins := ROUND(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0)) * 1000, 2);
    ASSERT jsonb_array_length(v_res->'applied') = 2000, 'v1 bench 2000 insert applied len';

    -- Update existing 2000 TOASTed rows via lightweight metadata updates
    SELECT jsonb_agg(jsonb_build_object(
        'entity', 'items', 'key', 'V1_B2000_' || g, 'baseSeq', 0, 'updatedAt', 9000 + g,
        'payload', jsonb_build_object('starred', true)
    )) INTO v_muts FROM generate_series(1, 2000) g;
    v_t0 := clock_timestamp();
    v_res := api.sync_push('bench-v1', v_muts);
    v_ms_2000_upd := ROUND(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0)) * 1000, 2);
    ASSERT jsonb_array_length(v_res->'applied') = 2000, 'v1 bench 2000 update applied len';

    -- 1.9 Interleaved multi-entity + duplicate-key ordinality and strictly increasing seq
    v_muts := jsonb_build_array(
        jsonb_build_object('entity', 'collections', 'key', 'ORD_C1',  'baseSeq', 0, 'updatedAt', 10000, 'payload', jsonb_build_object('name', 'First')),
        jsonb_build_object('entity', 'items',       'key', 'ORD_I1',  'baseSeq', 0, 'updatedAt', 10001, 'payload', jsonb_build_object('title', 'Item 1')),
        jsonb_build_object('entity', 'collections', 'key', 'ORD_C1',  'baseSeq', 0, 'updatedAt', 10002, 'payload', jsonb_build_object('name', 'Second')),
        jsonb_build_object('entity', 'notes',       'key', 'ORD_N1',  'baseSeq', 0, 'updatedAt', 10003, 'payload', jsonb_build_object('title', 'Note 1')),
        jsonb_build_object('entity', 'annotations', 'key', 'ORD_AN1', 'baseSeq', 0, 'updatedAt', 10004, 'payload', jsonb_build_object('comment', 'Ann 1')),
        jsonb_build_object('entity', 'attachments', 'key', 'ORD_A1',  'baseSeq', 0, 'updatedAt', 10005, 'payload', jsonb_build_object('filename', 'a.pdf'))
    );
    v_res := api.sync_push('dev1', v_muts);
    ASSERT jsonb_array_length(v_res->'applied') = 6, 'v1 interleaved applied len must be 6';
    ASSERT v_res->'applied'->0->>'key' = 'ORD_C1'
       AND v_res->'applied'->1->>'key' = 'ORD_I1'
       AND v_res->'applied'->2->>'key' = 'ORD_C1'
       AND v_res->'applied'->3->>'key' = 'ORD_N1'
       AND v_res->'applied'->4->>'key' = 'ORD_AN1'
       AND v_res->'applied'->5->>'key' = 'ORD_A1', 'v1 interleaved applied order preserved';
    ASSERT (v_res->'applied'->0->>'seq')::bigint < (v_res->'applied'->1->>'seq')::bigint
       AND (v_res->'applied'->1->>'seq')::bigint < (v_res->'applied'->2->>'seq')::bigint
       AND (v_res->'applied'->2->>'seq')::bigint < (v_res->'applied'->3->>'seq')::bigint
       AND (v_res->'applied'->3->>'seq')::bigint < (v_res->'applied'->4->>'seq')::bigint
       AND (v_res->'applied'->4->>'seq')::bigint < (v_res->'applied'->5->>'seq')::bigint,
        'v1 interleaved seq must be strictly increasing by input ordinality';
    ASSERT (SELECT name FROM quillore.collections WHERE zotero_key = 'ORD_C1') = 'Second', 'v1 interleaved dup final value';

    -- 1.10 Set-based scaling: constant staging-table scan count for 100-item vs 200-item batch
    DECLARE
        v_scans_before BIGINT;
        v_scans_100 BIGINT;
        v_scans_200 BIGINT;
    BEGIN
        SELECT jsonb_agg(jsonb_build_object(
            'entity', 'collections', 'key', 'V1_SC100_' || g, 'baseSeq', 0, 'updatedAt', 11000 + g,
            'payload', jsonb_build_object('name', 'C' || g)
        )) INTO v_muts FROM generate_series(1, 100) g;
        v_scans_before := pg_stat_get_xact_numscans(to_regclass('pg_temp._quillore_sync_push_stage'));
        v_res := api.sync_push('dev1', v_muts);
        v_scans_100 := pg_stat_get_xact_numscans(to_regclass('pg_temp._quillore_sync_push_stage')) - v_scans_before;

        SELECT jsonb_agg(jsonb_build_object(
            'entity', 'collections', 'key', 'V1_SC200_' || g, 'baseSeq', 0, 'updatedAt', 12000 + g,
            'payload', jsonb_build_object('name', 'C' || g)
        )) INTO v_muts FROM generate_series(1, 200) g;
        v_scans_before := pg_stat_get_xact_numscans(to_regclass('pg_temp._quillore_sync_push_stage'));
        v_res := api.sync_push('dev1', v_muts);
        v_scans_200 := pg_stat_get_xact_numscans(to_regclass('pg_temp._quillore_sync_push_stage')) - v_scans_before;

        ASSERT v_scans_100 > 0 AND v_scans_100 <= 20 AND v_scans_200 <= v_scans_100,
            format('v1 set-based scan count must be O(1) bounded (100-item=%s, 200-item=%s)', v_scans_100, v_scans_200);
    END;

    -- 1.11 Staging index, exact 32-wave boundary with linear scan counts, and missing/non-object payload edge cases
    DECLARE
        v_stage_oid REGCLASS := to_regclass('pg_temp._quillore_sync_push_stage');
        v_idx_oid REGCLASS := to_regclass('pg_temp._quillore_sync_push_stage_wave_entity_ord_idx');
        v_scans_before BIGINT;
        v_scans_w8 BIGINT;
        v_scans_w16 BIGINT;
        v_scans_w32 BIGINT;
    BEGIN
        ASSERT v_idx_oid IS NOT NULL, 'v1 staging table composite index (wave, entity, ord) must exist';

        SELECT jsonb_agg(jsonb_build_object(
            'entity', 'collections', 'key', 'V1_W8', 'baseSeq', 0, 'updatedAt', 13000 + g,
            'payload', jsonb_build_object('name', 'W8_' || g)
        )) INTO v_muts FROM generate_series(1, 8) g;
        v_scans_before := pg_stat_get_xact_numscans(v_stage_oid) + pg_stat_get_xact_numscans(v_idx_oid);
        v_res := api.sync_push('dev1', v_muts);
        v_scans_w8 := (pg_stat_get_xact_numscans(v_stage_oid) + pg_stat_get_xact_numscans(v_idx_oid)) - v_scans_before;
        ASSERT jsonb_array_length(v_res->'applied') = 8, 'v1 8-wave duplicate chain applied len';

        SELECT jsonb_agg(jsonb_build_object(
            'entity', 'collections', 'key', 'V1_W16', 'baseSeq', 0, 'updatedAt', 13100 + g,
            'payload', jsonb_build_object('name', 'W16_' || g)
        )) INTO v_muts FROM generate_series(1, 16) g;
        v_scans_before := pg_stat_get_xact_numscans(v_stage_oid) + pg_stat_get_xact_numscans(v_idx_oid);
        v_res := api.sync_push('dev1', v_muts);
        v_scans_w16 := (pg_stat_get_xact_numscans(v_stage_oid) + pg_stat_get_xact_numscans(v_idx_oid)) - v_scans_before;
        ASSERT jsonb_array_length(v_res->'applied') = 16, 'v1 16-wave duplicate chain applied len';

        SELECT jsonb_agg(jsonb_build_object(
            'entity', 'collections', 'key', 'V1_W32', 'baseSeq', 0, 'updatedAt', 13200 + g,
            'payload', jsonb_build_object('name', 'W32_' || g)
        )) INTO v_muts FROM generate_series(1, 32) g;
        v_scans_before := pg_stat_get_xact_numscans(v_stage_oid) + pg_stat_get_xact_numscans(v_idx_oid);
        v_res := api.sync_push('dev1', v_muts);
        v_scans_w32 := (pg_stat_get_xact_numscans(v_stage_oid) + pg_stat_get_xact_numscans(v_idx_oid)) - v_scans_before;
        ASSERT jsonb_array_length(v_res->'applied') = 32, 'v1 32-wave boundary must succeed';
        ASSERT (SELECT name FROM quillore.collections WHERE zotero_key = 'V1_W32') = 'W32_32', 'v1 32-wave final value';
        ASSERT v_scans_w16 <= v_scans_w8 * 2 + 4 AND v_scans_w32 <= v_scans_w16 * 2 + 4,
            format('v1 multi-wave staging scans must scale linearly (w8=%s, w16=%s, w32=%s)', v_scans_w8, v_scans_w16, v_scans_w32);

        -- Missing, null, and non-object payloads preserve fallback columns on update
        v_muts := jsonb_build_array(
            jsonb_build_object('entity', 'collections', 'key', 'V1_NOPAY', 'baseSeq', 0, 'updatedAt', 14000, 'payload', jsonb_build_object('name', 'KeepMe')),
            jsonb_build_object('entity', 'collections', 'key', 'V1_NOPAY', 'baseSeq', 0, 'updatedAt', 14001),
            jsonb_build_object('entity', 'collections', 'key', 'V1_NOPAY', 'baseSeq', 0, 'updatedAt', 14002, 'payload', NULL),
            jsonb_build_object('entity', 'collections', 'key', 'V1_NOPAY', 'baseSeq', 0, 'updatedAt', 14003, 'payload', '["not-an-object"]'::jsonb)
        );
        v_res := api.sync_push('dev1', v_muts);
        ASSERT jsonb_array_length(v_res->'applied') = 4, 'v1 missing/non-object payload updates applied';
        ASSERT (SELECT name FROM quillore.collections WHERE zotero_key = 'V1_NOPAY') = 'KeepMe',
            'v1 missing/non-object payload must preserve fallback name';
    END;

    RAISE NOTICE 'PASS: v1 api.sync_push regression tests (bench: 200_ins=% ms, 2000_ins=% ms, 2000_upd=% ms)',
        v_ms_200_ins, v_ms_2000_ins, v_ms_2000_upd;
END
$$;

-- =============================================================================
-- Part 2: v2 multi-user schema (02_multiuser.sql)
-- =============================================================================
\ir ../init/02_multiuser.sql

DO $$
DECLARE
    v_res JSONB;
    v_muts JSONB;
    v_seq_col BIGINT;
    v_seq_item BIGINT;
    v_seq_att BIGINT;
    v_seq_note BIGINT;
    v_seq_ann BIGINT;
    v_err BOOLEAN;
    v_large_text TEXT := repeat('Multi-user TOAST payload content for benchmarking sync push. ', 400);
    v_t0 TIMESTAMPTZ;
    v_ms_200_ins NUMERIC;
    v_ms_2000_ins NUMERIC;
    v_ms_2000_upd NUMERIC;
BEGIN
    PERFORM set_config('request.jwt.claims', '{"sub":"user-1","role":"quillore_api"}', true);

    -- 2.1 Validation errors (ERRCODE = '22023')
    v_err := FALSE;
    BEGIN
        PERFORM api.sync_push('dev1', NULL);
    EXCEPTION WHEN SQLSTATE '22023' THEN
        v_err := TRUE;
    END;
    ASSERT v_err, 'v2 NULL p_mutations must raise 22023';

    v_err := FALSE;
    BEGIN
        PERFORM api.sync_push('dev1', '[{"entity":"items","key":""}]'::jsonb);
    EXCEPTION WHEN SQLSTATE '22023' THEN
        v_err := TRUE;
    END;
    ASSERT v_err, 'v2 empty key must raise 22023';

    v_err := FALSE;
    BEGIN
        PERFORM api.sync_push('dev1', '[{"entity":"unknown","key":"K1"}]'::jsonb);
    EXCEPTION WHEN SQLSTATE '22023' THEN
        v_err := TRUE;
    END;
    ASSERT v_err, 'v2 unknown entity must raise 22023';

    v_err := FALSE;
    BEGIN
        SELECT jsonb_agg(jsonb_build_object(
            'entity', 'collections', 'key', 'V2_OVER_' || g, 'baseSeq', 0, 'updatedAt', 100 + g,
            'payload', jsonb_build_object('name', 'C' || g)
        )) INTO v_muts FROM generate_series(1, 2001) g;
        PERFORM api.sync_push('dev1', v_muts);
    EXCEPTION WHEN SQLSTATE '22023' THEN
        v_err := TRUE;
    END;
    ASSERT v_err, 'v2 >2000 mutations must raise 22023';

    v_err := FALSE;
    BEGIN
        SELECT jsonb_agg(jsonb_build_object(
            'entity', 'collections', 'key', 'V2_WAVE_OVER', 'baseSeq', 0, 'updatedAt', 100 + g,
            'payload', jsonb_build_object('name', 'W' || g)
        )) INTO v_muts FROM generate_series(1, 33) g;
        PERFORM api.sync_push('dev1', v_muts);
    EXCEPTION WHEN SQLSTATE '22023' THEN
        v_err := TRUE;
    END;
    ASSERT v_err, 'v2 >32 duplicate-key waves must raise 22023';

    -- 2.2 Empty batch
    v_res := api.sync_push('dev1', '[]'::jsonb);
    ASSERT (v_res->>'schemaVersion')::int = 2, 'v2 schemaVersion must be 2';
    ASSERT v_res->>'userId' = 'user-1', 'v2 userId must be user-1';
    ASSERT (v_res->>'serverSeq')::bigint = 0, 'v2 empty user serverSeq must be 0';
    ASSERT v_res->'applied' = '[]'::jsonb, 'v2 empty applied must be []';
    ASSERT v_res->'conflicts' = '[]'::jsonb, 'v2 empty conflicts must be []';

    -- 2.3 Full upsert across all 5 entities for user-1
    v_muts := jsonb_build_array(
        jsonb_build_object('entity', 'collections', 'key', 'U_C1', 'baseSeq', 0, 'updatedAt', 1000,
            'payload', jsonb_build_object('parent_key', NULL, 'name', 'U1 Col')),
        jsonb_build_object('entity', 'items', 'key', 'U_I1', 'baseSeq', 0, 'updatedAt', 1001,
            'payload', jsonb_build_object(
                'item_type', 'book', 'title', 'U1 Book', 'folder_rel_path', 'u1/book',
                'abstract', v_large_text, 'raw_zotero_json', jsonb_build_object('blob', v_large_text), 'created_at', 900
            )),
        jsonb_build_object('entity', 'attachments', 'key', 'U_A1', 'baseSeq', 0, 'updatedAt', 1002,
            'payload', jsonb_build_object('parent_item_key', 'U_I1', 'filename', 'u1.pdf', 'rel_path', 'u1/book/u1.pdf')),
        jsonb_build_object('entity', 'notes', 'key', 'U_N1', 'baseSeq', 0, 'updatedAt', 1003,
            'payload', jsonb_build_object('parent_item_key', 'U_I1', 'title', 'U1 Note', 'markdown', v_large_text)),
        jsonb_build_object('entity', 'annotations', 'key', 'U_AN1', 'baseSeq', 0, 'updatedAt', 1004,
            'payload', jsonb_build_object('attachment_key', 'U_A1', 'parent_item_key', 'U_I1', 'annotation_type', 'highlight', 'comment', 'u1'))
    );
    v_res := api.sync_push('dev1', v_muts);
    ASSERT jsonb_array_length(v_res->'applied') = 5, 'v2 user-1 initial push applied len';
    ASSERT v_res->'conflicts' = '[]'::jsonb, 'v2 user-1 initial push conflicts';
    v_seq_col  := (v_res->'applied'->0->>'seq')::bigint;
    v_seq_item := (v_res->'applied'->1->>'seq')::bigint;
    v_seq_att  := (v_res->'applied'->2->>'seq')::bigint;
    v_seq_note := (v_res->'applied'->3->>'seq')::bigint;
    v_seq_ann  := (v_res->'applied'->4->>'seq')::bigint;

    -- 2.4 Strict per-user isolation: user-2 pushing same keys does not conflict with or overwrite user-1
    PERFORM set_config('request.jwt.claims', '{"sub":"user-2","role":"quillore_api"}', true);
    v_res := api.sync_push('dev2', jsonb_build_array(
        jsonb_build_object('entity', 'collections', 'key', 'U_C1', 'baseSeq', 0, 'updatedAt', 500,
            'payload', jsonb_build_object('name', 'U2 Col'))
    ));
    ASSERT jsonb_array_length(v_res->'applied') = 1, 'v2 user-2 same key must apply without conflict';
    ASSERT (SELECT name FROM quillore.collections WHERE user_id = 'user-1' AND zotero_key = 'U_C1') = 'U1 Col',
        'v2 user-1 row must remain untouched by user-2';

    -- 2.5 Back to user-1: partial-payload upserts preserve fallback columns
    PERFORM set_config('request.jwt.claims', '{"sub":"user-1","role":"quillore_api"}', true);
    v_muts := jsonb_build_array(
        jsonb_build_object('entity', 'collections', 'key', 'U_C1',  'baseSeq', v_seq_col,  'updatedAt', 2000, 'payload', jsonb_build_object('parent_key', 'P1')),
        jsonb_build_object('entity', 'items',       'key', 'U_I1',  'baseSeq', v_seq_item, 'updatedAt', 2001, 'payload', jsonb_build_object('year', 2025)),
        jsonb_build_object('entity', 'attachments', 'key', 'U_A1',  'baseSeq', v_seq_att,  'updatedAt', 2002, 'payload', jsonb_build_object('last_read_page', 3)),
        jsonb_build_object('entity', 'notes',       'key', 'U_N1',  'baseSeq', v_seq_note, 'updatedAt', 2003, 'payload', jsonb_build_object('title', 'U1 Note V2', 'markdown', 'm2')),
        jsonb_build_object('entity', 'annotations', 'key', 'U_AN1', 'baseSeq', v_seq_ann,  'updatedAt', 2004, 'payload', jsonb_build_object('comment', 'u1-v2'))
    );
    v_res := api.sync_push('dev1', v_muts);
    ASSERT jsonb_array_length(v_res->'applied') = 5, 'v2 partial upsert applied len';
    ASSERT (SELECT name FROM quillore.collections WHERE user_id = 'user-1' AND zotero_key = 'U_C1') = 'U1 Col', 'v2 col fallback';
    ASSERT (SELECT item_type FROM quillore.items WHERE user_id = 'user-1' AND zotero_key = 'U_I1') = 'book', 'v2 item fallback type';
    ASSERT (SELECT title FROM quillore.items WHERE user_id = 'user-1' AND zotero_key = 'U_I1') = 'U1 Book', 'v2 item fallback title';
    ASSERT (SELECT folder_rel_path FROM quillore.items WHERE user_id = 'user-1' AND zotero_key = 'U_I1') = 'u1/book', 'v2 item fallback folder';
    ASSERT (SELECT filename FROM quillore.attachments WHERE user_id = 'user-1' AND zotero_key = 'U_A1') = 'u1.pdf', 'v2 att fallback filename';
    ASSERT (SELECT parent_item_key FROM quillore.notes WHERE user_id = 'user-1' AND zotero_key = 'U_N1') = 'U_I1', 'v2 note fallback parent';
    ASSERT (SELECT attachment_key FROM quillore.annotations WHERE user_id = 'user-1' AND zotero_key = 'U_AN1') = 'U_A1', 'v2 ann fallback att';

    -- 2.6 Stale conflicts across all 5 entities: serverRow must strip user_id
    v_muts := jsonb_build_array(
        jsonb_build_object('entity', 'collections', 'key', 'U_C1',  'baseSeq', 0, 'updatedAt', 1500, 'payload', jsonb_build_object('name', 'Stale')),
        jsonb_build_object('entity', 'items',       'key', 'U_I1',  'baseSeq', 0, 'updatedAt', 1500, 'payload', jsonb_build_object('title', 'Stale')),
        jsonb_build_object('entity', 'attachments', 'key', 'U_A1',  'baseSeq', 0, 'updatedAt', 1500, 'payload', jsonb_build_object('filename', 'stale.pdf')),
        jsonb_build_object('entity', 'notes',       'key', 'U_N1',  'baseSeq', 0, 'updatedAt', 1500, 'payload', jsonb_build_object('title', 'Stale')),
        jsonb_build_object('entity', 'annotations', 'key', 'U_AN1', 'baseSeq', 0, 'updatedAt', 1500, 'payload', jsonb_build_object('comment', 'stale'))
    );
    v_res := api.sync_push('dev2', v_muts);
    ASSERT v_res->'applied' = '[]'::jsonb, 'v2 stale conflicts applied must be []';
    ASSERT jsonb_array_length(v_res->'conflicts') = 5, 'v2 stale conflicts len must be 5';
    FOR v_seq_col IN 0..4 LOOP
        ASSERT NOT ((v_res->'conflicts'->v_seq_col::int->'serverRow') ? 'user_id'),
            'v2 conflict serverRow must strip user_id';
    END LOOP;
    ASSERT v_res->'conflicts'->0->'serverRow'->>'name' = 'U1 Col', 'v2 col conflict serverRow';
    ASSERT v_res->'conflicts'->1->'serverRow'->>'title' = 'U1 Book', 'v2 item conflict serverRow';
    ASSERT v_res->'conflicts'->2->'serverRow'->>'filename' = 'u1.pdf', 'v2 att conflict serverRow';
    ASSERT v_res->'conflicts'->3->'serverRow'->>'title' = 'U1 Note V2', 'v2 note conflict serverRow';
    ASSERT v_res->'conflicts'->4->'serverRow'->>'comment' = 'u1-v2', 'v2 ann conflict serverRow';

    -- 2.7 Empty-payload tombstone deletes in v2
    v_muts := jsonb_build_array(
        jsonb_build_object('entity', 'collections', 'key', 'U_C1', 'baseSeq', 0, 'updatedAt', 3000, 'deletedAt', 3000, 'payload', '{}'::jsonb),
        jsonb_build_object('entity', 'items',       'key', 'U_I1', 'baseSeq', 0, 'updatedAt', 3001, 'deletedAt', 3001, 'payload', '{}'::jsonb)
    );
    v_res := api.sync_push('dev1', v_muts);
    ASSERT jsonb_array_length(v_res->'applied') = 2, 'v2 tombstones applied len';
    ASSERT (SELECT deleted_at FROM quillore.collections WHERE user_id = 'user-1' AND zotero_key = 'U_C1') = 3000
       AND (SELECT name FROM quillore.collections WHERE user_id = 'user-1' AND zotero_key = 'U_C1') = 'U1 Col', 'v2 col tombstone';
    ASSERT (SELECT deleted_at FROM quillore.items WHERE user_id = 'user-1' AND zotero_key = 'U_I1') = 3001
       AND (SELECT title FROM quillore.items WHERE user_id = 'user-1' AND zotero_key = 'U_I1') = 'U1 Book', 'v2 item tombstone';

    -- 2.8 v2 Benchmarks: 200 inserts, 2000 inserts, 2000 updates (with large TOASTable columns)
    PERFORM set_config('request.jwt.claims', '{"sub":"bench-user","role":"quillore_api"}', true);

    SELECT jsonb_agg(jsonb_build_object(
        'entity', 'items', 'key', 'V2_B200_' || g, 'baseSeq', 0, 'updatedAt', 5000 + g,
        'payload', jsonb_build_object(
            'item_type', 'journalArticle', 'title', 'Paper ' || g,
            'folder_rel_path', 'lib/p' || g, 'abstract', v_large_text,
            'raw_zotero_json', jsonb_build_object('id', g, 'blob', v_large_text),
            'created_at', 5000 + g
        )
    )) INTO v_muts FROM generate_series(1, 200) g;
    v_t0 := clock_timestamp();
    v_res := api.sync_push('bench-v2', v_muts);
    v_ms_200_ins := ROUND(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0)) * 1000, 2);
    ASSERT jsonb_array_length(v_res->'applied') = 200, 'v2 bench 200 applied len';

    SELECT jsonb_agg(jsonb_build_object(
        'entity', 'items', 'key', 'V2_B2000_' || g, 'baseSeq', 0, 'updatedAt', 6000 + g,
        'payload', jsonb_build_object(
            'item_type', 'journalArticle', 'title', 'Paper ' || g,
            'folder_rel_path', 'lib/p' || g, 'abstract', v_large_text,
            'raw_zotero_json', jsonb_build_object('id', g, 'blob', v_large_text),
            'created_at', 6000 + g
        )
    )) INTO v_muts FROM generate_series(1, 2000) g;
    v_t0 := clock_timestamp();
    v_res := api.sync_push('bench-v2', v_muts);
    v_ms_2000_ins := ROUND(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0)) * 1000, 2);
    ASSERT jsonb_array_length(v_res->'applied') = 2000, 'v2 bench 2000 insert applied len';

    SELECT jsonb_agg(jsonb_build_object(
        'entity', 'items', 'key', 'V2_B2000_' || g, 'baseSeq', 0, 'updatedAt', 9000 + g,
        'payload', jsonb_build_object('starred', true)
    )) INTO v_muts FROM generate_series(1, 2000) g;
    v_t0 := clock_timestamp();
    v_res := api.sync_push('bench-v2', v_muts);
    v_ms_2000_upd := ROUND(EXTRACT(EPOCH FROM (clock_timestamp() - v_t0)) * 1000, 2);
    ASSERT jsonb_array_length(v_res->'applied') = 2000, 'v2 bench 2000 update applied len';

    -- 2.9 Interleaved multi-entity + intra-batch duplicate keys in v2
    PERFORM set_config('request.jwt.claims', '{"sub":"user-1","role":"quillore_api"}', true);
    v_muts := jsonb_build_array(
        jsonb_build_object('entity', 'collections', 'key', 'V2_DUP1', 'baseSeq', 0, 'updatedAt', 10000, 'payload', jsonb_build_object('name', 'First')),
        jsonb_build_object('entity', 'items',       'key', 'V2_ORD1', 'baseSeq', 0, 'updatedAt', 10001, 'payload', jsonb_build_object('title', 'Item 1')),
        jsonb_build_object('entity', 'collections', 'key', 'V2_DUP1', 'baseSeq', 0, 'updatedAt', 10100, 'payload', jsonb_build_object('name', 'Second')),
        jsonb_build_object('entity', 'collections', 'key', 'V2_DUP1', 'baseSeq', 0, 'updatedAt', 10050, 'payload', jsonb_build_object('name', 'StaleThird'))
    );
    v_res := api.sync_push('dev1', v_muts);
    ASSERT jsonb_array_length(v_res->'applied') = 3, 'v2 interleaved dup applied len must be 3';
    ASSERT jsonb_array_length(v_res->'conflicts') = 1, 'v2 interleaved dup conflicts len must be 1';
    ASSERT v_res->'applied'->0->>'key' = 'V2_DUP1'
       AND v_res->'applied'->1->>'key' = 'V2_ORD1'
       AND v_res->'applied'->2->>'key' = 'V2_DUP1', 'v2 interleaved dup order preserved';
    ASSERT (v_res->'applied'->0->>'seq')::bigint < (v_res->'applied'->1->>'seq')::bigint
       AND (v_res->'applied'->1->>'seq')::bigint < (v_res->'applied'->2->>'seq')::bigint,
        'v2 interleaved dup seq strictly increasing';
    ASSERT v_res->'conflicts'->0->'serverRow'->>'name' = 'Second'
       AND NOT ((v_res->'conflicts'->0->'serverRow') ? 'user_id'),
        'v2 interleaved dup conflict sees Second without user_id';

    -- 2.10 Set-based scaling (constant scan count) and zero 5-table MAX(seq) index scans in v2
    DECLARE
        v_stage_before BIGINT;
        v_stage_100 BIGINT;
        v_stage_200 BIGINT;
        v_seq_idx_before BIGINT;
        v_seq_idx_after BIGINT;
        v_expected_seq BIGINT;
    BEGIN
        SELECT jsonb_agg(jsonb_build_object(
            'entity', 'collections', 'key', 'V2_SC100_' || g, 'baseSeq', 0, 'updatedAt', 11000 + g,
            'payload', jsonb_build_object('name', 'C' || g)
        )) INTO v_muts FROM generate_series(1, 100) g;
        v_stage_before := pg_stat_get_xact_numscans(to_regclass('pg_temp._quillore_sync_push_stage'));
        v_res := api.sync_push('dev1', v_muts);
        v_stage_100 := pg_stat_get_xact_numscans(to_regclass('pg_temp._quillore_sync_push_stage')) - v_stage_before;

        SELECT jsonb_agg(jsonb_build_object(
            'entity', 'collections', 'key', 'V2_SC200_' || g, 'baseSeq', 0, 'updatedAt', 12000 + g,
            'payload', jsonb_build_object('name', 'C' || g)
        )) INTO v_muts FROM generate_series(1, 200) g;

        v_stage_before := pg_stat_get_xact_numscans(to_regclass('pg_temp._quillore_sync_push_stage'));
        v_seq_idx_before :=
            pg_stat_get_xact_numscans('quillore.idx_items_user_seq'::regclass)
          + pg_stat_get_xact_numscans('quillore.idx_attachments_user_seq'::regclass)
          + pg_stat_get_xact_numscans('quillore.idx_notes_user_seq'::regclass)
          + pg_stat_get_xact_numscans('quillore.idx_annotations_user_seq'::regclass);

        v_res := api.sync_push('dev1', v_muts);

        v_stage_200 := pg_stat_get_xact_numscans(to_regclass('pg_temp._quillore_sync_push_stage')) - v_stage_before;
        v_seq_idx_after :=
            pg_stat_get_xact_numscans('quillore.idx_items_user_seq'::regclass)
          + pg_stat_get_xact_numscans('quillore.idx_attachments_user_seq'::regclass)
          + pg_stat_get_xact_numscans('quillore.idx_notes_user_seq'::regclass)
          + pg_stat_get_xact_numscans('quillore.idx_annotations_user_seq'::regclass);

        ASSERT v_stage_100 > 0 AND v_stage_100 <= 20 AND v_stage_200 <= v_stage_100,
            format('v2 set-based scan count must be O(1) bounded (100-item=%s, 200-item=%s)', v_stage_100, v_stage_200);
        ASSERT v_seq_idx_after = v_seq_idx_before,
            format('v2 must avoid 5-table user_latest_seq scans when mutations are applied (inactive entity idx_*_user_seq delta=%s)',
                   v_seq_idx_after - v_seq_idx_before);

        v_expected_seq := (v_res->'applied'->199->>'seq')::bigint;
        ASSERT (v_res->>'serverSeq')::bigint = v_expected_seq, 'v2 serverSeq matches max applied seq';

        -- Empty batch and all-conflict batch still return exact user_latest_seq
        v_res := api.sync_push('dev1', '[]'::jsonb);
        ASSERT (v_res->>'serverSeq')::bigint = v_expected_seq, 'v2 empty batch serverSeq accurate';

        v_muts := jsonb_build_array(
            jsonb_build_object('entity', 'collections', 'key', 'V2_SC200_1', 'baseSeq', 0, 'updatedAt', 1, 'payload', jsonb_build_object('name', 'Stale'))
        );
        v_res := api.sync_push('dev2', v_muts);
        ASSERT v_res->'applied' = '[]'::jsonb
           AND jsonb_array_length(v_res->'conflicts') = 1
           AND (v_res->>'serverSeq')::bigint = v_expected_seq, 'v2 all-conflict batch serverSeq accurate';
    END;

    -- 2.11 Staging index, exact 32-wave boundary with linear scan counts, and missing/non-object payload edge cases
    DECLARE
        v_stage_oid REGCLASS := to_regclass('pg_temp._quillore_sync_push_stage');
        v_idx_oid REGCLASS := to_regclass('pg_temp._quillore_sync_push_stage_wave_entity_ord_idx');
        v_scans_before BIGINT;
        v_scans_w8 BIGINT;
        v_scans_w16 BIGINT;
        v_scans_w32 BIGINT;
    BEGIN
        ASSERT v_idx_oid IS NOT NULL, 'v2 staging table composite index (wave, entity, ord) must exist';

        SELECT jsonb_agg(jsonb_build_object(
            'entity', 'collections', 'key', 'V2_W8', 'baseSeq', 0, 'updatedAt', 13000 + g,
            'payload', jsonb_build_object('name', 'W8_' || g)
        )) INTO v_muts FROM generate_series(1, 8) g;
        v_scans_before := pg_stat_get_xact_numscans(v_stage_oid) + pg_stat_get_xact_numscans(v_idx_oid);
        v_res := api.sync_push('dev1', v_muts);
        v_scans_w8 := (pg_stat_get_xact_numscans(v_stage_oid) + pg_stat_get_xact_numscans(v_idx_oid)) - v_scans_before;
        ASSERT jsonb_array_length(v_res->'applied') = 8, 'v2 8-wave duplicate chain applied len';

        SELECT jsonb_agg(jsonb_build_object(
            'entity', 'collections', 'key', 'V2_W16', 'baseSeq', 0, 'updatedAt', 13100 + g,
            'payload', jsonb_build_object('name', 'W16_' || g)
        )) INTO v_muts FROM generate_series(1, 16) g;
        v_scans_before := pg_stat_get_xact_numscans(v_stage_oid) + pg_stat_get_xact_numscans(v_idx_oid);
        v_res := api.sync_push('dev1', v_muts);
        v_scans_w16 := (pg_stat_get_xact_numscans(v_stage_oid) + pg_stat_get_xact_numscans(v_idx_oid)) - v_scans_before;
        ASSERT jsonb_array_length(v_res->'applied') = 16, 'v2 16-wave duplicate chain applied len';

        SELECT jsonb_agg(jsonb_build_object(
            'entity', 'collections', 'key', 'V2_W32', 'baseSeq', 0, 'updatedAt', 13200 + g,
            'payload', jsonb_build_object('name', 'W32_' || g)
        )) INTO v_muts FROM generate_series(1, 32) g;
        v_scans_before := pg_stat_get_xact_numscans(v_stage_oid) + pg_stat_get_xact_numscans(v_idx_oid);
        v_res := api.sync_push('dev1', v_muts);
        v_scans_w32 := (pg_stat_get_xact_numscans(v_stage_oid) + pg_stat_get_xact_numscans(v_idx_oid)) - v_scans_before;
        ASSERT jsonb_array_length(v_res->'applied') = 32, 'v2 32-wave boundary must succeed';
        ASSERT (SELECT name FROM quillore.collections WHERE user_id = 'user-1' AND zotero_key = 'V2_W32') = 'W32_32', 'v2 32-wave final value';
        ASSERT v_scans_w16 <= v_scans_w8 * 2 + 4 AND v_scans_w32 <= v_scans_w16 * 2 + 4,
            format('v2 multi-wave staging scans must scale linearly (w8=%s, w16=%s, w32=%s)', v_scans_w8, v_scans_w16, v_scans_w32);

        -- Missing, null, and non-object payloads preserve fallback columns on update
        v_muts := jsonb_build_array(
            jsonb_build_object('entity', 'collections', 'key', 'V2_NOPAY', 'baseSeq', 0, 'updatedAt', 14000, 'payload', jsonb_build_object('name', 'KeepMe')),
            jsonb_build_object('entity', 'collections', 'key', 'V2_NOPAY', 'baseSeq', 0, 'updatedAt', 14001),
            jsonb_build_object('entity', 'collections', 'key', 'V2_NOPAY', 'baseSeq', 0, 'updatedAt', 14002, 'payload', NULL),
            jsonb_build_object('entity', 'collections', 'key', 'V2_NOPAY', 'baseSeq', 0, 'updatedAt', 14003, 'payload', '["not-an-object"]'::jsonb)
        );
        v_res := api.sync_push('dev1', v_muts);
        ASSERT jsonb_array_length(v_res->'applied') = 4, 'v2 missing/non-object payload updates applied';
        ASSERT (SELECT name FROM quillore.collections WHERE user_id = 'user-1' AND zotero_key = 'V2_NOPAY') = 'KeepMe',
            'v2 missing/non-object payload must preserve fallback name';
    END;

    RAISE NOTICE 'PASS: v2 api.sync_push regression tests (bench: 200_ins=% ms, 2000_ins=% ms, 2000_upd=% ms)',
        v_ms_200_ins, v_ms_2000_ins, v_ms_2000_upd;
END
$$;
