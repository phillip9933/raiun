package eu.opencloud.android.next.feature.files

import android.annotation.SuppressLint
import android.net.Uri
import android.view.View
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebMessage
import android.webkit.WebMessagePort
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.FrameLayout
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.FormatListBulleted
import androidx.compose.material.icons.filled.FormatBold
import androidx.compose.material.icons.filled.FormatItalic
import androidx.compose.material.icons.filled.MoreHoriz
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.viewinterop.AndroidView
import eu.opencloud.android.next.core.designsystem.theme.OpenCloudDimensions
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.delay
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject
import android.graphics.Color as AndroidColor

internal enum class OcNoteEditorStatus {
    Loading,
    Ready,
    Unsupported,
    Unavailable,
}

internal class OcNoteEditorController {
    internal var bridge: OcNoteWebMessageBridge? = null

    /** Reads the mounted document after any pending editor input, on the main dispatcher. */
    suspend fun snapshot(): String? = bridge?.snapshot()
}

@Composable
@Suppress("LongParameterList") // The route owns the editor inputs, events and snapshot controller.
internal fun OcNoteEditor(
    document: String,
    readOnly: Boolean,
    onDocumentChange: (String) -> Unit,
    onStatusChange: (OcNoteEditorStatus) -> Unit,
    modifier: Modifier = Modifier,
    controller: OcNoteEditorController = remember { OcNoteEditorController() },
) {
    val source = remember { document }
    val documentChanged by rememberUpdatedState(onDocumentChange)
    val statusChanged by rememberUpdatedState(onStatusChange)
    val currentReadOnly by rememberUpdatedState(readOnly)
    val foreground = MaterialTheme.colorScheme.onSurface
    val background = MaterialTheme.colorScheme.surface
    val fontScale = LocalDensity.current.fontScale
    val editorLabel = stringResource(R.string.ocnote_editor_label)
    val offlineImage = stringResource(R.string.ocnote_editor_offline_image)
    var status by remember { mutableStateOf(OcNoteEditorStatus.Loading) }
    val bridge =
        remember {
            OcNoteWebMessageBridge(
                onChange = { if (!currentReadOnly) documentChanged(it) },
                onStatus = { status = it },
            )
        }
    LaunchedEffect(status) {
        statusChanged(status)
        if (status == OcNoteEditorStatus.Loading) {
            delay(10_000)
            bridge.fail()
        }
    }
    LaunchedEffect(readOnly) { bridge.setReadOnly(readOnly) }

    Column(modifier) {
        if (status == OcNoteEditorStatus.Ready && !readOnly) {
            OcNoteToolbar(bridge::command)
        }
        if (status == OcNoteEditorStatus.Loading || status == OcNoteEditorStatus.Ready) {
            AndroidView(
                factory = { context ->
                    controller.bridge = bridge
                    val load =
                        JSONObject()
                            .put("type", "load")
                            .put("document", source)
                            .put("readOnly", currentReadOnly)
                            .put("label", editorLabel)
                            .put("imageLabel", offlineImage)
                            .put("foreground", cssHex(foreground))
                            .put("background", cssHex(background))
                            .put("dark", background.luminance() < 0.5f)
                    FrameLayout(context).apply {
                        try {
                            val webView = WebView(context)
                            addView(webView, FrameLayout.LayoutParams(-1, -1))
                            webView.configureOcNoteView(bridge, load)
                            webView.setBackgroundColor(AndroidColor.TRANSPARENT)
                            webView.loadUrl(OcNoteWebViewClient.PAGE)
                        } catch (_: RuntimeException) {
                            bridge.fail()
                        }
                    }
                },
                update = { container ->
                    (container.getChildAt(0) as? WebView)?.settings?.textZoom = (fontScale * 100).toInt()
                },
                onRelease = { container ->
                    if (controller.bridge === bridge) controller.bridge = null
                    bridge.close()
                    val webView = container.getChildAt(0) as? WebView
                    container.removeAllViews()
                    webView?.destroy()
                },
                modifier =
                    Modifier
                        .fillMaxWidth()
                        .weight(1f)
                        .clip(MaterialTheme.shapes.medium)
                        .border(
                            OpenCloudDimensions.DividerThickness,
                            MaterialTheme.colorScheme.outlineVariant,
                            MaterialTheme.shapes.medium,
                        ),
            )
        }
    }
}

