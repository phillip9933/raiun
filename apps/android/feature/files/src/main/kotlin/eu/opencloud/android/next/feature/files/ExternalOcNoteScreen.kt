package eu.opencloud.android.next.feature.files

import androidx.activity.compose.BackHandler
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import eu.opencloud.android.next.core.sync.TextDraftStore
import eu.opencloud.android.next.core.ui.SharedTextEditorScreen
import eu.opencloud.android.next.core.ui.UnsavedDocumentDialog
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch

@Composable
@Suppress("LongParameterList") // The external activity owns loading and saving, while this screen owns editor input.
fun ExternalOcNoteScreen(
    name: String?,
    text: String,
    loadFailed: Boolean,
    writeInProgress: Boolean,
    copySaved: Boolean,
    copyFailed: Boolean,
    savedText: String?,
    onChange: (String) -> Unit,
    onSaveCopy: (String) -> Unit,
    onClose: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val scope = rememberCoroutineScope()
    val actions = remember(scope) { ExternalOcNoteActions(scope) }
    var reviewClose by remember { mutableStateOf(false) }
    val dirty = savedText != null && text != savedText
    val controlsEnabled = !actions.readingEditor && !writeInProgress
    val close = {
        if (controlsEnabled) {
            actions.requestClose(savedText, dirty) { discardRequired ->
                if (discardRequired) reviewClose = true else onClose()
            }
        }
    }
    BackHandler(onBack = close)
    val saveCopyLabel = stringResource(R.string.external_ocnote_save_copy)
    SharedTextEditorScreen(
        title = name ?: stringResource(R.string.browser_new_file_opencloud_note, ".ocnote"),
        text = text,
        fieldLabel = stringResource(R.string.ocnote_editor_label),
        backDescription = stringResource(R.string.document_back),
        saveLabel = saveCopyLabel,
        saveEnabled = name != null && actions.ready && controlsEnabled,
        backEnabled = controlsEnabled,
        readOnly = true,
        showTextField = false,
        onTextChange = {},
        onBack = close,
        onSave = { actions.saveCopy(onSaveCopy) },
        modifier = modifier,
        beforeEditor = { ExternalOcNoteLoadStatus(loadFailed, writeInProgress, actions.status) },
        footerStatus = { ExternalOcNoteCopyStatus(copyFailed || actions.snapshotFailed, copySaved && !dirty) },
        editor =
            if (name == null) {
                null
            } else {
                { editorModifier ->
                    OcNoteEditor(
                        document = text,
                        readOnly = writeInProgress,
                        onDocumentChange = onChange,
                        onStatusChange = { actions.status = it },
                        modifier = editorModifier,
                        controller = actions.controller,
                    )
                }
            },
    )
    if (reviewClose) {
        UnsavedDocumentDialog(
            onKeepEditing = { reviewClose = false },
            onDiscard = onClose,
            onSave = {
                reviewClose = false
                actions.saveCopy(onSaveCopy)
            },
            saveEnabled = actions.ready && controlsEnabled,
            saveLabel = saveCopyLabel,
        )
    }
}

@Composable
private fun ExternalOcNoteLoadStatus(
    loadFailed: Boolean,
    writeInProgress: Boolean,
    status: OcNoteEditorStatus,
    modifier: Modifier = Modifier,
) {
    val error =
        when {
            loadFailed -> R.string.external_ocnote_load_failed
            status == OcNoteEditorStatus.Unsupported -> R.string.editor_ocnote_unsupported
            status == OcNoteEditorStatus.Unavailable -> R.string.editor_ocnote_unavailable
            else -> null
        }
    if (error != null) {
        Text(stringResource(error), modifier = modifier, color = MaterialTheme.colorScheme.error)
    } else if (status == OcNoteEditorStatus.Loading || writeInProgress) {
        CircularProgressIndicator(modifier)
    }
}

@Composable
private fun ExternalOcNoteCopyStatus(
    failed: Boolean,
    saved: Boolean,
    modifier: Modifier = Modifier,
) {
    when {
        failed ->
            Text(
                stringResource(R.string.external_ocnote_copy_failed),
                modifier = modifier,
                color = MaterialTheme.colorScheme.error,
            )
        saved -> Text(stringResource(R.string.external_ocnote_copy_saved), modifier)
    }
}

private class ExternalOcNoteActions(
    private val scope: CoroutineScope,
) {
    val controller = OcNoteEditorController()
    var status by mutableStateOf(OcNoteEditorStatus.Loading)
    var readingEditor by mutableStateOf(false)
        private set
    var snapshotFailed by mutableStateOf(false)
        private set
    val ready get() = status == OcNoteEditorStatus.Ready

    fun requestClose(
        savedText: String?,
        dirty: Boolean,
        onConfirmDiscard: (Boolean) -> Unit,
    ) {
        if (ready) {
            readSnapshot { current -> onConfirmDiscard(current == null || current != savedText) }
        } else {
            onConfirmDiscard(dirty)
        }
    }

    fun saveCopy(onSaveCopy: (String) -> Unit) {
        snapshotFailed = false
        readSnapshot { current ->
            if (current != null && current.toByteArray().size <= TextDraftStore.MAX_TEXT_BYTES) {
                onSaveCopy(current)
            } else {
                snapshotFailed = true
            }
        }
    }

    private fun readSnapshot(onSnapshot: (String?) -> Unit) {
        readingEditor = true
        scope.launch {
            try {
                onSnapshot(controller.snapshot())
            } finally {
                readingEditor = false
            }
        }
    }
}
