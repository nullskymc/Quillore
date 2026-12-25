-- Quillore SyncServer Multi-User Migration (v1 -> v2)
-- Adds strict per-user isolation keyed by JWT `sub` (e.g. `google:<permissionId>`).
-- Safe to run on an existing v1 database (preserves existing rows under 'quillore-owner').

BEGIN;

-- 1. Add user_id column with temporary backfill default
ALTER TABLE quillore.collections ADD COLUMN IF NOT EXISTS user_id TEXT NOT NULL DEFAULT 'quillore-owner';
ALTER TABLE quillore.items       ADD COLUMN IF NOT EXISTS user_id TEXT NOT NULL DEFAULT 'quillore-owner';
ALTER TABLE quillore.attachments ADD COLUMN IF NOT EXISTS user_id TEXT NOT NULL DEFAULT 'quillore-owner';
ALTER TABLE quillore.notes       ADD COLUMN IF NOT EXISTS user_id TEXT NOT NULL DEFAULT 'quillore-owner';
ALTER TABLE quillore.annotations ADD COLUMN IF NOT EXISTS user_id TEXT NOT NULL DEFAULT 'quillore-owner';

-- 2. Upgrade primary keys to composite (user_id, zotero_key)
ALTER TABLE quillore.collections DROP CONSTRAINT IF EXISTS collections_pkey;
ALTER TABLE quillore.collections ADD PRIMARY KEY (user_id, zotero_key);

ALTER TABLE quillore.items DROP CONSTRAINT IF EXISTS items_pkey;
ALTER TABLE quillore.items ADD PRIMARY KEY (user_id, zotero_key);

ALTER TABLE quillore.attachments DROP CONSTRAINT IF EXISTS attachments_pkey;
ALTER TABLE quillore.attachments ADD PRIMARY KEY (user_id, zotero_key);

ALTER TABLE quillore.notes DROP CONSTRAINT IF EXISTS notes_pkey;
ALTER TABLE quillore.notes ADD PRIMARY KEY (user_id, zotero_key);

ALTER TABLE quillore.annotations DROP CONSTRAINT IF EXISTS annotations_pkey;
ALTER TABLE quillore.annotations ADD PRIMARY KEY (user_id, zotero_key);

-- 3. Drop temporary backfill defaults so future inserts must supply user_id
ALTER TABLE quillore.collections ALTER COLUMN user_id DROP DEFAULT;
ALTER TABLE quillore.items       ALTER COLUMN user_id DROP DEFAULT;
ALTER TABLE quillore.attachments ALTER COLUMN user_id DROP DEFAULT;
ALTER TABLE quillore.notes       ALTER COLUMN user_id DROP DEFAULT;
ALTER TABLE quillore.annotations ALTER COLUMN user_id DROP DEFAULT;

-- 4. Upgrade indexes to covering composite (user_id, seq) INCLUDE (zotero_key)
DROP INDEX IF EXISTS quillore.idx_collections_seq;
DROP INDEX IF EXISTS quillore.idx_items_seq;
DROP INDEX IF EXISTS quillore.idx_attachments_seq;
DROP INDEX IF EXISTS quillore.idx_notes_seq;
DROP INDEX IF EXISTS quillore.idx_annotations_seq;

DROP INDEX IF EXISTS quillore.idx_collections_user_seq;
DROP INDEX IF EXISTS quillore.idx_items_user_seq;
DROP INDEX IF EXISTS quillore.idx_attachments_user_seq;
DROP INDEX IF EXISTS quillore.idx_notes_user_seq;
DROP INDEX IF EXISTS quillore.idx_annotations_user_seq;

CREATE INDEX IF NOT EXISTS idx_collections_user_seq ON quillore.collections(user_id, seq) INCLUDE (zotero_key);
CREATE INDEX IF NOT EXISTS idx_items_user_seq       ON quillore.items(user_id, seq)       INCLUDE (zotero_key);
CREATE INDEX IF NOT EXISTS idx_attachments_user_seq ON quillore.attachments(user_id, seq) INCLUDE (zotero_key);
CREATE INDEX IF NOT EXISTS idx_notes_user_seq       ON quillore.notes(user_id, seq)       INCLUDE (zotero_key);
CREATE INDEX IF NOT EXISTS idx_annotations_user_seq ON quillore.annotations(user_id, seq) INCLUDE (zotero_key);

