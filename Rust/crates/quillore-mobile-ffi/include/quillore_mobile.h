#ifndef QUILLORE_MOBILE_H
#define QUILLORE_MOBILE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Opaque read-only mobile reader handle. */
typedef struct QuilloreMobileHandle QuilloreMobileHandle;

/* Opens (or initializes) a local read-only reader cache at vault_path with PDF cache at cache_dir.
 * Returns NULL on failure. Caller must close with quillore_mobile_close(). */
QuilloreMobileHandle *quillore_mobile_open_readonly(const char *vault_path, const char *cache_dir);

/* Pulls remote metadata snapshot into the mobile cache (read-only: never pushes local writes).
 * remote_root_or_config_json may be a filesystem path or JSON {"localRoot": "..."}.
 * Returns a heap-allocated JSON string; caller must free with quillore_mobile_free_string(). */
char *quillore_mobile_sync_pull(QuilloreMobileHandle *handle, const char *remote_root_or_config_json);

/* Fetches/caches the primary PDF blob for item_key into cache_dir on demand.
 * Returns JSON {"ok": true, "path": "..."} or {"ok": false, "error": "..."}. */
char *quillore_mobile_fetch_pdf_blob(QuilloreMobileHandle *handle, const char *item_key);

/* Lists items matching optional query_json (e.g. {"collectionKey": "...", "tag": "...", "limit": 50}). */
char *quillore_mobile_list_items(QuilloreMobileHandle *handle, const char *query_json);

/* Returns full item metadata, notes, attachments, and annotations (including normalized [0,1] top-left rects). */
char *quillore_mobile_get_item_detail(QuilloreMobileHandle *handle, const char *item_key);

/* Runs FTS5/hybrid search and returns JSON array of hits. */
char *quillore_mobile_search(QuilloreMobileHandle *handle, const char *query, uint32_t limit);

/* Frees any string returned by quillore_mobile_* functions. Safe to call with NULL. */
void quillore_mobile_free_string(char *ptr);

/* Closes and frees the opaque handle. Safe to call with NULL. */
void quillore_mobile_close(QuilloreMobileHandle *handle);

#ifdef __cplusplus
}
#endif

#endif /* QUILLORE_MOBILE_H */
