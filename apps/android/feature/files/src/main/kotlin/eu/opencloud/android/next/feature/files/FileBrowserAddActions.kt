package eu.opencloud.android.next.feature.files

import androidx.annotation.StringRes
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.NoteAdd
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Apps
import androidx.compose.material.icons.filled.CameraAlt
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.CloudUpload
import androidx.compose.material.icons.filled.Folder
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.FloatingActionButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.DpOffset
import eu.opencloud.android.next.core.designsystem.theme.OpenCloudDimensions

internal data class FileBrowserAddActions(
    val onDestination: () -> Unit,
    val onUpload: () -> Unit,
    val onScan: () -> Unit,
    val onNewFolder: () -> Unit,
    val onNewSpace: () -> Unit,
    val onNewFile: (() -> Unit)?,
)

@Composable
internal fun FileBrowserAddMenu(
    expanded: Boolean,
    destination: String,
    onExpand: (Boolean) -> Unit,
    actions: FileBrowserAddActions,
) {
    Box {
        FloatingActionButton(onClick = { onExpand(!expanded) }) {
            Icon(
                if (expanded) Icons.Default.Close else Icons.Default.Add,
                contentDescription =
                    stringResource(
                        if (expanded) R.string.browser_close_new_actions else R.string.browser_new,
                    ),
            )
        }
        DropdownMenu(
            expanded = expanded,
            onDismissRequest = { onExpand(false) },
            offset = DpOffset(OpenCloudDimensions.SpacingXs, OpenCloudDimensions.Zero),
            modifier = Modifier.widthIn(min = OpenCloudDimensions.FileAddMenuMinWidth),
            shape = RoundedCornerShape(OpenCloudDimensions.FileAddMenuCornerRadius),
            containerColor = MaterialTheme.colorScheme.surfaceContainerHigh,
        ) {
            if (destination.isNotEmpty()) {
                DropdownMenuItem(
                    text = {
                        Text(
                            stringResource(R.string.browser_add_destination, destination),
                            style = MaterialTheme.typography.bodyLarge,
                            maxLines = 2,
                            overflow = TextOverflow.Ellipsis,
                        )
                    },
                    onClick = actions.onDestination,
                )
                HorizontalDivider()
            }
            actions.onNewFile?.let {
                AddMenuItem(R.string.browser_new_file, Icons.AutoMirrored.Filled.NoteAdd, onExpand, it)
            }
            AddMenuItem(R.string.browser_upload_file, Icons.Default.CloudUpload, onExpand, actions.onUpload)
            AddMenuItem(R.string.browser_scan, Icons.Default.CameraAlt, onExpand, actions.onScan)
            AddMenuItem(R.string.browser_create_folder, Icons.Default.Folder, onExpand, actions.onNewFolder)
            AddMenuItem(R.string.browser_create_space, Icons.Default.Apps, onExpand, actions.onNewSpace)
        }
    }
}

@Composable
private fun AddMenuItem(
    @StringRes label: Int,
    icon: ImageVector,
    onExpand: (Boolean) -> Unit,
    onClick: () -> Unit,
) {
    DropdownMenuItem(
        text = { Text(stringResource(label), style = MaterialTheme.typography.bodyLarge) },
        leadingIcon = {
            Icon(
                icon,
                contentDescription = null,
                modifier = Modifier.size(OpenCloudDimensions.FileAddMenuIconSize),
            )
        },
        onClick = {
            onExpand(false)
            onClick()
        },
    )
}