-- 5. JWT claim helpers
CREATE OR REPLACE FUNCTION quillore.current_user_id()
RETURNS TEXT
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = quillore, pg_temp
AS $$
DECLARE
    v_claims_raw TEXT;
    v_sub TEXT;
BEGIN
    v_claims_raw := current_setting('request.jwt.claims', true);
    IF v_claims_raw IS NULL OR v_claims_raw = '' THEN
        RAISE EXCEPTION 'missing JWT claims' USING ERRCODE = '42501';
    END IF;
    v_sub := NULLIF(trim((v_claims_raw::jsonb)->>'sub'), '');
    IF v_sub IS NULL THEN
        RAISE EXCEPTION 'missing JWT sub claim' USING ERRCODE = '42501';
    END IF;
    RETURN v_sub;
END;
$$;
REVOKE ALL ON FUNCTION quillore.current_user_id() FROM PUBLIC;

CREATE OR REPLACE FUNCTION quillore.user_latest_seq(p_user_id TEXT)
RETURNS BIGINT
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = quillore, pg_temp
AS $$
    SELECT GREATEST(
        COALESCE((SELECT MAX(seq) FROM quillore.collections WHERE user_id = p_user_id), 0),
        COALESCE((SELECT MAX(seq) FROM quillore.items       WHERE user_id = p_user_id), 0),
        COALESCE((SELECT MAX(seq) FROM quillore.attachments WHERE user_id = p_user_id), 0),
        COALESCE((SELECT MAX(seq) FROM quillore.notes       WHERE user_id = p_user_id), 0),
        COALESCE((SELECT MAX(seq) FROM quillore.annotations WHERE user_id = p_user_id), 0)
    );
$$;
REVOKE ALL ON FUNCTION quillore.user_latest_seq(TEXT) FROM PUBLIC;

-- 6. RPC 1: sync_status() (per-user)
CREATE OR REPLACE FUNCTION api.sync_status()
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = quillore, pg_temp
AS $$
DECLARE
    v_uid TEXT := quillore.current_user_id();
BEGIN
    RETURN jsonb_build_object(
        'schemaVersion', 2,
        'userId', v_uid,
        'latestSeq', quillore.user_latest_seq(v_uid),
        'serverTimeMs', FLOOR(EXTRACT(EPOCH FROM clock_timestamp()) * 1000)::bigint
    );
END;
$$;
REVOKE ALL ON FUNCTION api.sync_status() FROM PUBLIC;
REVOKE ALL ON FUNCTION api.sync_status() FROM quillore_anon;
GRANT EXECUTE ON FUNCTION api.sync_status() TO quillore_api;

