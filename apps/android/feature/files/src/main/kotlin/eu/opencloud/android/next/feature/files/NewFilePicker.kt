package eu.opencloud.android.next.feature.files

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Article
import androidx.compose.material.icons.filled.Description
import androidx.compose.material.icons.filled.EditNote
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import eu.opencloud.android.next.core.designsystem.theme.OpenCloudDimensions
import eu.opencloud.android.next.core.sync.requireValidSegment

@Composable
internal fun NewFilePicker(
    onSelect: (NewFileType) -> Unit,
    onDismiss: () -> Unit,
) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.browser_new_file)) },
        text = {
            Column(Modifier.verticalScroll(rememberScrollState())) {
                NewFileType.entries.forEach { type ->
                    val icon =
                        when (type) {
                            NewFileType.Text -> Icons.Default.Description
                            NewFileType.Markdown -> Icons.AutoMirrored.Filled.Article
                            NewFileType.OpenCloudNote -> Icons.Default.EditNote
                        }
                    DropdownMenuItem(
                        text = {
                            Text(stringResource(type.label, type.extension), style = MaterialTheme.typography.bodyLarge)
                        },
                        leadingIcon = {
                            Icon(
                                icon,
                                contentDescription = null,
                                modifier = Modifier.size(OpenCloudDimensions.FileAddMenuIconSize),
                            )
                        },
                        onClick = { onSelect(type) },
                        modifier =
                            Modifier
                                .fillMaxWidth()
                                .heightIn(min = OpenCloudDimensions.DefaultRowHeight),
                    )
                }
            }
        },
        confirmButton = {
            TextButton(onClick = onDismiss) { Text(stringResource(R.string.browser_cancel)) }
        },
    )
}

@Composable
internal fun NewFileNameDialog(
    type: NewFileType,
    onDismiss: () -> Unit,
    onConfirm: (String) -> Unit,
) {
    DocumentNameDialog(
        title = stringResource(type.label, type.extension),
        extension = type.extension,
        confirmLabel = stringResource(R.string.browser_create),
        onDismiss = onDismiss,
        onConfirm = onConfirm,
    )
}

@Composable
@Suppress("LongParameterList") // Shared name form with caller-owned actions and original name validation.
internal fun DocumentNameDialog(
    title: String,
    extension: String,
    confirmLabel: String,
    onDismiss: () -> Unit,
    onConfirm: (String) -> Unit,
    initialName: String = "",
    originalName: String? = null,
) {
    var name by remember(extension, initialName) {
        mutableStateOf(initialName)
    }
    val candidate = name.trim()
    val hasExtension = candidate.endsWith(extension, ignoreCase = true)
    val stem = if (hasExtension) candidate.dropLast(extension.length) else candidate
    val filename = candidate.takeIf { hasExtension } ?: candidate + extension
    val valid =
        runCatching {
            stem.requireValidSegment()
            filename.requireValidSegment()
        }.isSuccess
    val sameName = filename.equals(originalName, ignoreCase = true)
    val inputError =
        when {
            sameName -> R.string.editor_copy_different_name
            candidate.isNotEmpty() && !valid -> R.string.browser_new_file_invalid_name
            else -> null
        }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(title) },
        text = {
            OutlinedTextField(
                value = name,
                onValueChange = { name = it },
                modifier = Modifier.fillMaxWidth(),
                label = { Text(stringResource(R.string.browser_name)) },
                suffix = { if (!hasExtension) Text(extension) },
                isError = inputError != null,
                supportingText = { inputError?.let { Text(stringResource(it)) } },
                singleLine = true,
            )
        },
        confirmButton = {
            Button(onClick = { onConfirm(filename) }, enabled = valid && !sameName) {
                Text(confirmLabel)
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text(stringResource(R.string.browser_cancel)) }
        },
    )
}