@Composable
private fun OcNoteToolbar(onCommand: (String) -> Unit) {
    var more by remember { mutableStateOf(false) }
    Row {
        IconButton(onClick = { onCommand("bold") }) {
            Icon(Icons.Default.FormatBold, stringResource(R.string.ocnote_editor_bold))
        }
        IconButton(onClick = { onCommand("italic") }) {
            Icon(Icons.Default.FormatItalic, stringResource(R.string.ocnote_editor_italic))
        }
        IconButton(onClick = { onCommand("bullets") }) {
            Icon(Icons.AutoMirrored.Filled.FormatListBulleted, stringResource(R.string.ocnote_editor_bullets))
        }
        Box {
            IconButton(onClick = { more = true }) {
                Icon(Icons.Default.MoreHoriz, stringResource(R.string.ocnote_editor_more_formatting))
            }
            DropdownMenu(expanded = more, onDismissRequest = { more = false }) {
                OcNoteFormattingMenuActions.forEach { (label, command) ->
                    DropdownMenuItem(
                        text = { Text(stringResource(label)) },
                        onClick = {
                            more = false
                            onCommand(command)
                        },
                    )
                }
            }
        }
    }
}

private val OcNoteFormattingMenuActions =
    listOf(
        R.string.ocnote_editor_heading to "heading",
        R.string.ocnote_editor_numbered to "numbered",
        R.string.ocnote_editor_tasks to "tasks",
        R.string.ocnote_editor_underline to "underline",
        R.string.ocnote_editor_strike to "strike",
        R.string.ocnote_editor_quote to "quote",
        R.string.ocnote_editor_undo to "undo",
        R.string.ocnote_editor_redo to "redo",
    )

private fun cssHex(color: Color): String =
    "#" +
        color
            .toArgb()
            .toUInt()
            .toString(16)
            .padStart(8, '0')
            .takeLast(6)

@SuppressLint("SetJavaScriptEnabled") // The bundled page needs JavaScript and receives only local document text.
private fun WebView.configureOcNoteView(
    bridge: OcNoteWebMessageBridge,
    load: JSONObject,
) {
    isSaveEnabled = false
    importantForAutofill = View.IMPORTANT_FOR_AUTOFILL_NO_EXCLUDE_DESCENDANTS
    settings.apply {
        javaScriptEnabled = true
        blockNetworkLoads = true
        allowFileAccess = false
        allowContentAccess = false
        domStorageEnabled = false
        javaScriptCanOpenWindowsAutomatically = false
        setSupportMultipleWindows(false)
        mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
        cacheMode = WebSettings.LOAD_NO_CACHE
    }
    webViewClient = OcNoteWebViewClient(bridge, load)
}

private class OcNoteWebViewClient(
    private val bridge: OcNoteWebMessageBridge,
    private val load: JSONObject,
) : WebViewClient() {
    private var initialized = false

    override fun shouldOverrideUrlLoading(
        view: WebView,
        request: WebResourceRequest,
    ): Boolean = true

    override fun shouldInterceptRequest(
        view: WebView,
        request: WebResourceRequest,
    ): WebResourceResponse {
        val assetPath =
            when (request.url.toString().takeIf { request.method == "GET" }) {
                PAGE -> "index.html"
                "$ORIGIN/ocnote/editor.js" -> "editor.js"
                "$ORIGIN/ocnote/editor.css" -> "editor.css"
                else -> return blockedOcNoteResource()
            }
        val mimeType =
            when (assetPath) {
                "index.html" -> "text/html"
                "editor.js" -> "text/javascript"
                else -> "text/css"
            }
        return runCatching { view.context.assets.open("ocnote/$assetPath") }
            .getOrNull()
            ?.let { WebResourceResponse(mimeType, "UTF-8", 200, "OK", OcNoteHeaders, it) }
            ?: blockedOcNoteResource()
    }

    override fun onPageFinished(
        view: WebView,
        url: String,
    ) {
        if (!initialized && url == PAGE) {
            initialized = true
            runCatching { bridge.connect(view, load, Uri.parse(ORIGIN)) }
                .onFailure { bridge.fail() }
        }
    }

    override fun onReceivedError(
        view: WebView,
        request: WebResourceRequest,
        error: WebResourceError,
    ) {
        if (request.isForMainFrame || request.url.toString().startsWith("$ORIGIN/ocnote/")) bridge.fail()
    }

    override fun onReceivedHttpError(
        view: WebView,
        request: WebResourceRequest,
        errorResponse: WebResourceResponse,
    ) {
        if (request.isForMainFrame || request.url.toString().startsWith("$ORIGIN/ocnote/")) bridge.fail()
    }

    override fun onRenderProcessGone(
        view: WebView,
        detail: RenderProcessGoneDetail,
    ): Boolean {
        bridge.fail()
        return true
    }

    companion object {
        private const val ORIGIN = "https://ocnote.raiun.invalid"
        const val PAGE = "$ORIGIN/ocnote/index.html"
    }
}

