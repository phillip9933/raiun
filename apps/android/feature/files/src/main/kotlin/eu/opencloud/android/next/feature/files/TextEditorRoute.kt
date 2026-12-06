package eu.opencloud.android.next.feature.files

import androidx.activity.compose.BackHandler
import androidx.compose.foundation.layout.Column
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.viewmodel.compose.viewModel
import eu.opencloud.android.next.core.sync.NewFileFolder
import eu.opencloud.android.next.core.sync.TextDraftStore
import eu.opencloud.android.next.core.ui.SharedTextEditorScreen
import eu.opencloud.android.next.core.ui.UnsavedDocumentDialog
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import eu.opencloud.android.next.core.ui.R as UiR

@Composable
@Suppress("LongParameterList") // Screen state, explicit actions and scoped editor identity.
fun TextEditorRoute(
    accountId: String,
    spaceId: String,
    resourceId: String,
    onClose: () -> Unit,
    modifier: Modifier = Modifier,
    onRefreshFolder: () -> Unit = {},
    viewModel: TextEditorViewModel = viewModel(key = "editor-$accountId-$spaceId-$resourceId"),
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    LaunchedEffect(accountId, spaceId, resourceId) { viewModel.load(accountId, spaceId, resourceId) }
    TextEditorScreen(
        state,
        viewModel::edit,
        { viewModel.save() },
        viewModel::refresh,
        { viewModel.close(onClose) },
        modifier,
        onDiscard = { viewModel.discard(onClose) },
        onResumeDraft = viewModel::resumeDraft,
        onSaveAs = { name -> viewModel.saveAs(name, onRefreshFolder) },
        onSaveAndClose = { viewModel.save(onPublished = { viewModel.close(onClose) }) },
    )
}

@Composable
internal fun NewFileEditorRoute(
    folder: NewFileFolder,
    id: String,
    onClose: (published: Boolean) -> Unit,
    onRefreshFolder: () -> Unit,
    viewModel: TextEditorViewModel = viewModel(key = "new-file-${folder.accountId}-$id"),
) {
    val state by viewModel.state.collectAsStateWithLifecycle()
    val closeDraft = { onClose(false) }
    LaunchedEffect(folder, id) { viewModel.loadNewFile(folder, id) }
    TextEditorScreen(
        state,
        viewModel::edit,
        { viewModel.save(onPublished = { onClose(true) }) },
        viewModel::refresh,
        { viewModel.close(closeDraft) },
        onDiscard = { viewModel.discard(closeDraft) },
        onSaveAs = { name -> viewModel.saveAs(name, onRefreshFolder) },
        onSaveAndClose = {
            viewModel.save(
                onPublished = { onClose(true) },
                onSavedOffline = { viewModel.close(closeDraft) },
            )
        },
    )
}

