-- Quillore PostgreSQL Metadata Sync Schema (v1)
-- Mirrors Packages/QuilloreCore/Sources/QuilloreCore/Storage/DatabaseStore.swift

CREATE SCHEMA IF NOT EXISTS quillore;
CREATE SCHEMA IF NOT EXISTS api;

REVOKE ALL ON SCHEMA quillore FROM PUBLIC;
REVOKE ALL ON SCHEMA quillore FROM quillore_anon;
REVOKE ALL ON SCHEMA api FROM PUBLIC;
GRANT USAGE ON SCHEMA api TO quillore_api;

CREATE SEQUENCE IF NOT EXISTS quillore.sync_seq START 1;

-- 1. Collections
CREATE TABLE IF NOT EXISTS quillore.collections (
    zotero_key TEXT PRIMARY KEY,
    parent_key TEXT,
    name TEXT NOT NULL,
    updated_at BIGINT NOT NULL,
    deleted_at BIGINT,
    updated_by TEXT NOT NULL,
    seq BIGINT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_collections_seq ON quillore.collections(seq) INCLUDE (zotero_key);

-- 2. Items (includes collection_keys and tags arrays to avoid cross-table sync races)
CREATE TABLE IF NOT EXISTS quillore.items (
    zotero_key TEXT PRIMARY KEY,
    item_type TEXT NOT NULL,
    title TEXT NOT NULL,
    creators_json JSONB NOT NULL DEFAULT '[]'::jsonb,
    year INT,
    date_raw TEXT,
    venue TEXT,
    doi TEXT,
    arxiv_id TEXT,
    url TEXT,
    abstract TEXT,
    cite_key TEXT,
    folder_rel_path TEXT NOT NULL,
    extra TEXT,
    raw_zotero_json JSONB NOT NULL DEFAULT '{}'::jsonb,
    starred BOOLEAN NOT NULL DEFAULT FALSE,
    read_status TEXT,
    trashed_at BIGINT,
    cover_annotation_key TEXT,
    primary_attachment_key TEXT,
    collection_keys JSONB NOT NULL DEFAULT '[]'::jsonb,
    tags JSONB NOT NULL DEFAULT '[]'::jsonb,
    created_at BIGINT NOT NULL,
    updated_at BIGINT NOT NULL,
    deleted_at BIGINT,
    updated_by TEXT NOT NULL,
    seq BIGINT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_items_seq ON quillore.items(seq) INCLUDE (zotero_key);

-- 3. Attachments (metadata + cloud blob pointers + reading state)
CREATE TABLE IF NOT EXISTS quillore.attachments (
    zotero_key TEXT PRIMARY KEY,
    parent_item_key TEXT NOT NULL,
    filename TEXT NOT NULL,
    content_type TEXT NOT NULL DEFAULT 'application/pdf',
    rel_path TEXT NOT NULL,
    sha256 TEXT,
    size_bytes BIGINT,
    page_count INT,
    remote_backend TEXT,
    remote_object_key TEXT,
    remote_provider_id TEXT,
    remote_etag TEXT,
    zotero_link_mode TEXT NOT NULL DEFAULT 'linked_url',
    title TEXT,
    url TEXT,
    linked_path TEXT,
    last_read_page INT,
    last_read_scale DOUBLE PRECISION,
    last_read_zoom_mode TEXT,
    last_read_dest_y DOUBLE PRECISION,
    auto_crop BOOLEAN,
    updated_at BIGINT NOT NULL,
    deleted_at BIGINT,
    updated_by TEXT NOT NULL,
    seq BIGINT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_attachments_seq ON quillore.attachments(seq) INCLUDE (zotero_key);

-- 4. Notes
CREATE TABLE IF NOT EXISTS quillore.notes (
    zotero_key TEXT PRIMARY KEY,
    parent_item_key TEXT NOT NULL,
    title TEXT,
    markdown TEXT NOT NULL DEFAULT '',
    html_raw TEXT,
    updated_at BIGINT NOT NULL,
    deleted_at BIGINT,
    updated_by TEXT NOT NULL,
    seq BIGINT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_notes_seq ON quillore.notes(seq) INCLUDE (zotero_key);

-- 5. Annotations
CREATE TABLE IF NOT EXISTS quillore.annotations (
    zotero_key TEXT PRIMARY KEY,
    attachment_key TEXT NOT NULL,
    parent_item_key TEXT NOT NULL,
    annotation_type TEXT NOT NULL,
    color TEXT NOT NULL DEFAULT '#ffd400',
    page_index INT NOT NULL,
    text TEXT,
    comment TEXT,
    position_json JSONB NOT NULL,
    sort_index TEXT,
    updated_at BIGINT NOT NULL,
    deleted_at BIGINT,
    updated_by TEXT NOT NULL,
    seq BIGINT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_annotations_seq ON quillore.annotations(seq) INCLUDE (zotero_key);

-- Helper: current sync sequence value (0 if never incremented)
CREATE OR REPLACE FUNCTION quillore.current_sync_seq()
RETURNS BIGINT
LANGUAGE sql
SECURITY DEFINER
SET search_path = quillore, pg_temp
AS $$
    SELECT COALESCE(
        (SELECT last_value FROM quillore.sync_seq WHERE is_called),
        0
    );
$$;
REVOKE ALL ON FUNCTION quillore.current_sync_seq() FROM PUBLIC;

-- RPC 1: sync_status()
CREATE OR REPLACE FUNCTION api.sync_status()
RETURNS JSONB
LANGUAGE sql
SECURITY DEFINER
SET search_path = quillore, pg_temp
AS $$
    SELECT jsonb_build_object(
        'schemaVersion', 1,
        'latestSeq', quillore.current_sync_seq(),
        'serverTimeMs', FLOOR(EXTRACT(EPOCH FROM clock_timestamp()) * 1000)::bigint
    );
$$;
REVOKE ALL ON FUNCTION api.sync_status() FROM PUBLIC;
REVOKE ALL ON FUNCTION api.sync_status() FROM quillore_anon;
GRANT EXECUTE ON FUNCTION api.sync_status() TO quillore_api;

-- RPC 2: sync_pull(p_since_seq, p_limit)
CREATE OR REPLACE FUNCTION api.sync_pull(
    p_since_seq BIGINT DEFAULT 0,
    p_limit INT DEFAULT 500
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = quillore, pg_temp
AS $$
DECLARE
    v_since BIGINT := COALESCE(p_since_seq, 0);
    v_limit INT := LEAST(GREATEST(COALESCE(p_limit, 500), 1), 1000);
    v_has_more BOOLEAN := FALSE;
    v_next_seq BIGINT := v_since;
    v_collections JSONB := '[]'::jsonb;
    v_items JSONB := '[]'::jsonb;
    v_attachments JSONB := '[]'::jsonb;
    v_notes JSONB := '[]'::jsonb;
    v_annotations JSONB := '[]'::jsonb;
BEGIN
    WITH combined AS (
        (SELECT 'collections'::text AS entity, c.seq, c.zotero_key
         FROM quillore.collections c
         WHERE c.seq > v_since
         ORDER BY c.seq ASC
         LIMIT v_limit + 1)
        UNION ALL
        (SELECT 'items'::text       AS entity, i.seq, i.zotero_key
         FROM quillore.items i
         WHERE i.seq > v_since
         ORDER BY i.seq ASC
         LIMIT v_limit + 1)
        UNION ALL
        (SELECT 'attachments'::text AS entity, a.seq, a.zotero_key
         FROM quillore.attachments a
         WHERE a.seq > v_since
         ORDER BY a.seq ASC
         LIMIT v_limit + 1)
        UNION ALL
        (SELECT 'notes'::text       AS entity, n.seq, n.zotero_key
         FROM quillore.notes n
         WHERE n.seq > v_since
         ORDER BY n.seq ASC
         LIMIT v_limit + 1)
        UNION ALL
        (SELECT 'annotations'::text AS entity, an.seq, an.zotero_key
         FROM quillore.annotations an
         WHERE an.seq > v_since
         ORDER BY an.seq ASC
         LIMIT v_limit + 1)
    ),
    page AS MATERIALIZED (
        SELECT
            entity,
            seq,
            zotero_key,
            ROW_NUMBER() OVER (ORDER BY seq ASC, entity ASC) AS rn
        FROM combined
        ORDER BY seq ASC, entity ASC
        LIMIT v_limit + 1
    ),
    winning AS MATERIALIZED (
        SELECT entity, seq, zotero_key
        FROM page
        WHERE rn <= v_limit
    )
    SELECT
        COALESCE((SELECT MAX(seq) FROM winning), v_since),
        (SELECT COUNT(*) > v_limit FROM page),
        COALESCE((
            SELECT jsonb_agg(to_jsonb(c) ORDER BY wk.seq ASC)
            FROM (
                SELECT w.seq, w.zotero_key
                FROM winning w
                WHERE w.entity = 'collections'
                ORDER BY w.seq ASC
                OFFSET 0
            ) wk
            JOIN quillore.collections c
              ON c.zotero_key = wk.zotero_key
        ), '[]'::jsonb),
        COALESCE((
            SELECT jsonb_agg(to_jsonb(i) ORDER BY wk.seq ASC)
            FROM (
                SELECT w.seq, w.zotero_key
                FROM winning w
                WHERE w.entity = 'items'
                ORDER BY w.seq ASC
                OFFSET 0
            ) wk
            JOIN quillore.items i
              ON i.zotero_key = wk.zotero_key
        ), '[]'::jsonb),
        COALESCE((
            SELECT jsonb_agg(to_jsonb(a) ORDER BY wk.seq ASC)
            FROM (
                SELECT w.seq, w.zotero_key
                FROM winning w
                WHERE w.entity = 'attachments'
                ORDER BY w.seq ASC
                OFFSET 0
            ) wk
            JOIN quillore.attachments a
              ON a.zotero_key = wk.zotero_key
        ), '[]'::jsonb),
        COALESCE((
            SELECT jsonb_agg(to_jsonb(n) ORDER BY wk.seq ASC)
            FROM (
                SELECT w.seq, w.zotero_key
                FROM winning w
                WHERE w.entity = 'notes'
                ORDER BY w.seq ASC
                OFFSET 0
            ) wk
            JOIN quillore.notes n
              ON n.zotero_key = wk.zotero_key
        ), '[]'::jsonb),
        COALESCE((
            SELECT jsonb_agg(to_jsonb(an) ORDER BY wk.seq ASC)
            FROM (
                SELECT w.seq, w.zotero_key
                FROM winning w
                WHERE w.entity = 'annotations'
                ORDER BY w.seq ASC
                OFFSET 0
            ) wk
            JOIN quillore.annotations an
              ON an.zotero_key = wk.zotero_key
        ), '[]'::jsonb)
    INTO
        v_next_seq,
        v_has_more,
        v_collections,
        v_items,
        v_attachments,
        v_notes,
        v_annotations;

    RETURN jsonb_build_object(
        'schemaVersion', 1,
        'sinceSeq', v_since,
        'nextSeq', v_next_seq,
        'hasMore', v_has_more,
        'changes', jsonb_build_object(
            'collections', v_collections,
            'items', v_items,
            'attachments', v_attachments,
            'notes', v_notes,
            'annotations', v_annotations
        )
    );
END;
$$;
REVOKE ALL ON FUNCTION api.sync_pull(BIGINT, INT) FROM PUBLIC;
REVOKE ALL ON FUNCTION api.sync_pull(BIGINT, INT) FROM quillore_anon;
GRANT EXECUTE ON FUNCTION api.sync_pull(BIGINT, INT) TO quillore_api;

-- RPC 3: sync_push(p_device_id, p_mutations)
CREATE OR REPLACE FUNCTION api.sync_push(
    p_device_id TEXT,
    p_mutations JSONB
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = quillore, pg_temp
AS $$
DECLARE
    v_device TEXT := COALESCE(NULLIF(trim(p_device_id), ''), 'unknown');
    v_now_ms BIGINT := FLOOR(EXTRACT(EPOCH FROM clock_timestamp()) * 1000)::bigint;
    v_bad_key_entity TEXT;
    v_bad_entity TEXT;
    v_has_bad_key BOOLEAN := FALSE;
    v_has_bad_entity BOOLEAN := FALSE;
    v_max_wave INT := 0;
    v_wave INT;
    v_has_collections BOOLEAN := FALSE;
    v_has_items BOOLEAN := FALSE;
    v_has_attachments BOOLEAN := FALSE;
    v_has_notes BOOLEAN := FALSE;
    v_has_annotations BOOLEAN := FALSE;
    v_applied JSONB := '[]'::jsonb;
    v_conflicts JSONB := '[]'::jsonb;
    v_max_applied_seq BIGINT;
    v_server_seq BIGINT;
BEGIN
    IF p_mutations IS NULL OR jsonb_typeof(p_mutations) <> 'array' THEN
        RAISE EXCEPTION 'p_mutations must be a JSON array' USING ERRCODE = '22023';
    END IF;

    IF jsonb_array_length(p_mutations) = 0 THEN
        RETURN jsonb_build_object(
            'schemaVersion', 1,
            'serverSeq', quillore.current_sync_seq(),
            'applied', '[]'::jsonb,
            'conflicts', '[]'::jsonb
        );
    END IF;

    -- Lazily create a session-scoped lightweight staging table (no wide payload column)
    IF to_regclass('pg_temp._quillore_sync_push_stage') IS NULL THEN
        CREATE TEMP TABLE _quillore_sync_push_stage (
            ord INT PRIMARY KEY,
            entity TEXT NOT NULL,
            zotero_key TEXT NOT NULL,
            base_seq BIGINT NOT NULL,
            updated_at BIGINT NOT NULL,
            deleted_at BIGINT,
            has_payload BOOLEAN NOT NULL,
            wave INT NOT NULL,
            action TEXT,
            new_seq BIGINT,
            server_row JSONB
        ) ON COMMIT DELETE ROWS;
    ELSE
        TRUNCATE pg_temp._quillore_sync_push_stage;
    END IF;

    -- Parse mutation metadata once and partition intra-batch duplicate (entity, key) chains into monotonic waves
    INSERT INTO pg_temp._quillore_sync_push_stage (
        ord, entity, zotero_key, base_seq, updated_at, deleted_at, has_payload, wave
    )
    SELECT
        d.ord,
        d.entity,
        d.zotero_key,
        d.base_seq,
        d.updated_at,
        d.deleted_at,
        d.has_payload,
        (1 + SUM(d.is_dup) OVER (ORDER BY d.ord))::int
    FROM (
        SELECT
            sub.*,
            CASE
                WHEN LAG(sub.ord) OVER (PARTITION BY sub.entity, sub.zotero_key ORDER BY sub.ord) IS NOT NULL
                THEN 1
                ELSE 0
            END AS is_dup
        FROM (
            SELECT
                r.ord::int AS ord,
                COALESCE(r.entity, '') AS entity,
                COALESCE(r.key, '') AS zotero_key,
                COALESCE(r.base_seq, 0) AS base_seq,
                COALESCE(r.updated_at, v_now_ms) AS updated_at,
                CASE
                    WHEN r.deleted_at IS NOT NULL AND jsonb_typeof(r.deleted_at) = 'number'
                    THEN (r.deleted_at::text)::bigint
                    ELSE NULL
                END AS deleted_at,
                CASE
                    WHEN r.deleted_at IS NOT NULL AND jsonb_typeof(r.deleted_at) = 'number'
                    THEN (
                        (p_mutations->(r.ord::int - 1)->'payload') IS NOT NULL
                        AND jsonb_typeof(p_mutations->(r.ord::int - 1)->'payload') = 'object'
                        AND (p_mutations->(r.ord::int - 1)->'payload') <> '{}'::jsonb
                    )
                    ELSE TRUE
                END AS has_payload
            FROM ROWS FROM (
                jsonb_to_recordset(p_mutations) AS (
                    entity TEXT,
                    key TEXT,
                    "baseSeq" BIGINT,
                    "updatedAt" BIGINT,
                    "deletedAt" JSONB
                )
            ) WITH ORDINALITY AS r(entity, key, base_seq, updated_at, deleted_at, ord)
            OFFSET 0
        ) sub
    ) d;

    ANALYZE pg_temp._quillore_sync_push_stage;

    -- Validate all staged rows before locking any target rows
    SELECT
        (SELECT s.entity FROM pg_temp._quillore_sync_push_stage s WHERE s.zotero_key = '' ORDER BY s.ord LIMIT 1),
        (SELECT s.entity FROM pg_temp._quillore_sync_push_stage s
         WHERE s.entity NOT IN ('collections', 'items', 'attachments', 'notes', 'annotations')
         ORDER BY s.ord LIMIT 1),
        BOOL_OR(zotero_key = ''),
        BOOL_OR(entity NOT IN ('collections', 'items', 'attachments', 'notes', 'annotations')),
        COALESCE(MAX(wave), 0),
        COALESCE(BOOL_OR(entity = 'collections'), FALSE),
        COALESCE(BOOL_OR(entity = 'items'), FALSE),
        COALESCE(BOOL_OR(entity = 'attachments'), FALSE),
        COALESCE(BOOL_OR(entity = 'notes'), FALSE),
        COALESCE(BOOL_OR(entity = 'annotations'), FALSE)
    INTO
        v_bad_key_entity,
        v_bad_entity,
        v_has_bad_key,
        v_has_bad_entity,
        v_max_wave,
        v_has_collections,
        v_has_items,
        v_has_attachments,
        v_has_notes,
        v_has_annotations
    FROM pg_temp._quillore_sync_push_stage;

    IF v_has_bad_key THEN
        RAISE EXCEPTION 'mutation missing key for entity %', NULLIF(v_bad_key_entity, '') USING ERRCODE = '22023';
    END IF;
    IF v_has_bad_entity THEN
        RAISE EXCEPTION 'Unknown entity: %', NULLIF(v_bad_entity, '') USING ERRCODE = '22023';
    END IF;

    -- Process waves (1 wave for all unique-key batches; sequential waves for duplicate keys)
    FOR v_wave IN 1..v_max_wave LOOP
        -- Step 1: Lock existing rows in deterministic zotero_key order and classify mutations
        IF v_has_collections THEN
            WITH locked AS MATERIALIZED (
                SELECT t.zotero_key, t.seq, t.updated_at
                FROM quillore.collections t
                WHERE t.zotero_key IN (
                    SELECT s0.zotero_key
                    FROM pg_temp._quillore_sync_push_stage s0
                    WHERE s0.wave = v_wave AND s0.entity = 'collections'
                )
                ORDER BY t.zotero_key
                FOR UPDATE
            )
            UPDATE pg_temp._quillore_sync_push_stage s
            SET
                action = CASE
                    WHEN m.existing_key IS NOT NULL AND m.existing_seq > s.base_seq AND m.existing_updated_at > s.updated_at THEN 'conflict'
                    WHEN m.existing_key IS NOT NULL AND NOT s.has_payload AND s.deleted_at IS NOT NULL THEN 'tombstone'
                    WHEN m.existing_key IS NOT NULL THEN 'update'
                    ELSE 'insert'
                END,
                server_row = CASE
                    WHEN m.existing_key IS NOT NULL AND m.existing_seq > s.base_seq AND m.existing_updated_at > s.updated_at
                    THEN (SELECT to_jsonb(t) FROM quillore.collections t WHERE t.zotero_key = m.existing_key)
                    ELSE NULL
                END
            FROM (
                SELECT s2.ord, l.zotero_key AS existing_key, l.seq AS existing_seq, l.updated_at AS existing_updated_at
                FROM pg_temp._quillore_sync_push_stage s2
                LEFT JOIN locked l ON l.zotero_key = s2.zotero_key
                WHERE s2.wave = v_wave AND s2.entity = 'collections'
            ) m
            WHERE s.ord = m.ord;
        END IF;

        IF v_has_items THEN
            WITH locked AS MATERIALIZED (
                SELECT t.zotero_key, t.seq, t.updated_at
                FROM quillore.items t
                WHERE t.zotero_key IN (
                    SELECT s0.zotero_key
                    FROM pg_temp._quillore_sync_push_stage s0
                    WHERE s0.wave = v_wave AND s0.entity = 'items'
                )
                ORDER BY t.zotero_key
                FOR UPDATE
            )
            UPDATE pg_temp._quillore_sync_push_stage s
            SET
                action = CASE
                    WHEN m.existing_key IS NOT NULL AND m.existing_seq > s.base_seq AND m.existing_updated_at > s.updated_at THEN 'conflict'
                    WHEN m.existing_key IS NOT NULL AND NOT s.has_payload AND s.deleted_at IS NOT NULL THEN 'tombstone'
                    WHEN m.existing_key IS NOT NULL THEN 'update'
                    ELSE 'insert'
                END,
                server_row = CASE
                    WHEN m.existing_key IS NOT NULL AND m.existing_seq > s.base_seq AND m.existing_updated_at > s.updated_at
                    THEN (SELECT to_jsonb(t) FROM quillore.items t WHERE t.zotero_key = m.existing_key)
                    ELSE NULL
                END
            FROM (
                SELECT s2.ord, l.zotero_key AS existing_key, l.seq AS existing_seq, l.updated_at AS existing_updated_at
                FROM pg_temp._quillore_sync_push_stage s2
                LEFT JOIN locked l ON l.zotero_key = s2.zotero_key
                WHERE s2.wave = v_wave AND s2.entity = 'items'
            ) m
            WHERE s.ord = m.ord;
        END IF;

        IF v_has_attachments THEN
            WITH locked AS MATERIALIZED (
                SELECT t.zotero_key, t.seq, t.updated_at
                FROM quillore.attachments t
                WHERE t.zotero_key IN (
                    SELECT s0.zotero_key
                    FROM pg_temp._quillore_sync_push_stage s0
                    WHERE s0.wave = v_wave AND s0.entity = 'attachments'
                )
                ORDER BY t.zotero_key
                FOR UPDATE
            )
            UPDATE pg_temp._quillore_sync_push_stage s
            SET
                action = CASE
                    WHEN m.existing_key IS NOT NULL AND m.existing_seq > s.base_seq AND m.existing_updated_at > s.updated_at THEN 'conflict'
                    WHEN m.existing_key IS NOT NULL AND NOT s.has_payload AND s.deleted_at IS NOT NULL THEN 'tombstone'
                    WHEN m.existing_key IS NOT NULL THEN 'update'
                    ELSE 'insert'
                END,
                server_row = CASE
                    WHEN m.existing_key IS NOT NULL AND m.existing_seq > s.base_seq AND m.existing_updated_at > s.updated_at
                    THEN (SELECT to_jsonb(t) FROM quillore.attachments t WHERE t.zotero_key = m.existing_key)
                    ELSE NULL
                END
            FROM (
                SELECT s2.ord, l.zotero_key AS existing_key, l.seq AS existing_seq, l.updated_at AS existing_updated_at
                FROM pg_temp._quillore_sync_push_stage s2
                LEFT JOIN locked l ON l.zotero_key = s2.zotero_key
                WHERE s2.wave = v_wave AND s2.entity = 'attachments'
            ) m
            WHERE s.ord = m.ord;
        END IF;

        IF v_has_notes THEN
            WITH locked AS MATERIALIZED (
                SELECT t.zotero_key, t.seq, t.updated_at
                FROM quillore.notes t
                WHERE t.zotero_key IN (
                    SELECT s0.zotero_key
                    FROM pg_temp._quillore_sync_push_stage s0
                    WHERE s0.wave = v_wave AND s0.entity = 'notes'
                )
                ORDER BY t.zotero_key
                FOR UPDATE
            )
            UPDATE pg_temp._quillore_sync_push_stage s
            SET
                action = CASE
                    WHEN m.existing_key IS NOT NULL AND m.existing_seq > s.base_seq AND m.existing_updated_at > s.updated_at THEN 'conflict'
                    WHEN m.existing_key IS NOT NULL AND NOT s.has_payload AND s.deleted_at IS NOT NULL THEN 'tombstone'
                    WHEN m.existing_key IS NOT NULL THEN 'update'
                    ELSE 'insert'
                END,
                server_row = CASE
                    WHEN m.existing_key IS NOT NULL AND m.existing_seq > s.base_seq AND m.existing_updated_at > s.updated_at
                    THEN (SELECT to_jsonb(t) FROM quillore.notes t WHERE t.zotero_key = m.existing_key)
                    ELSE NULL
                END
            FROM (
                SELECT s2.ord, l.zotero_key AS existing_key, l.seq AS existing_seq, l.updated_at AS existing_updated_at
                FROM pg_temp._quillore_sync_push_stage s2
                LEFT JOIN locked l ON l.zotero_key = s2.zotero_key
                WHERE s2.wave = v_wave AND s2.entity = 'notes'
            ) m
            WHERE s.ord = m.ord;
        END IF;

        IF v_has_annotations THEN
            WITH locked AS MATERIALIZED (
                SELECT t.zotero_key, t.seq, t.updated_at
                FROM quillore.annotations t
                WHERE t.zotero_key IN (
                    SELECT s0.zotero_key
                    FROM pg_temp._quillore_sync_push_stage s0
                    WHERE s0.wave = v_wave AND s0.entity = 'annotations'
                )
                ORDER BY t.zotero_key
                FOR UPDATE
            )
            UPDATE pg_temp._quillore_sync_push_stage s
            SET
                action = CASE
                    WHEN m.existing_key IS NOT NULL AND m.existing_seq > s.base_seq AND m.existing_updated_at > s.updated_at THEN 'conflict'
                    WHEN m.existing_key IS NOT NULL AND NOT s.has_payload AND s.deleted_at IS NOT NULL THEN 'tombstone'
                    WHEN m.existing_key IS NOT NULL THEN 'update'
                    ELSE 'insert'
                END,
                server_row = CASE
                    WHEN m.existing_key IS NOT NULL AND m.existing_seq > s.base_seq AND m.existing_updated_at > s.updated_at
                    THEN (SELECT to_jsonb(t) FROM quillore.annotations t WHERE t.zotero_key = m.existing_key)
                    ELSE NULL
                END
            FROM (
                SELECT s2.ord, l.zotero_key AS existing_key, l.seq AS existing_seq, l.updated_at AS existing_updated_at
                FROM pg_temp._quillore_sync_push_stage s2
                LEFT JOIN locked l ON l.zotero_key = s2.zotero_key
                WHERE s2.wave = v_wave AND s2.entity = 'annotations'
            ) m
            WHERE s.ord = m.ord;
        END IF;

        -- Step 2: Assign strictly increasing seq values in input ordinality order for non-conflict rows
        UPDATE pg_temp._quillore_sync_push_stage s
        SET new_seq = seqs.new_seq
        FROM (
            SELECT o.ord, nextval('quillore.sync_seq') AS new_seq
            FROM (
                SELECT ord
                FROM pg_temp._quillore_sync_push_stage
                WHERE wave = v_wave AND action <> 'conflict'
                ORDER BY ord ASC
                OFFSET 0
            ) o
        ) seqs
        WHERE s.ord = seqs.ord;

        -- Step 3: Apply tombstones and upserts in set-based SQL per active entity
        IF v_has_collections THEN
            WITH tombstones AS (
                UPDATE quillore.collections t
                SET
                    deleted_at = s.deleted_at,
                    updated_at = s.updated_at,
                    updated_by = v_device,
                    seq = s.new_seq
                FROM pg_temp._quillore_sync_push_stage s
                WHERE s.wave = v_wave
                  AND s.entity = 'collections'
                  AND s.action = 'tombstone'
                  AND t.zotero_key = s.zotero_key
            )
            INSERT INTO quillore.collections (
                zotero_key, parent_key, name, updated_at, deleted_at, updated_by, seq
            )
            SELECT
                s.zotero_key,
                p.parent_key,
                COALESCE(p.name, CASE WHEN e.zotero_key IS NOT NULL THEN e.name ELSE '' END),
                s.updated_at,
                s.deleted_at,
                v_device,
                s.new_seq
            FROM ROWS FROM (
                jsonb_to_recordset(p_mutations) AS (payload JSONB)
            ) WITH ORDINALITY AS raw(payload, ord)
            JOIN LATERAL (
                SELECT s0.zotero_key, s0.updated_at, s0.deleted_at, s0.new_seq, s0.action
                FROM pg_temp._quillore_sync_push_stage s0
                WHERE s0.ord = raw.ord::int
                  AND s0.wave = v_wave
                  AND s0.entity = 'collections'
                  AND s0.action IN ('insert', 'update')
                LIMIT 1
            ) s ON TRUE
            LEFT JOIN LATERAL (
                SELECT e0.zotero_key, e0.name
                FROM quillore.collections e0
                WHERE s.action = 'update' AND e0.zotero_key = s.zotero_key
                LIMIT 1
            ) e ON TRUE
            CROSS JOIN LATERAL jsonb_to_record(
                CASE WHEN jsonb_typeof(raw.payload) = 'object' THEN raw.payload ELSE NULL END
            ) AS p(parent_key TEXT, name TEXT)
            ON CONFLICT (zotero_key) DO UPDATE SET
                parent_key = EXCLUDED.parent_key,
                name = EXCLUDED.name,
                updated_at = EXCLUDED.updated_at,
                deleted_at = EXCLUDED.deleted_at,
                updated_by = EXCLUDED.updated_by,
                seq = EXCLUDED.seq;
        END IF;

        IF v_has_items THEN
            WITH tombstones AS (
                UPDATE quillore.items t
                SET
                    deleted_at = s.deleted_at,
                    updated_at = s.updated_at,
                    updated_by = v_device,
                    seq = s.new_seq
                FROM pg_temp._quillore_sync_push_stage s
                WHERE s.wave = v_wave
                  AND s.entity = 'items'
                  AND s.action = 'tombstone'
                  AND t.zotero_key = s.zotero_key
            )
            INSERT INTO quillore.items (
                zotero_key, item_type, title, creators_json, year, date_raw, venue, doi, arxiv_id,
                url, abstract, cite_key, folder_rel_path, extra, raw_zotero_json,
                starred, read_status, trashed_at, cover_annotation_key, primary_attachment_key,
                collection_keys, tags, created_at, updated_at, deleted_at, updated_by, seq
            )
            SELECT
                s.zotero_key,
                COALESCE(p.item_type, CASE WHEN e.zotero_key IS NOT NULL THEN e.item_type ELSE 'journalArticle' END),
                COALESCE(p.title, CASE WHEN e.zotero_key IS NOT NULL THEN e.title ELSE '' END),
                CASE WHEN jsonb_typeof(p.creators_json) = 'array' THEN p.creators_json ELSE '[]'::jsonb END,
                p.year,
                p.date_raw,
                p.venue,
                p.doi,
                p.arxiv_id,
                p.url,
                p.abstract,
                p.cite_key,
                COALESCE(p.folder_rel_path, CASE WHEN e.zotero_key IS NOT NULL THEN e.folder_rel_path ELSE '' END),
                p.extra,
                CASE WHEN jsonb_typeof(p.raw_zotero_json) = 'object' THEN p.raw_zotero_json ELSE '{}'::jsonb END,
                COALESCE(p.starred, FALSE),
                p.read_status,
                p.trashed_at,
                p.cover_annotation_key,
                p.primary_attachment_key,
                CASE WHEN jsonb_typeof(p.collection_keys) = 'array' THEN p.collection_keys ELSE '[]'::jsonb END,
                CASE WHEN jsonb_typeof(p.tags) = 'array' THEN p.tags ELSE '[]'::jsonb END,
                COALESCE(p.created_at, s.updated_at),
                s.updated_at,
                s.deleted_at,
                v_device,
                s.new_seq
            FROM ROWS FROM (
                jsonb_to_recordset(p_mutations) AS (payload JSONB)
            ) WITH ORDINALITY AS raw(payload, ord)
            JOIN LATERAL (
                SELECT s0.zotero_key, s0.updated_at, s0.deleted_at, s0.new_seq, s0.action
                FROM pg_temp._quillore_sync_push_stage s0
                WHERE s0.ord = raw.ord::int
                  AND s0.wave = v_wave
                  AND s0.entity = 'items'
                  AND s0.action IN ('insert', 'update')
                LIMIT 1
            ) s ON TRUE
            LEFT JOIN LATERAL (
                SELECT e0.zotero_key, e0.item_type, e0.title, e0.folder_rel_path
                FROM quillore.items e0
                WHERE s.action = 'update' AND e0.zotero_key = s.zotero_key
                LIMIT 1
            ) e ON TRUE
            CROSS JOIN LATERAL jsonb_to_record(
                CASE WHEN jsonb_typeof(raw.payload) = 'object' THEN raw.payload ELSE NULL END
            ) AS p(
                item_type TEXT, title TEXT, creators_json JSONB, year INT, date_raw TEXT, venue TEXT,
                doi TEXT, arxiv_id TEXT, url TEXT, abstract TEXT, cite_key TEXT, folder_rel_path TEXT,
                extra TEXT, raw_zotero_json JSONB, starred BOOLEAN, read_status TEXT, trashed_at BIGINT,
                cover_annotation_key TEXT, primary_attachment_key TEXT, collection_keys JSONB, tags JSONB,
                created_at BIGINT
            )
            ON CONFLICT (zotero_key) DO UPDATE SET
                item_type = EXCLUDED.item_type,
                title = EXCLUDED.title,
                creators_json = EXCLUDED.creators_json,
                year = EXCLUDED.year,
                date_raw = EXCLUDED.date_raw,
                venue = EXCLUDED.venue,
                doi = EXCLUDED.doi,
                arxiv_id = EXCLUDED.arxiv_id,
                url = EXCLUDED.url,
                abstract = EXCLUDED.abstract,
                cite_key = EXCLUDED.cite_key,
                folder_rel_path = EXCLUDED.folder_rel_path,
                extra = EXCLUDED.extra,
                raw_zotero_json = EXCLUDED.raw_zotero_json,
                starred = EXCLUDED.starred,
                read_status = EXCLUDED.read_status,
                trashed_at = EXCLUDED.trashed_at,
                cover_annotation_key = EXCLUDED.cover_annotation_key,
                primary_attachment_key = EXCLUDED.primary_attachment_key,
                collection_keys = EXCLUDED.collection_keys,
                tags = EXCLUDED.tags,
                created_at = EXCLUDED.created_at,
                updated_at = EXCLUDED.updated_at,
                deleted_at = EXCLUDED.deleted_at,
                updated_by = EXCLUDED.updated_by,
                seq = EXCLUDED.seq;
        END IF;

        IF v_has_attachments THEN
            WITH tombstones AS (
                UPDATE quillore.attachments t
                SET
                    deleted_at = s.deleted_at,
                    updated_at = s.updated_at,
                    updated_by = v_device,
                    seq = s.new_seq
                FROM pg_temp._quillore_sync_push_stage s
                WHERE s.wave = v_wave
                  AND s.entity = 'attachments'
                  AND s.action = 'tombstone'
                  AND t.zotero_key = s.zotero_key
            )
            INSERT INTO quillore.attachments (
                zotero_key, parent_item_key, filename, content_type, rel_path,
                sha256, size_bytes, page_count, remote_backend, remote_object_key,
                remote_provider_id, remote_etag, zotero_link_mode, title, url, linked_path,
                last_read_page, last_read_scale, last_read_zoom_mode, last_read_dest_y, auto_crop,
                updated_at, deleted_at, updated_by, seq
            )
            SELECT
                s.zotero_key,
                COALESCE(p.parent_item_key, CASE WHEN e.zotero_key IS NOT NULL THEN e.parent_item_key ELSE '' END),
                COALESCE(p.filename, CASE WHEN e.zotero_key IS NOT NULL THEN e.filename ELSE '' END),
                COALESCE(p.content_type, 'application/pdf'),
                COALESCE(p.rel_path, CASE WHEN e.zotero_key IS NOT NULL THEN e.rel_path ELSE '' END),
                p.sha256,
                p.size_bytes,
                p.page_count,
                p.remote_backend,
                p.remote_object_key,
                p.remote_provider_id,
                p.remote_etag,
                COALESCE(p.zotero_link_mode, 'linked_url'),
                p.title,
                p.url,
                p.linked_path,
                p.last_read_page,
                p.last_read_scale,
                p.last_read_zoom_mode,
                p.last_read_dest_y,
                p.auto_crop,
                s.updated_at,
                s.deleted_at,
                v_device,
                s.new_seq
            FROM ROWS FROM (
                jsonb_to_recordset(p_mutations) AS (payload JSONB)
            ) WITH ORDINALITY AS raw(payload, ord)
            JOIN LATERAL (
                SELECT s0.zotero_key, s0.updated_at, s0.deleted_at, s0.new_seq, s0.action
                FROM pg_temp._quillore_sync_push_stage s0
                WHERE s0.ord = raw.ord::int
                  AND s0.wave = v_wave
                  AND s0.entity = 'attachments'
                  AND s0.action IN ('insert', 'update')
                LIMIT 1
            ) s ON TRUE
            LEFT JOIN LATERAL (
                SELECT e0.zotero_key, e0.parent_item_key, e0.filename, e0.rel_path
                FROM quillore.attachments e0
                WHERE s.action = 'update' AND e0.zotero_key = s.zotero_key
                LIMIT 1
            ) e ON TRUE
            CROSS JOIN LATERAL jsonb_to_record(
                CASE WHEN jsonb_typeof(raw.payload) = 'object' THEN raw.payload ELSE NULL END
            ) AS p(
                parent_item_key TEXT, filename TEXT, content_type TEXT, rel_path TEXT,
                sha256 TEXT, size_bytes BIGINT, page_count INT, remote_backend TEXT, remote_object_key TEXT,
                remote_provider_id TEXT, remote_etag TEXT, zotero_link_mode TEXT, title TEXT, url TEXT,
                linked_path TEXT, last_read_page INT, last_read_scale DOUBLE PRECISION,
                last_read_zoom_mode TEXT, last_read_dest_y DOUBLE PRECISION, auto_crop BOOLEAN
            )
            ON CONFLICT (zotero_key) DO UPDATE SET
                parent_item_key = EXCLUDED.parent_item_key,
                filename = EXCLUDED.filename,
                content_type = EXCLUDED.content_type,
                rel_path = EXCLUDED.rel_path,
                sha256 = EXCLUDED.sha256,
                size_bytes = EXCLUDED.size_bytes,
                page_count = EXCLUDED.page_count,
                remote_backend = EXCLUDED.remote_backend,
                remote_object_key = EXCLUDED.remote_object_key,
                remote_provider_id = EXCLUDED.remote_provider_id,
                remote_etag = EXCLUDED.remote_etag,
                zotero_link_mode = EXCLUDED.zotero_link_mode,
                title = EXCLUDED.title,
                url = EXCLUDED.url,
                linked_path = EXCLUDED.linked_path,
                last_read_page = EXCLUDED.last_read_page,
                last_read_scale = EXCLUDED.last_read_scale,
                last_read_zoom_mode = EXCLUDED.last_read_zoom_mode,
                last_read_dest_y = EXCLUDED.last_read_dest_y,
                auto_crop = EXCLUDED.auto_crop,
                updated_at = EXCLUDED.updated_at,
                deleted_at = EXCLUDED.deleted_at,
                updated_by = EXCLUDED.updated_by,
                seq = EXCLUDED.seq;
        END IF;

        IF v_has_notes THEN
            WITH tombstones AS (
                UPDATE quillore.notes t
                SET
                    deleted_at = s.deleted_at,
                    updated_at = s.updated_at,
                    updated_by = v_device,
                    seq = s.new_seq
                FROM pg_temp._quillore_sync_push_stage s
                WHERE s.wave = v_wave
                  AND s.entity = 'notes'
                  AND s.action = 'tombstone'
                  AND t.zotero_key = s.zotero_key
            )
            INSERT INTO quillore.notes (
                zotero_key, parent_item_key, title, markdown, html_raw,
                updated_at, deleted_at, updated_by, seq
            )
            SELECT
                s.zotero_key,
                COALESCE(p.parent_item_key, CASE WHEN e.zotero_key IS NOT NULL THEN e.parent_item_key ELSE '' END),
                p.title,
                COALESCE(p.markdown, ''),
                p.html_raw,
                s.updated_at,
                s.deleted_at,
                v_device,
                s.new_seq
            FROM ROWS FROM (
                jsonb_to_recordset(p_mutations) AS (payload JSONB)
            ) WITH ORDINALITY AS raw(payload, ord)
            JOIN LATERAL (
                SELECT s0.zotero_key, s0.updated_at, s0.deleted_at, s0.new_seq, s0.action
                FROM pg_temp._quillore_sync_push_stage s0
                WHERE s0.ord = raw.ord::int
                  AND s0.wave = v_wave
                  AND s0.entity = 'notes'
                  AND s0.action IN ('insert', 'update')
                LIMIT 1
            ) s ON TRUE
            LEFT JOIN LATERAL (
                SELECT e0.zotero_key, e0.parent_item_key, e0.title
                FROM quillore.notes e0
                WHERE s.action = 'update' AND e0.zotero_key = s.zotero_key
                LIMIT 1
            ) e ON TRUE
            CROSS JOIN LATERAL jsonb_to_record(
                CASE WHEN jsonb_typeof(raw.payload) = 'object' THEN raw.payload ELSE NULL END
            ) AS p(parent_item_key TEXT, title TEXT, markdown TEXT, html_raw TEXT)
            ON CONFLICT (zotero_key) DO UPDATE SET
                parent_item_key = EXCLUDED.parent_item_key,
                title = EXCLUDED.title,
                markdown = EXCLUDED.markdown,
                html_raw = EXCLUDED.html_raw,
                updated_at = EXCLUDED.updated_at,
                deleted_at = EXCLUDED.deleted_at,
                updated_by = EXCLUDED.updated_by,
                seq = EXCLUDED.seq;
        END IF;

        IF v_has_annotations THEN
            WITH tombstones AS (
                UPDATE quillore.annotations t
                SET
                    deleted_at = s.deleted_at,
                    updated_at = s.updated_at,
                    updated_by = v_device,
                    seq = s.new_seq
                FROM pg_temp._quillore_sync_push_stage s
                WHERE s.wave = v_wave
                  AND s.entity = 'annotations'
                  AND s.action = 'tombstone'
                  AND t.zotero_key = s.zotero_key
            )
            INSERT INTO quillore.annotations (
                zotero_key, attachment_key, parent_item_key, annotation_type, color,
                page_index, text, comment, position_json, sort_index,
                updated_at, deleted_at, updated_by, seq
            )
            SELECT
                s.zotero_key,
                COALESCE(p.attachment_key, CASE WHEN e.zotero_key IS NOT NULL THEN e.attachment_key ELSE '' END),
                COALESCE(p.parent_item_key, CASE WHEN e.zotero_key IS NOT NULL THEN e.parent_item_key ELSE '' END),
                COALESCE(p.annotation_type, CASE WHEN e.zotero_key IS NOT NULL THEN e.annotation_type ELSE 'highlight' END),
                COALESCE(p.color, '#ffd400'),
                COALESCE(p.page_index, 0),
                p.text,
                p.comment,
                COALESCE(p.position_json, '{}'::jsonb),
                p.sort_index,
                s.updated_at,
                s.deleted_at,
                v_device,
                s.new_seq
            FROM ROWS FROM (
                jsonb_to_recordset(p_mutations) AS (payload JSONB)
            ) WITH ORDINALITY AS raw(payload, ord)
            JOIN LATERAL (
                SELECT s0.zotero_key, s0.updated_at, s0.deleted_at, s0.new_seq, s0.action
                FROM pg_temp._quillore_sync_push_stage s0
                WHERE s0.ord = raw.ord::int
                  AND s0.wave = v_wave
                  AND s0.entity = 'annotations'
                  AND s0.action IN ('insert', 'update')
                LIMIT 1
            ) s ON TRUE
            LEFT JOIN LATERAL (
                SELECT e0.zotero_key, e0.attachment_key, e0.parent_item_key, e0.annotation_type
                FROM quillore.annotations e0
                WHERE s.action = 'update' AND e0.zotero_key = s.zotero_key
                LIMIT 1
            ) e ON TRUE
            CROSS JOIN LATERAL jsonb_to_record(
                CASE WHEN jsonb_typeof(raw.payload) = 'object' THEN raw.payload ELSE NULL END
            ) AS p(
                attachment_key TEXT, parent_item_key TEXT, annotation_type TEXT, color TEXT,
                page_index INT, text TEXT, comment TEXT, position_json JSONB, sort_index TEXT
            )
            ON CONFLICT (zotero_key) DO UPDATE SET
                attachment_key = EXCLUDED.attachment_key,
                parent_item_key = EXCLUDED.parent_item_key,
                annotation_type = EXCLUDED.annotation_type,
                color = EXCLUDED.color,
                page_index = EXCLUDED.page_index,
                text = EXCLUDED.text,
                comment = EXCLUDED.comment,
                position_json = EXCLUDED.position_json,
                sort_index = EXCLUDED.sort_index,
                updated_at = EXCLUDED.updated_at,
                deleted_at = EXCLUDED.deleted_at,
                updated_by = EXCLUDED.updated_by,
                seq = EXCLUDED.seq;
        END IF;
    END LOOP;

    SELECT
        COALESCE(
            jsonb_agg(
                jsonb_build_object('entity', entity, 'key', zotero_key, 'seq', new_seq)
                ORDER BY ord
            ) FILTER (WHERE action <> 'conflict'),
            '[]'::jsonb
        ),
        COALESCE(
            jsonb_agg(
                jsonb_build_object('entity', entity, 'key', zotero_key, 'reason', 'stale_update', 'serverRow', server_row)
                ORDER BY ord
            ) FILTER (WHERE action = 'conflict'),
            '[]'::jsonb
        ),
        MAX(new_seq) FILTER (WHERE action <> 'conflict')
    INTO v_applied, v_conflicts, v_max_applied_seq
    FROM pg_temp._quillore_sync_push_stage;

    v_server_seq := COALESCE(v_max_applied_seq, quillore.current_sync_seq());

    RETURN jsonb_build_object(
        'schemaVersion', 1,
        'serverSeq', v_server_seq,
        'applied', v_applied,
        'conflicts', v_conflicts
    );
END;
$$;
REVOKE ALL ON FUNCTION api.sync_push(TEXT, JSONB) FROM PUBLIC;
REVOKE ALL ON FUNCTION api.sync_push(TEXT, JSONB) FROM quillore_anon;
GRANT EXECUTE ON FUNCTION api.sync_push(TEXT, JSONB) TO quillore_api;
