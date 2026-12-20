package site.nullskymc.quillore.mobile

import com.sun.jna.Library
import com.sun.jna.Native
import com.sun.jna.Pointer

/**
 * JNA binding matching Rust/crates/quillore-mobile-ffi/include/quillore_mobile.h.
 */
interface QuilloreCLib : Library {
    fun quillore_mobile_open_readonly(vaultPath: String, cacheDir: String): Pointer?
    fun quillore_mobile_sync_pull(handle: Pointer, remoteConfigJson: String): Pointer?
    fun quillore_mobile_fetch_pdf_blob(handle: Pointer, itemKey: String): Pointer?
    fun quillore_mobile_list_items(handle: Pointer, queryJson: String): Pointer?
    fun quillore_mobile_get_item_detail(handle: Pointer, itemKey: String): Pointer?
    fun quillore_mobile_search(handle: Pointer, query: String, limit: Int): Pointer?
    fun quillore_mobile_free_string(ptr: Pointer?)
    fun quillore_mobile_close(handle: Pointer?)

    companion object {
        val INSTANCE: QuilloreCLib by lazy {
            Native.load("quillore_mobile_ffi", QuilloreCLib::class.java)
        }
    }
}

class QuilloreNative(vaultPath: String, cacheDir: String) : AutoCloseable {
    private var handle: Pointer? = QuilloreCLib.INSTANCE.quillore_mobile_open_readonly(vaultPath, cacheDir)

    private fun takeString(ptr: Pointer?): String {
        if (ptr == null) return "{\"ok\":false}"
        return try {
            ptr.getString(0, "UTF-8")
        } finally {
            QuilloreCLib.INSTANCE.quillore_mobile_free_string(ptr)
        }
    }

    fun syncPull(remoteConfigJson: String): String =
        handle?.let { takeString(QuilloreCLib.INSTANCE.quillore_mobile_sync_pull(it, remoteConfigJson)) } ?: "{\"ok\":false}"

    fun listItems(queryJson: String = "{}"): String =
        handle?.let { takeString(QuilloreCLib.INSTANCE.quillore_mobile_list_items(it, queryJson)) } ?: "{\"ok\":false}"

    fun search(query: String, limit: Int = 30): String =
        handle?.let { takeString(QuilloreCLib.INSTANCE.quillore_mobile_search(it, query, limit)) } ?: "{\"ok\":false}"

    fun getItemDetail(itemKey: String): String =
        handle?.let { takeString(QuilloreCLib.INSTANCE.quillore_mobile_get_item_detail(it, itemKey)) } ?: "{\"ok\":false}"

    fun fetchPdfBlob(itemKey: String): String =
        handle?.let { takeString(QuilloreCLib.INSTANCE.quillore_mobile_fetch_pdf_blob(it, itemKey)) } ?: "{\"ok\":false}"

    override fun close() {
        handle?.let { QuilloreCLib.INSTANCE.quillore_mobile_close(it) }
        handle = null
    }
}
