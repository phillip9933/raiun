package eu.opencloud.android.next.ui

import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.window.DialogProperties
import androidx.compose.ui.window.SecureFlagPolicy
import eu.opencloud.android.next.R
import eu.opencloud.android.next.core.ui.SharedTextEditorScreen
import eu.opencloud.android.next.core.ui.R as UiR

@Composable
@Suppress("LongParameterList") // Presentation state plus independent text editor actions.
internal fun EncryptedTextEditorScreen(
    title: String,
    text: String,
    saving: Boolean,
    editable: Boolean,
    tooLarge: Boolean,
    error: VaultRouteError?,
    onChange: (String) -> Unit,
    onSave: () -> Unit,
    onClose: () -> Unit,
    onSaveAs: (() -> Unit)? = null,
) {
    SharedTextEditorScreen(
        title = title,
        text = text,
        fieldLabel = stringResource(R.string.vault_text_edit_label),
        backDescription = stringResource(R.string.vault_close),
        saveLabel = stringResource(UiR.string.shared_editor_save),
        saveEnabled = editable && !saving,
        backEnabled = !saving,
        readOnly = saving,
        showTextField = true,
        onTextChange = onChange,
        onBack = onClose,
        onSave = onSave,
        onSaveAs = onSaveAs,
        beforeEditor = {
            Text(stringResource(R.string.vault_text_edit_secure_note))
            if (tooLarge) Text(stringResource(R.string.vault_text_edit_too_large))
            error?.let { Text(stringResource(it.stringRes), color = MaterialTheme.colorScheme.error) }
        },
        footerStatus = { if (saving) CircularProgressIndicator() },
    )
}

@Composable
internal fun VaultTextCopyNameDialog(
    sourceName: String,
    onDismiss: () -> Unit,
    onConfirm: (String) -> Unit,
) {
    var name by remember { mutableStateOf("") }
    val title = stringResource(UiR.string.shared_editor_save_as)
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(title) },
        text = {
            OutlinedTextField(
                value = name,
                onValueChange = { name = it },
                label = { Text(stringResource(R.string.vault_name)) },
                singleLine = true,
            )
        },
        confirmButton = {
            TextButton(
                onClick = { onConfirm(name) },
                enabled = validVaultTextCopyName(name, sourceName),
            ) { Text(title) }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text(stringResource(R.string.vault_cancel)) }
        },
        properties = DialogProperties(securePolicy = SecureFlagPolicy.SecureOn),
    )
}