@Composable
@Suppress("LongParameterList") // Public UI accepts independent caller-owned save, draft and close actions.
fun TextEditorScreen(
    state: TextEditorState,
    onEdit: (String) -> Unit,
    onSave: () -> Unit,
    onRefresh: () -> Unit,
    onClose: () -> Unit,
    modifier: Modifier = Modifier,
    onDiscard: () -> Unit = {},
    onResumeDraft: () -> Unit = {},
    onSaveAndClose: () -> Unit = onSave,
    onSaveAs: ((String) -> Unit)? = null,
) {
    val note = state.draft
    val type = note?.name?.documentType()
    val scope = rememberCoroutineScope()
    val noteEditor = remember(note?.resourceId) { NoteEditorInput(scope) }
    val editingNote = state.canEdit && type == NewFileType.OpenCloudNote
    var reviewExit by remember(note?.resourceId) { mutableStateOf(false) }
    val copySource = note?.name
    var copyNamePrompt by remember(note?.resourceId) { mutableStateOf<String?>(null) }
    val backEnabled = !(state.busy && note != null) && !noteEditor.reading
    val close = {
        if (backEnabled) {
            noteEditor.requestExit(state, editingNote, onEdit, { reviewExit = true }, onClose)
        }
    }
    val canSave = state.canEdit && noteEditor.canSave(type)
    BackHandler(onBack = close)
    SharedTextEditorScreen(
        title = note?.name ?: stringResource(R.string.document_edit_text),
        text = note?.text.orEmpty(),
        fieldLabel = stringResource(R.string.document_text_body),
        backDescription = stringResource(R.string.document_back),
        saveLabel = stringResource(UiR.string.shared_editor_save),
        saveEnabled = canSave,
        backEnabled = backEnabled,
        readOnly = !state.canEdit,
        showTextField = note != null,
        onTextChange = onEdit,
        onBack = close,
        onSave = { noteEditor.withCurrentDocument(editingNote, onEdit) { onSave() } },
        modifier = modifier,
        beforeEditor = {
            if (state.busy) androidx.compose.material3.CircularProgressIndicator()
            state.error?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            DraftChangeNotice(state, close, onResumeDraft, onDiscard)
            if (type == NewFileType.OpenCloudNote) OcNoteStatusMessage(noteEditor.status)
        },
        footerStatus = { EditorFooterStatus(state) },
        editor = formattedEditor(type, state, noteEditor, onEdit),
        footerActions = {
            if (note?.queuedId != null) {
                OutlinedButton(onClick = onRefresh, enabled = !state.busy) {
                    Text(stringResource(R.string.document_check_save))
                }
            }
        },
        onSaveAs = onSaveAs?.let { { copyNamePrompt = copySource } },
    )
    DocumentCopyPrompt(copyNamePrompt, onSaveAs, onDismiss = { copyNamePrompt = null }) { action ->
        noteEditor.withCurrentDocument(editingNote, onEdit) { action() }
    }
    if (reviewExit) {
        UnsavedDocumentDialog(
            onKeepEditing = { reviewExit = false },
            onDiscard = {
                reviewExit = false
                onDiscard()
            },
            onSave =
                if (canSave) {
                    {
                        reviewExit = false
                        noteEditor.withCurrentDocument(editingNote, onEdit) { onSaveAndClose() }
                    }
                } else {
                    null
                },
        )
    }
}

@Composable
private fun DocumentCopyPrompt(
    sourceName: String?,
    onSaveAs: ((String) -> Unit)?,
    onDismiss: () -> Unit,
    withCurrentDocument: (() -> Unit) -> Unit,
) {
    if (sourceName != null && onSaveAs != null) {
        SaveDocumentCopyDialog(sourceName, onDismiss) { name ->
            onDismiss()
            withCurrentDocument { onSaveAs(name) }
        }
    }
}

@Composable
private fun SaveDocumentCopyDialog(
    originalName: String,
    onDismiss: () -> Unit,
    onConfirm: (String) -> Unit,
) {
    val extension =
        originalName
            .lastIndexOf('.')
            .takeIf { it in 1 until originalName.lastIndex }
            ?.let(originalName::substring)
            .orEmpty()
    DocumentNameDialog(
        title = stringResource(UiR.string.shared_editor_save_as),
        extension = extension,
        confirmLabel = stringResource(UiR.string.shared_editor_save),
        onDismiss = onDismiss,
        onConfirm = onConfirm,
        initialName = stringResource(R.string.editor_copy_name, originalName.removeSuffix(extension)),
        originalName = originalName,
    )
}

@Composable
private fun EditorFooterStatus(state: TextEditorState) {
    val copy = state.savedCopy
    if (copy != null && state.error == null) {
        Text(
            stringResource(
                if (copy.offline) R.string.editor_copy_saved_offline else R.string.editor_copy_saved,
                copy.name,
            ),
            style = MaterialTheme.typography.bodySmall,
        )
    } else {
        state.statusLabel()?.let { Text(stringResource(it), style = MaterialTheme.typography.bodySmall) }
    }
}

private fun TextEditorState.statusLabel(): Int? =
    when {
        draft?.queuedId != null -> R.string.editor_upload_queued
        error != null -> null
        savingDraft -> R.string.editor_saving
        newFileSavedOffline -> R.string.editor_save_new_file_offline
        needsSaveConfirmation -> R.string.editor_saved
        else -> null
    }