-- 7. RPC 2: sync_pull(p_since_seq, p_limit) (strictly filtered by user_id)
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
    v_uid TEXT := quillore.current_user_id();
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
         WHERE c.user_id = v_uid AND c.seq > v_since
         ORDER BY c.seq ASC
         LIMIT v_limit + 1)
        UNION ALL
        (SELECT 'items'::text       AS entity, i.seq, i.zotero_key
         FROM quillore.items i
         WHERE i.user_id = v_uid AND i.seq > v_since
         ORDER BY i.seq ASC
         LIMIT v_limit + 1)
        UNION ALL
        (SELECT 'attachments'::text AS entity, a.seq, a.zotero_key
         FROM quillore.attachments a
         WHERE a.user_id = v_uid AND a.seq > v_since
         ORDER BY a.seq ASC
         LIMIT v_limit + 1)
        UNION ALL
        (SELECT 'notes'::text       AS entity, n.seq, n.zotero_key
         FROM quillore.notes n
         WHERE n.user_id = v_uid AND n.seq > v_since
         ORDER BY n.seq ASC
         LIMIT v_limit + 1)
        UNION ALL
        (SELECT 'annotations'::text AS entity, an.seq, an.zotero_key
         FROM quillore.annotations an
         WHERE an.user_id = v_uid AND an.seq > v_since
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
            SELECT jsonb_agg(to_jsonb(c) - 'user_id' ORDER BY wk.seq ASC)
            FROM (
                SELECT w.seq, w.zotero_key
                FROM winning w
                WHERE w.entity = 'collections'
                ORDER BY w.seq ASC
                OFFSET 0
            ) wk
            JOIN quillore.collections c
              ON c.user_id = v_uid AND c.zotero_key = wk.zotero_key
        ), '[]'::jsonb),
        COALESCE((
            SELECT jsonb_agg(to_jsonb(i) - 'user_id' ORDER BY wk.seq ASC)
            FROM (
                SELECT w.seq, w.zotero_key
                FROM winning w
                WHERE w.entity = 'items'
                ORDER BY w.seq ASC
                OFFSET 0
            ) wk
            JOIN quillore.items i
              ON i.user_id = v_uid AND i.zotero_key = wk.zotero_key
        ), '[]'::jsonb),
        COALESCE((
            SELECT jsonb_agg(to_jsonb(a) - 'user_id' ORDER BY wk.seq ASC)
            FROM (
                SELECT w.seq, w.zotero_key
                FROM winning w
                WHERE w.entity = 'attachments'
                ORDER BY w.seq ASC
                OFFSET 0
            ) wk
            JOIN quillore.attachments a
              ON a.user_id = v_uid AND a.zotero_key = wk.zotero_key
        ), '[]'::jsonb),
        COALESCE((
            SELECT jsonb_agg(to_jsonb(n) - 'user_id' ORDER BY wk.seq ASC)
            FROM (
                SELECT w.seq, w.zotero_key
                FROM winning w
                WHERE w.entity = 'notes'
                ORDER BY w.seq ASC
                OFFSET 0
            ) wk
            JOIN quillore.notes n
              ON n.user_id = v_uid AND n.zotero_key = wk.zotero_key
        ), '[]'::jsonb),
        COALESCE((
            SELECT jsonb_agg(to_jsonb(an) - 'user_id' ORDER BY wk.seq ASC)
            FROM (
                SELECT w.seq, w.zotero_key
                FROM winning w
                WHERE w.entity = 'annotations'
                ORDER BY w.seq ASC
                OFFSET 0
            ) wk
            JOIN quillore.annotations an
              ON an.user_id = v_uid AND an.zotero_key = wk.zotero_key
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
        'schemaVersion', 2,
        'userId', v_uid,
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

-- 8. RPC 3: sync_push(p_device_id, p_mutations) (strictly scoped to user_id)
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
    v_uid TEXT := quillore.current_user_id();
    v_device TEXT := COALESCE(NULLIF(trim(p_device_id), ''), 'unknown');
    v_mut JSONB;
    v_entity TEXT;
    v_key TEXT;
    v_base_seq BIGINT;
    v_updated_at BIGINT;
    v_deleted_at BIGINT;
    v_payload JSONB;
    v_has_payload BOOLEAN;
    v_seq BIGINT;
    v_applied JSONB[] := ARRAY[]::JSONB[];
    v_conflicts JSONB[] := ARRAY[]::JSONB[];

    v_existing_seq BIGINT;
    v_existing_updated_at BIGINT;
    v_col_name TEXT;
    v_item_type TEXT;
    v_item_title TEXT;
    v_item_folder_rel_path TEXT;
    v_parent_item_key TEXT;
    v_att_filename TEXT;
    v_att_rel_path TEXT;
    v_ann_attachment_key TEXT;
    v_ann_type TEXT;
    v_server_row JSONB;
    v_found BOOLEAN;
BEGIN
    IF p_mutations IS NULL OR jsonb_typeof(p_mutations) <> 'array' THEN
        RAISE EXCEPTION 'p_mutations must be a JSON array' USING ERRCODE = '22023';
    END IF;

    FOR v_mut IN SELECT value FROM jsonb_array_elements(p_mutations)
    LOOP
        v_entity := v_mut->>'entity';
        v_key := v_mut->>'key';
        v_base_seq := COALESCE((v_mut->>'baseSeq')::bigint, 0);
        v_updated_at := COALESCE((v_mut->>'updatedAt')::bigint, FLOOR(EXTRACT(EPOCH FROM clock_timestamp()) * 1000)::bigint);
        IF v_mut ? 'deletedAt' AND jsonb_typeof(v_mut->'deletedAt') = 'number' THEN
            v_deleted_at := (v_mut->>'deletedAt')::bigint;
        ELSE
            v_deleted_at := NULL;
        END IF;
        v_payload := v_mut->'payload';
        v_has_payload := (v_payload IS NOT NULL AND jsonb_typeof(v_payload) = 'object' AND v_payload <> '{}'::jsonb);

        IF v_key IS NULL OR v_key = '' THEN
            RAISE EXCEPTION 'mutation missing key for entity %', v_entity USING ERRCODE = '22023';
        END IF;

        CASE v_entity
            WHEN 'collections' THEN
                SELECT seq, updated_at, name
                INTO v_existing_seq, v_existing_updated_at, v_col_name
                FROM quillore.collections
                WHERE user_id = v_uid AND zotero_key = v_key
                FOR UPDATE;
                v_found := FOUND;
                IF v_found AND v_existing_seq > v_base_seq AND v_existing_updated_at > v_updated_at THEN
                    SELECT to_jsonb(t) - 'user_id' INTO v_server_row
                    FROM quillore.collections t
                    WHERE t.user_id = v_uid AND t.zotero_key = v_key;
                    v_conflicts := array_append(v_conflicts, jsonb_build_object(
                        'entity', v_entity, 'key', v_key, 'reason', 'stale_update', 'serverRow', v_server_row
                    ));
                    CONTINUE;
                END IF;
                v_seq := nextval('quillore.sync_seq');
                IF v_found AND NOT v_has_payload AND v_deleted_at IS NOT NULL THEN
                    UPDATE quillore.collections
                    SET deleted_at = v_deleted_at, updated_at = v_updated_at, updated_by = v_device, seq = v_seq
                    WHERE user_id = v_uid AND zotero_key = v_key;
                ELSE
                    INSERT INTO quillore.collections (user_id, zotero_key, parent_key, name, updated_at, deleted_at, updated_by, seq)
                    VALUES (
                        v_uid,
                        v_key,
                        v_payload->>'parent_key',
                        COALESCE(v_payload->>'name', CASE WHEN v_found THEN v_col_name ELSE '' END),
                        v_updated_at,
                        v_deleted_at,
                        v_device,
                        v_seq
                    )
                    ON CONFLICT (user_id, zotero_key) DO UPDATE SET
                        parent_key = EXCLUDED.parent_key,
                        name = EXCLUDED.name,
                        updated_at = EXCLUDED.updated_at,
                        deleted_at = EXCLUDED.deleted_at,
                        updated_by = EXCLUDED.updated_by,
                        seq = EXCLUDED.seq;
                END IF;

            WHEN 'items' THEN
                SELECT seq, updated_at, item_type, title, folder_rel_path
                INTO v_existing_seq, v_existing_updated_at, v_item_type, v_item_title, v_item_folder_rel_path
                FROM quillore.items
                WHERE user_id = v_uid AND zotero_key = v_key
                FOR UPDATE;
                v_found := FOUND;
                IF v_found AND v_existing_seq > v_base_seq AND v_existing_updated_at > v_updated_at THEN
                    SELECT to_jsonb(t) - 'user_id' INTO v_server_row
                    FROM quillore.items t
                    WHERE t.user_id = v_uid AND t.zotero_key = v_key;
                    v_conflicts := array_append(v_conflicts, jsonb_build_object(
                        'entity', v_entity, 'key', v_key, 'reason', 'stale_update', 'serverRow', v_server_row
                    ));
                    CONTINUE;
                END IF;
                v_seq := nextval('quillore.sync_seq');
                IF v_found AND NOT v_has_payload AND v_deleted_at IS NOT NULL THEN
                    UPDATE quillore.items
                    SET deleted_at = v_deleted_at, updated_at = v_updated_at, updated_by = v_device, seq = v_seq
                    WHERE user_id = v_uid AND zotero_key = v_key;
                ELSE
                    INSERT INTO quillore.items (
                        user_id, zotero_key, item_type, title, creators_json, year, date_raw, venue, doi, arxiv_id,
                        url, abstract, cite_key, folder_rel_path, extra, raw_zotero_json,
                        starred, read_status, trashed_at, cover_annotation_key, primary_attachment_key,
                        collection_keys, tags, created_at, updated_at, deleted_at, updated_by, seq
                    )
                    VALUES (
                        v_uid,
                        v_key,
                        COALESCE(v_payload->>'item_type', CASE WHEN v_found THEN v_item_type ELSE 'journalArticle' END),
                        COALESCE(v_payload->>'title', CASE WHEN v_found THEN v_item_title ELSE '' END),
                        CASE WHEN jsonb_typeof(v_payload->'creators_json') = 'array' THEN v_payload->'creators_json' ELSE '[]'::jsonb END,
                        (v_payload->>'year')::int,
                        v_payload->>'date_raw',
                        v_payload->>'venue',
                        v_payload->>'doi',
                        v_payload->>'arxiv_id',
                        v_payload->>'url',
                        v_payload->>'abstract',
                        v_payload->>'cite_key',
                        COALESCE(v_payload->>'folder_rel_path', CASE WHEN v_found THEN v_item_folder_rel_path ELSE '' END),
                        v_payload->>'extra',
                        CASE WHEN jsonb_typeof(v_payload->'raw_zotero_json') = 'object' THEN v_payload->'raw_zotero_json' ELSE '{}'::jsonb END,
                        COALESCE((v_payload->>'starred')::boolean, FALSE),
                        v_payload->>'read_status',
                        (v_payload->>'trashed_at')::bigint,
                        v_payload->>'cover_annotation_key',
                        v_payload->>'primary_attachment_key',
                        CASE WHEN jsonb_typeof(v_payload->'collection_keys') = 'array' THEN v_payload->'collection_keys' ELSE '[]'::jsonb END,
                        CASE WHEN jsonb_typeof(v_payload->'tags') = 'array' THEN v_payload->'tags' ELSE '[]'::jsonb END,
                        COALESCE((v_payload->>'created_at')::bigint, v_updated_at),
                        v_updated_at,
                        v_deleted_at,
                        v_device,
                        v_seq
                    )
                    ON CONFLICT (user_id, zotero_key) DO UPDATE SET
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

            WHEN 'attachments' THEN
                SELECT seq, updated_at, parent_item_key, filename, rel_path
                INTO v_existing_seq, v_existing_updated_at, v_parent_item_key, v_att_filename, v_att_rel_path
                FROM quillore.attachments
                WHERE user_id = v_uid AND zotero_key = v_key
                FOR UPDATE;
                v_found := FOUND;
                IF v_found AND v_existing_seq > v_base_seq AND v_existing_updated_at > v_updated_at THEN
                    SELECT to_jsonb(t) - 'user_id' INTO v_server_row
                    FROM quillore.attachments t
                    WHERE t.user_id = v_uid AND t.zotero_key = v_key;
                    v_conflicts := array_append(v_conflicts, jsonb_build_object(
                        'entity', v_entity, 'key', v_key, 'reason', 'stale_update', 'serverRow', v_server_row
                    ));
                    CONTINUE;
                END IF;
                v_seq := nextval('quillore.sync_seq');
                IF v_found AND NOT v_has_payload AND v_deleted_at IS NOT NULL THEN
                    UPDATE quillore.attachments
                    SET deleted_at = v_deleted_at, updated_at = v_updated_at, updated_by = v_device, seq = v_seq
                    WHERE user_id = v_uid AND zotero_key = v_key;
                ELSE
                    INSERT INTO quillore.attachments (
                        user_id, zotero_key, parent_item_key, filename, content_type, rel_path,
                        sha256, size_bytes, page_count, remote_backend, remote_object_key,
                        remote_provider_id, remote_etag, zotero_link_mode, title, url, linked_path,
                        last_read_page, last_read_scale, last_read_zoom_mode, last_read_dest_y, auto_crop,
                        updated_at, deleted_at, updated_by, seq
                    )
                    VALUES (
                        v_uid,
                        v_key,
                        COALESCE(v_payload->>'parent_item_key', CASE WHEN v_found THEN v_parent_item_key ELSE '' END),
                        COALESCE(v_payload->>'filename', CASE WHEN v_found THEN v_att_filename ELSE '' END),
                        COALESCE(v_payload->>'content_type', 'application/pdf'),
                        COALESCE(v_payload->>'rel_path', CASE WHEN v_found THEN v_att_rel_path ELSE '' END),
                        v_payload->>'sha256',
                        (v_payload->>'size_bytes')::bigint,
                        (v_payload->>'page_count')::int,
                        v_payload->>'remote_backend',
                        v_payload->>'remote_object_key',
                        v_payload->>'remote_provider_id',
                        v_payload->>'remote_etag',
                        COALESCE(v_payload->>'zotero_link_mode', 'linked_url'),
                        v_payload->>'title',
                        v_payload->>'url',
                        v_payload->>'linked_path',
                        (v_payload->>'last_read_page')::int,
                        (v_payload->>'last_read_scale')::double precision,
                        v_payload->>'last_read_zoom_mode',
                        (v_payload->>'last_read_dest_y')::double precision,
                        (v_payload->>'auto_crop')::boolean,
                        v_updated_at,
                        v_deleted_at,
                        v_device,
                        v_seq
                    )
                    ON CONFLICT (user_id, zotero_key) DO UPDATE SET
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

            WHEN 'notes' THEN
                SELECT seq, updated_at, parent_item_key
                INTO v_existing_seq, v_existing_updated_at, v_parent_item_key
                FROM quillore.notes
                WHERE user_id = v_uid AND zotero_key = v_key
                FOR UPDATE;
                v_found := FOUND;
                IF v_found AND v_existing_seq > v_base_seq AND v_existing_updated_at > v_updated_at THEN
                    SELECT to_jsonb(t) - 'user_id' INTO v_server_row
                    FROM quillore.notes t
                    WHERE t.user_id = v_uid AND t.zotero_key = v_key;
                    v_conflicts := array_append(v_conflicts, jsonb_build_object(
                        'entity', v_entity, 'key', v_key, 'reason', 'stale_update', 'serverRow', v_server_row
                    ));
                    CONTINUE;
                END IF;
                v_seq := nextval('quillore.sync_seq');
                IF v_found AND NOT v_has_payload AND v_deleted_at IS NOT NULL THEN
                    UPDATE quillore.notes
                    SET deleted_at = v_deleted_at, updated_at = v_updated_at, updated_by = v_device, seq = v_seq
                    WHERE user_id = v_uid AND zotero_key = v_key;
                ELSE
                    INSERT INTO quillore.notes (
                        user_id, zotero_key, parent_item_key, title, markdown, html_raw,
                        updated_at, deleted_at, updated_by, seq
                    )
                    VALUES (
                        v_uid,
                        v_key,
                        COALESCE(v_payload->>'parent_item_key', CASE WHEN v_found THEN v_parent_item_key ELSE '' END),
                        v_payload->>'title',
                        COALESCE(v_payload->>'markdown', ''),
                        v_payload->>'html_raw',
                        v_updated_at,
                        v_deleted_at,
                        v_device,
                        v_seq
                    )
                    ON CONFLICT (user_id, zotero_key) DO UPDATE SET
                        parent_item_key = EXCLUDED.parent_item_key,
                        title = EXCLUDED.title,
                        markdown = EXCLUDED.markdown,
                        html_raw = EXCLUDED.html_raw,
                        updated_at = EXCLUDED.updated_at,
                        deleted_at = EXCLUDED.deleted_at,
                        updated_by = EXCLUDED.updated_by,
                        seq = EXCLUDED.seq;
                END IF;

            WHEN 'annotations' THEN
                SELECT seq, updated_at, attachment_key, parent_item_key, annotation_type
                INTO v_existing_seq, v_existing_updated_at, v_ann_attachment_key, v_parent_item_key, v_ann_type
                FROM quillore.annotations
                WHERE user_id = v_uid AND zotero_key = v_key
                FOR UPDATE;
                v_found := FOUND;
                IF v_found AND v_existing_seq > v_base_seq AND v_existing_updated_at > v_updated_at THEN
                    SELECT to_jsonb(t) - 'user_id' INTO v_server_row
                    FROM quillore.annotations t
                    WHERE t.user_id = v_uid AND t.zotero_key = v_key;
                    v_conflicts := array_append(v_conflicts, jsonb_build_object(
                        'entity', v_entity, 'key', v_key, 'reason', 'stale_update', 'serverRow', v_server_row
                    ));
                    CONTINUE;
                END IF;
                v_seq := nextval('quillore.sync_seq');
                IF v_found AND NOT v_has_payload AND v_deleted_at IS NOT NULL THEN
                    UPDATE quillore.annotations
                    SET deleted_at = v_deleted_at, updated_at = v_updated_at, updated_by = v_device, seq = v_seq
                    WHERE user_id = v_uid AND zotero_key = v_key;
                ELSE
                    INSERT INTO quillore.annotations (
                        user_id, zotero_key, attachment_key, parent_item_key, annotation_type, color,
                        page_index, text, comment, position_json, sort_index,
                        updated_at, deleted_at, updated_by, seq
                    )
                    VALUES (
                        v_uid,
                        v_key,
                        COALESCE(v_payload->>'attachment_key', CASE WHEN v_found THEN v_ann_attachment_key ELSE '' END),
                        COALESCE(v_payload->>'parent_item_key', CASE WHEN v_found THEN v_parent_item_key ELSE '' END),
                        COALESCE(v_payload->>'annotation_type', CASE WHEN v_found THEN v_ann_type ELSE 'highlight' END),
                        COALESCE(v_payload->>'color', '#ffd400'),
                        COALESCE((v_payload->>'page_index')::int, 0),
                        v_payload->>'text',
                        v_payload->>'comment',
                        COALESCE(v_payload->'position_json', '{}'::jsonb),
                        v_payload->>'sort_index',
                        v_updated_at,
                        v_deleted_at,
                        v_device,
                        v_seq
                    )
                    ON CONFLICT (user_id, zotero_key) DO UPDATE SET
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

            ELSE
                RAISE EXCEPTION 'Unknown entity: %', v_entity USING ERRCODE = '22023';
        END CASE;

        v_applied := array_append(v_applied, jsonb_build_object(
            'entity', v_entity,
            'key', v_key,
            'seq', v_seq
        ));
    END LOOP;

    RETURN jsonb_build_object(
        'schemaVersion', 2,
        'userId', v_uid,
        'serverSeq', quillore.user_latest_seq(v_uid),
        'applied', to_jsonb(v_applied),
        'conflicts', to_jsonb(v_conflicts)
    );
END;
$$;
REVOKE ALL ON FUNCTION api.sync_push(TEXT, JSONB) FROM PUBLIC;
REVOKE ALL ON FUNCTION api.sync_push(TEXT, JSONB) FROM quillore_anon;
GRANT EXECUTE ON FUNCTION api.sync_push(TEXT, JSONB) TO quillore_api;

COMMIT;