private val OcNoteHeaders =
    mapOf(
        "Cache-Control" to "no-store",
        "X-Content-Type-Options" to "nosniff",
        "Referrer-Policy" to "no-referrer",
        "Content-Security-Policy" to
            "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; " +
            "base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
    )

private fun blockedOcNoteResource(): WebResourceResponse =
    WebResourceResponse("text/plain", "UTF-8", 404, "Not Found", OcNoteHeaders, byteArrayOf().inputStream())

internal class OcNoteWebMessageBridge(
    private val onChange: (String) -> Unit,
    private val onStatus: (OcNoteEditorStatus) -> Unit,
) {
    private var port: WebMessagePort? = null
    private var status = OcNoteEditorStatus.Loading
    private var snapshotId = 0
    private var pendingSnapshot: CompletableDeferred<String?>? = null

    fun connect(
        view: WebView,
        load: JSONObject,
        origin: Uri,
    ) {
        if (status != OcNoteEditorStatus.Loading) return
        val (host, editor) = view.createWebMessageChannel()
        port = host
        host.setWebMessageCallback(
            object : WebMessagePort.WebMessageCallback() {
                override fun onMessage(
                    port: WebMessagePort,
                    message: WebMessage,
                ) {
                    if (port === this@OcNoteWebMessageBridge.port) receive(message.data)
                }
            },
        )
        view.postWebMessage(WebMessage("raiun-ocnote", arrayOf(editor)), origin)
        send(load)
    }

    private fun receive(data: String?) {
        if (data == null || data.length > MAX_MESSAGE_LENGTH) {
            fail()
            return
        }
        val message = runCatching { JSONObject(data) }.getOrNull()
        when (message?.optString("type")) {
            "ready" -> if (status == OcNoteEditorStatus.Loading) updateStatus(OcNoteEditorStatus.Ready)
            "unsupported" -> stop(OcNoteEditorStatus.Unsupported)
            "change" -> if (status == OcNoteEditorStatus.Ready) document(message)?.let(onChange)
            "snapshot" -> if (message.optInt("id") == snapshotId) pendingSnapshot?.complete(document(message))
        }
    }

    private fun document(message: JSONObject): String? =
        (message.opt("document") as? String)?.takeIf { it.length <= MAX_DOCUMENT_LENGTH }

    fun command(name: String) = send(JSONObject().put("type", "command").put("command", name))

    fun setReadOnly(readOnly: Boolean) = send(JSONObject().put("type", "editability").put("readOnly", readOnly))

    suspend fun snapshot(): String? {
        if (status != OcNoteEditorStatus.Ready || pendingSnapshot != null) return null
        val result = CompletableDeferred<String?>()
        pendingSnapshot = result
        try {
            send(JSONObject().put("type", "snapshot").put("id", ++snapshotId))
            return withTimeoutOrNull(2000) { result.await() }
        } finally {
            pendingSnapshot = null
        }
    }

    private fun send(message: JSONObject) {
        val host = port ?: return
        runCatching { host.postMessage(WebMessage(message.toString())) }.onFailure { fail() }
    }

    fun fail() = stop(OcNoteEditorStatus.Unavailable)

    private fun stop(finalStatus: OcNoteEditorStatus) {
        close()
        updateStatus(finalStatus)
    }

    private fun updateStatus(status: OcNoteEditorStatus) {
        this.status = status
        onStatus(status)
    }

    fun close() {
        val host = port
        port = null
        runCatching { host?.close() }
        pendingSnapshot?.complete(null)
    }

    private companion object {
        const val MAX_DOCUMENT_LENGTH = 2 * 1024 * 1024
        const val MAX_MESSAGE_LENGTH = MAX_DOCUMENT_LENGTH * 6 + 1024
    }
}
