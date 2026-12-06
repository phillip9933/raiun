package eu.opencloud.android.next.feature.files

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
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
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import eu.opencloud.android.next.core.designsystem.theme.OpenCloudDimensions
import eu.opencloud.android.next.core.network.safeMessage
import eu.opencloud.android.next.core.network.toOpenCloudError
import eu.opencloud.android.next.core.sync.NewFileDraftInventory
import eu.opencloud.android.next.core.sync.NewFileDrafts
import eu.opencloud.android.next.core.sync.NewFileFolder
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

private const val EMPTY_NOTE = """{"type":"doc","content":[{"type":"paragraph"}]}"""

internal fun String.documentType(): NewFileType? =
    when (substringAfterLast('.', "").lowercase()) {
        "txt" -> NewFileType.Text
        "md", "markdown" -> NewFileType.Markdown
        "ocnote" -> NewFileType.OpenCloudNote
        else -> null
    }

@Composable
internal fun NewFileFlow(
    folder: NewFileFolder,
    openDrafts: Boolean,
    onClose: () -> Unit,
    onPublishComplete: () -> Unit,
    onRefreshFolder: () -> Unit,
) {
    val context = LocalContext.current
    val drafts = remember(context) { NewFileDrafts(context) }
    val jobs = rememberCoroutineScope()
    var type by remember { mutableStateOf<NewFileType?>(null) }
    var openedDraft by remember { mutableStateOf<String?>(null) }
    var creating by remember { mutableStateOf(false) }
    var failure by remember { mutableStateOf<String?>(null) }
    val editorId = openedDraft
    val selectedType = type
    when {
        editorId != null ->
            NewFileEditorRoute(
                folder,
                editorId,
                onClose = { published -> if (published) onPublishComplete() else onClose() },
                onRefreshFolder = onRefreshFolder,
            )
        failure != null ->
            AlertDialog(
                onDismissRequest = { failure = null },
                text = { Text(failure.orEmpty()) },
                confirmButton = {
                    TextButton(
                        onClick = { failure = null },
                    ) { Text(stringResource(R.string.browser_cancel)) }
                },
            )
        creating ->
            AlertDialog(
                onDismissRequest = {},
                text = { CircularProgressIndicator() },
                confirmButton = {},
            )
        selectedType != null ->
            NewFileNameDialog(
                type = selectedType,
                onDismiss = { type = null },
                onConfirm = { name ->
                    creating = true
                    jobs.launch {
                        try {
                            val text = if (selectedType == NewFileType.OpenCloudNote) EMPTY_NOTE else ""
                            runCatching {
                                withContext(Dispatchers.IO) { drafts.create(folder, name, selectedType.mimeType, text) }
                            }.onSuccess { draft ->
                                openedDraft = draft.resourceId
                            }.onFailure { error ->
                                if (error is CancellationException || error !is Exception) throw error
                                failure = error.toOpenCloudError().safeMessage(context)
                            }
                        } finally {
                            creating = false
                        }
                    }
                },
            )
        openDrafts -> NewFileDraftList(folder, drafts, onClose, { openedDraft = it })
        else -> NewFilePicker(onSelect = { type = it }, onDismiss = onClose)
    }
}

@Composable
private fun NewFileDraftList(
    folder: NewFileFolder,
    drafts: NewFileDrafts,
    onClose: () -> Unit,
    onOpen: (String) -> Unit,
) {
    val context = LocalContext.current
    var inventory by remember(folder) { mutableStateOf<NewFileDraftInventory?>(null) }
    var failure by remember(folder) { mutableStateOf<String?>(null) }
    LaunchedEffect(folder) {
        runCatching {
            withContext(Dispatchers.IO) { drafts.inventory(folder) }
        }.onSuccess { loaded ->
            inventory = loaded
        }.onFailure { error ->
            if (error is CancellationException || error !is Exception) throw error
            failure = error.toOpenCloudError().safeMessage(context)
        }
    }
    AlertDialog(
        onDismissRequest = onClose,
        title = { Text(stringResource(R.string.browser_new_file_drafts)) },
        text = {
            Column(
                Modifier
                    .heightIn(
                        max = OpenCloudDimensions.DestinationPickerHeight,
                    ).verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(OpenCloudDimensions.SpacingSm),
            ) {
                val current = inventory
                when {
                    failure != null -> Text(failure.orEmpty())
                    current == null -> CircularProgressIndicator()
                    else -> {
                        if (current.hasUnreadableDrafts) {
                            Text(
                                stringResource(R.string.editor_unreadable_new_file_drafts),
                            )
                        }
                        if (current.entries.isEmpty() && !current.hasUnreadableDrafts) {
                            Text(stringResource(R.string.editor_no_new_file_drafts))
                        }
                        current.entries.forEach { entry ->
                            OutlinedButton(onClick = { onOpen(entry.id) }) { Text(entry.name) }
                        }
                    }
                }
            }
        },
        confirmButton = { TextButton(onClick = onClose) { Text(stringResource(R.string.browser_cancel)) } },
    )
}

@Composable
internal fun OcNoteStatusMessage(status: OcNoteEditorStatus) {
    when (status) {
        OcNoteEditorStatus.Loading -> CircularProgressIndicator()
        OcNoteEditorStatus.Ready -> Unit
        OcNoteEditorStatus.Unsupported -> Text(stringResource(R.string.editor_ocnote_unsupported))
        OcNoteEditorStatus.Unavailable -> Text(stringResource(R.string.editor_ocnote_unavailable))
    }
}
