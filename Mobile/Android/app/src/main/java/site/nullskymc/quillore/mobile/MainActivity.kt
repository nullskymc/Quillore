package site.nullskymc.quillore.mobile

import android.graphics.Bitmap
import android.graphics.pdf.PdfRenderer
import android.os.Bundle
import android.os.ParcelFileDescriptor
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.unit.dp
import org.json.JSONObject
import java.io.File

data class PaperRow(val key: String, val title: String, val venue: String, val year: String)

class MainActivity : ComponentActivity() {
    private lateinit var nativeBridge: QuilloreNative

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        val vaultDir = File(filesDir, "QuilloreVault").apply { mkdirs() }
        val cacheDir = File(cacheDir, "PdfCache").apply { mkdirs() }
        nativeBridge = QuilloreNative(vaultDir.absolutePath, cacheDir.absolutePath)

        setContent {
            MaterialTheme {
                QuilloreMobileScreen(nativeBridge)
            }
        }
    }

    override fun onDestroy() {
        nativeBridge.close()
        super.onDestroy()
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun QuilloreMobileScreen(bridge: QuilloreNative) {
    var query by remember { mutableStateOf("") }
    var status by remember { mutableStateOf("Read-only Vault") }
    var selectedPdfPath by remember { mutableStateOf<String?>(null) }
    var selectedRects by remember { mutableStateOf<List<FloatArray>>(emptyList()) }
    var papers by remember { mutableStateOf(parseItems(bridge.listItems())) }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("Quillore") },
                actions = {
                    TextButton(onClick = {
                        val res = JSONObject(bridge.syncPull("{}"))
                        status = if (res.optBoolean("ok")) "Synced (read-only)" else res.optString("error", "Sync skipped")
                        papers = parseItems(bridge.listItems())
                    }) { Text("Pull") }
                }
            )
        }
    ) { padding ->
        Column(Modifier.padding(padding).fillMaxSize().padding(12.dp)) {
            OutlinedTextField(
                value = query,
                onValueChange = {
                    query = it
                    papers = if (it.isBlank()) parseItems(bridge.listItems()) else parseSearchHits(bridge.search(it, 30))
                },
                label = { Text("Search papers & notes") },
                modifier = Modifier.fillMaxWidth()
            )
            Spacer(Modifier.height(8.dp))
            Text(status, style = MaterialTheme.typography.labelSmall)
            Spacer(Modifier.height(8.dp))

            if (selectedPdfPath != null) {
                Button(onClick = { selectedPdfPath = null }) { Text("Back to Library") }
                Spacer(Modifier.height(8.dp))
                ReadOnlyPdfPagePreview(File(selectedPdfPath!!), selectedRects)
            } else {
                LazyColumn(Modifier.fillMaxSize()) {
                    items(papers, key = { it.key }) { p ->
                        ListItem(
                            headlineContent = { Text(p.title) },
                            supportingContent = { Text("${p.venue} ${p.year}".trim()) },
                            modifier = Modifier.clickable {
                                val detail = JSONObject(bridge.getItemDetail(p.key))
                                val anns = detail.optJSONArray("annotations")
                                val rects = mutableListOf<FloatArray>()
                                if (anns != null) {
                                    for (i in 0 until anns.length()) {
                                        val units = anns.getJSONObject(i).optJSONArray("normalizedUnitRectsTopLeft")
                                        if (units != null) {
                                            for (j in 0 until units.length()) {
                                                val u = units.getJSONArray(j)
                                                if (u.length() >= 4) {
                                                    rects.add(floatArrayOf(u.getDouble(0).toFloat(), u.getDouble(1).toFloat(), u.getDouble(2).toFloat(), u.getDouble(3).toFloat()))
                                                }
                                            }
                                        }
                                    }
                                }
                                selectedRects = rects
                                val pdf = JSONObject(bridge.fetchPdfBlob(p.key))
                                if (pdf.optBoolean("ok")) {
                                    selectedPdfPath = pdf.optString("path")
                                } else {
                                    status = pdf.optString("error", "No PDF cached")
                                }
                            }
                        )
                        HorizontalDivider()
                    }
                }
            }
        }
    }
}

@Composable
fun ReadOnlyPdfPagePreview(pdfFile: File, normalizedRects: List<FloatArray>) {
    val bitmap = remember(pdfFile) {
        val pfd = ParcelFileDescriptor.open(pdfFile, ParcelFileDescriptor.MODE_READ_ONLY)
        val renderer = PdfRenderer(pfd)
        val page = renderer.openPage(0)
        val bmp = Bitmap.createBitmap(page.width * 2, page.height * 2, Bitmap.Config.ARGB_8888)
        page.render(bmp, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
        page.close()
        renderer.close()
        pfd.close()
        bmp
    }
    Box(Modifier.fillMaxWidth().aspectRatio(bitmap.width.toFloat() / bitmap.height.toFloat())) {
        Image(bitmap = bitmap.asImageBitmap(), contentDescription = "PDF Page", modifier = Modifier.fillMaxSize())
        Canvas(Modifier.fillMaxSize()) {
            for (u in normalizedRects) {
                drawRect(
                    color = Color(0x55FFD400),
                    topLeft = Offset(u[0] * size.width, u[1] * size.height),
                    size = Size((u[2] - u[0]) * size.width, (u[3] - u[1]) * size.height),
                )
            }
        }
    }
}

private fun parseItems(json: String): List<PaperRow> {
    val arr = JSONObject(json).optJSONArray("items") ?: return emptyList()
    return (0 until arr.length()).map { i ->
        val o = arr.getJSONObject(i)
        PaperRow(o.optString("key"), o.optString("title"), o.optString("venue"), o.optString("year"))
    }
}

private fun parseSearchHits(json: String): List<PaperRow> {
    val arr = JSONObject(json).optJSONArray("hits") ?: return emptyList()
    return (0 until arr.length()).map { i ->
        val o = arr.getJSONObject(i)
        PaperRow(o.optString("itemKey"), o.optString("title"), o.optString("venue"), o.optString("year"))
    }
}
