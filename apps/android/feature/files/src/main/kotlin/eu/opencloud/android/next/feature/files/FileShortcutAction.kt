package eu.opencloud.android.next.feature.files

import android.content.pm.ShortcutManager
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.AddToHomeScreen
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import eu.opencloud.android.next.core.database.ResourceEntity
import eu.opencloud.android.next.core.sync.FileShortcuts
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

@Composable
@Suppress("TooGenericExceptionCaught") // Launcher and stale resource failures use localized feedback.
internal fun FileShortcutAction(resource: ResourceEntity) {
    val context = LocalContext.current
    val supported =
        remember(context) { context.getSystemService(ShortcutManager::class.java).isRequestPinShortcutSupported }
    if (!supported) return

    val scope = rememberCoroutineScope()
    var busy by remember(resource) { mutableStateOf(false) }
    var message by remember(resource) { mutableStateOf<Int?>(null) }
    SheetAction(stringResource(R.string.folder_shortcut_add), Icons.Outlined.AddToHomeScreen) {
        if (!busy) {
            busy = true
            scope.launch {
                message =
                    try {
                        if (withContext(Dispatchers.IO) { FileShortcuts(context).pin(resource) }) {
                            R.string.folder_shortcut_requested
                        } else {
                            R.string.file_shortcut_error
                        }
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (_: Exception) {
                        R.string.file_shortcut_error
                    } finally {
                        busy = false
                    }
            }
        }
    }
    message?.let { label ->
        AlertDialog(
            onDismissRequest = { message = null },
            text = { Text(stringResource(label)) },
            confirmButton = {
                TextButton(onClick = { message = null }) { Text(stringResource(R.string.folder_shortcut_close)) }
            },
        )
    }
}
