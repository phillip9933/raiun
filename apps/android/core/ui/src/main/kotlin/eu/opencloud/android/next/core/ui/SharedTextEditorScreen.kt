package eu.opencloud.android.next.core.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.RowScope
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.window.DialogProperties
import eu.opencloud.android.next.core.designsystem.theme.OpenCloudDimensions

/** Shared Material layout for ordinary and encrypted text editing. State and persistence stay with callers. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
@Suppress("LongParameterList") // Presentation labels, state, and independent caller-owned actions.
fun SharedTextEditorScreen(
    title: String,
    text: String,
    fieldLabel: String,
    backDescription: String,
    saveLabel: String,
    saveEnabled: Boolean,
    backEnabled: Boolean,
    readOnly: Boolean,
    showTextField: Boolean,
    onTextChange: (String) -> Unit,
    onBack: () -> Unit,
    onSave: () -> Unit,
    modifier: Modifier = Modifier,
    beforeEditor: @Composable ColumnScope.() -> Unit = {},
    footerStatus: @Composable () -> Unit = {},
    footerActions: @Composable RowScope.() -> Unit = {},
    editor: (@Composable (Modifier) -> Unit)? = null,
    onSaveAs: (() -> Unit)? = null,
    saveAsEnabled: Boolean = saveEnabled,
) {
    Scaffold(
        modifier = modifier,
        topBar = {
            TopAppBar(
                title = { Text(title, maxLines = 1, overflow = TextOverflow.Ellipsis) },
                navigationIcon = {
                    IconButton(onClick = onBack, enabled = backEnabled) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, backDescription)
                    }
                },
                actions = {
                    if (onSaveAs != null) {
                        OutlinedButton(
                            onClick = onSaveAs,
                            enabled = saveAsEnabled,
                            modifier = Modifier.padding(end = OpenCloudDimensions.SpacingXs),
                        ) {
                            Text(stringResource(R.string.shared_editor_save_as))
                        }
                    }
                    FilledTonalButton(
                        onClick = onSave,
                        enabled = saveEnabled,
                        modifier = Modifier.padding(end = OpenCloudDimensions.SpacingSm),
                    ) {
                        Text(saveLabel)
                    }
                },
            )
        },
    ) { padding ->
        Column(
            Modifier
                .fillMaxSize()
                .padding(padding)
                .imePadding()
                .padding(OpenCloudDimensions.SpacingMd),
            verticalArrangement = Arrangement.spacedBy(OpenCloudDimensions.SpacingSm),
        ) {
            beforeEditor()
            if (editor != null) {
                editor(Modifier.fillMaxWidth().weight(1f))
            } else if (showTextField) {
                DocumentEditorField(
                    value = text,
                    onValueChange = onTextChange,
                    readOnly = readOnly,
                    modifier = Modifier.fillMaxWidth().weight(1f),
                    label = fieldLabel,
                )
            }
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(OpenCloudDimensions.SpacingSm),
            ) {
                Box(Modifier.weight(1f)) { footerStatus() }
                footerActions()
            }
        }
    }
}

@Composable
@Suppress("LongParameterList") // Share the field's native layout while allowing an editor-specific typeface.
fun DocumentEditorField(
    value: String,
    onValueChange: (String) -> Unit,
    readOnly: Boolean,
    label: String,
    modifier: Modifier = Modifier,
    textStyle: TextStyle = MaterialTheme.typography.bodyLarge,
) {
    OutlinedTextField(
        value = value,
        onValueChange = onValueChange,
        readOnly = readOnly,
        modifier = modifier,
        label = { Text(label) },
        placeholder = { Text(stringResource(R.string.shared_editor_start_writing)) },
        textStyle = textStyle,
        shape = MaterialTheme.shapes.medium,
    )
}

@Composable
@Suppress("LongParameterList") // The caller owns three independent actions, availability and window security.
fun UnsavedDocumentDialog(
    onKeepEditing: () -> Unit,
    onDiscard: () -> Unit,
    onSave: (() -> Unit)?,
    saveLabel: String = stringResource(R.string.shared_editor_save),
    saveEnabled: Boolean = true,
    properties: DialogProperties = DialogProperties(),
) {
    AlertDialog(
        onDismissRequest = onKeepEditing,
        title = { Text(stringResource(R.string.shared_editor_unsaved_title)) },
        properties = properties,
        confirmButton = {
            FlowRow(
                horizontalArrangement = Arrangement.spacedBy(OpenCloudDimensions.SpacingXs, Alignment.End),
            ) {
                TextButton(onClick = onDiscard) {
                    Text(stringResource(R.string.shared_editor_discard), color = MaterialTheme.colorScheme.error)
                }
                TextButton(onClick = onKeepEditing) {
                    Text(stringResource(R.string.shared_editor_keep_editing))
                }
                if (onSave != null) {
                    FilledTonalButton(onClick = onSave, enabled = saveEnabled) { Text(saveLabel) }
                }
            }
        },
    )
}