private fun formattedEditor(
    type: NewFileType?,
    state: TextEditorState,
    note: NoteEditorInput,
    onEdit: (String) -> Unit,
): (@Composable (Modifier) -> Unit)? {
    val text = state.draft?.text.orEmpty()
    return when (type) {
        NewFileType.Markdown -> { field -> MarkdownEditor(text, onEdit, state.canEdit, field) }
        NewFileType.OpenCloudNote -> { field ->
            OcNoteEditor(
                document = text,
                readOnly = !state.canEdit,
                onDocumentChange = onEdit,
                onStatusChange = { note.status = it },
                modifier = field,
                controller = note.controller,
            )
        }
        else -> null
    }
}

/** Confirm saves against the rendered document, including input still queued in the WebView. */
private class NoteEditorInput(
    private val scope: CoroutineScope,
) {
    val controller = OcNoteEditorController()
    var status by mutableStateOf(OcNoteEditorStatus.Loading)
    var reading by mutableStateOf(false)
        private set

    fun canSave(type: NewFileType?): Boolean =
        !reading && (type != NewFileType.OpenCloudNote || status == OcNoteEditorStatus.Ready)

    fun requestExit(
        state: TextEditorState,
        editingNote: Boolean,
        onEdit: (String) -> Unit,
        onUnsaved: () -> Unit,
        onClose: () -> Unit,
    ) {
        withCurrentDocument(editingNote, onEdit, onFailure = onUnsaved) { current ->
            if (state.needsSaveConfirmation || (current != null && current != state.draft?.text)) {
                onUnsaved()
            } else {
                onClose()
            }
        }
    }

    fun withCurrentDocument(
        editingNote: Boolean,
        onEdit: (String) -> Unit,
        onFailure: () -> Unit = {},
        action: (String?) -> Unit,
    ) {
        if (reading) return
        if (!editingNote || status != OcNoteEditorStatus.Ready) {
            action(null)
            return
        }
        reading = true
        scope.launch {
            try {
                val current = controller.snapshot()
                if (current != null) {
                    onEdit(current)
                    if (current.toByteArray().size <= TextDraftStore.MAX_TEXT_BYTES) action(current) else onFailure()
                } else {
                    status = OcNoteEditorStatus.Unavailable
                    onFailure()
                }
            } finally {
                reading = false
            }
        }
    }
}

@Composable
private fun DraftChangeNotice(
    state: TextEditorState,
    onClose: () -> Unit,
    onResumeDraft: () -> Unit,
    onDiscard: () -> Unit,
) {
    if (state.chooseDraft) {
        AlertDialog(
            onDismissRequest = onClose,
            title = { Text(stringResource(R.string.editor_changed_title)) },
            text = {
                Column {
                    Text(stringResource(R.string.editor_changed_message))
                    DiscardDraftButton(enabled = !state.busy && state.draft?.queuedId == null, onDiscard = onDiscard)
                }
            },
            confirmButton = {
                FilledTonalButton(
                    onClick = onResumeDraft,
                ) { Text(stringResource(R.string.document_resume_draft)) }
            },
            dismissButton = {
                OutlinedButton(
                    onClick = onClose,
                ) { Text(stringResource(R.string.document_view_current)) }
            },
        )
    } else if (state.serverChanged) {
        Text(stringResource(R.string.editor_older_draft), style = MaterialTheme.typography.bodySmall)
    }
}

@Composable
private fun DiscardDraftButton(
    enabled: Boolean,
    onDiscard: () -> Unit,
) {
    var confirming by remember { mutableStateOf(false) }
    androidx.compose.foundation.layout.Box {
        OutlinedButton(
            onClick = { confirming = true },
            enabled = enabled,
        ) { Text(stringResource(R.string.document_discard_draft)) }
        if (confirming) {
            AlertDialog(
                onDismissRequest = { confirming = false },
                title = { Text(stringResource(R.string.document_discard_title)) },
                text = {
                    Text(
                        stringResource(R.string.document_discard_description),
                    )
                },
                confirmButton = {
                    TextButton(onClick = {
                        confirming = false
                        onDiscard()
                    }) { Text(stringResource(R.string.document_discard)) }
                },
                dismissButton = {
                    TextButton(
                        onClick = { confirming = false },
                    ) { Text(stringResource(R.string.document_cancel)) }
                },
            )
        }
    }
}
