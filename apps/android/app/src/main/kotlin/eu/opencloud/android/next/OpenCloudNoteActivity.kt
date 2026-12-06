package eu.opencloud.android.next

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.appcompat.app.AppCompatActivity
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.lifecycle.ViewModel
import eu.opencloud.android.next.core.designsystem.theme.OpenCloudTheme
import eu.opencloud.android.next.core.security.AppLock
import eu.opencloud.android.next.feature.files.ExternalOcNoteScreen
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** Owns a single external document. No account, copy cache or cloud-write entry point is used. */
open class OpenCloudNoteActivity : AppCompatActivity() {
    private val note by viewModels<ExternalOcNoteSession>()
    protected open val chooseSource: Boolean = false
    private var releasePrivacy: (() -> Unit)? = null

    private val openDocument =
        registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { response ->
            if (response.resultCode != Activity.RESULT_OK) {
                finish()
            } else {
                note.source = admittedUri(response.data, Intent.FLAG_GRANT_READ_URI_PERMISSION)
                note.failed = note.source == null
            }
        }

    private val createCopy =
        registerForActivityResult(ActivityResultContracts.StartActivityForResult()) { response ->
            if (response.resultCode == Activity.RESULT_OK) {
                val destination = admittedUri(response.data, Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
                note.destination = destination?.takeIf { note.pendingCopy != null }
                if (note.destination == null) {
                    note.pendingCopy = null
                    note.copyFailed = true
                }
            } else {
                note.pendingCopy = null
            }
        }

    override fun onCreate(savedInstanceState: Bundle?) {
        val dark = applyStoredWindowTheme()
        super.onCreate(savedInstanceState)
        releasePrivacy = SensitiveWindowProtection.acquire(this)
        if (!chooseSource) {
            note.source = admitExternalLaunch()
            note.failed = note.source == null
        } else if (savedInstanceState != null && !note.openedPicker) {
            // Restoring the process has no retained read state or unsaved note.
            note.failed = true
        }
        val lock = AppLock(this)
        setContent {
            OpenCloudTheme(darkTheme = dark) {
                DeviceLockGate(this) {
                    NoteContent(lock)
                }
            }
        }
    }

    @Composable
    private fun NoteContent(lock: AppLock) {
        LaunchedEffect(note.source) { loadNote(lock) }
        LaunchedEffect(note.destination) { saveNoteCopy(lock) }
        ExternalOcNoteScreen(
            name = note.document?.name,
            text = note.text,
            loadFailed = note.failed,
            writeInProgress = note.writing,
            copySaved = note.saved,
            copyFailed = note.copyFailed,
            savedText = note.lastCopiedText ?: note.document?.text,
            onChange = { note.text = it },
            onSaveCopy = ::chooseCopyDestination,
            onClose = ::finish,
        )
    }

    private suspend fun loadNote(lock: AppLock) {
        if (chooseSource && !note.openedPicker && !note.failed) {
            note.openedPicker = true
            openDocument.launch(
                Intent(Intent.ACTION_OPEN_DOCUMENT)
                    .setType("*/*")
                    .addCategory(Intent.CATEGORY_OPENABLE),
            )
        }
        val uri = note.source?.takeUnless { note.document != null || note.failed } ?: return
        val permit = runCatching { lock.beginAppAction() }.getOrNull() ?: return
        val loaded = withContext(Dispatchers.IO) { readExternalOcNote(this@OpenCloudNoteActivity, uri, permit) }
        if (permit()) {
            note.document = loaded
            note.text = loaded?.text.orEmpty()
            note.failed = loaded == null
        }
    }

    private fun chooseCopyDestination(text: String) {
        if (note.pendingCopy != null) return
        note.text = text
        note.pendingCopy = text
        note.saved = false
        note.copyFailed = false
        createCopy.launch(
            Intent(Intent.ACTION_CREATE_DOCUMENT)
                .setType("application/octet-stream")
                .addCategory(Intent.CATEGORY_OPENABLE)
                .putExtra(Intent.EXTRA_TITLE, note.document?.name),
        )
    }

    private suspend fun saveNoteCopy(lock: AppLock) {
        val uri = note.destination
        val contents = note.pendingCopy
        if (uri == null || contents == null) return
        val source = note.source
        val permit = runCatching { lock.beginAppAction() }.getOrNull() ?: return
        note.writing = true
        try {
            note.saved =
                withContext(Dispatchers.IO) {
                    canWriteExternalNoteCopy(this@OpenCloudNoteActivity, source, uri) &&
                        writeExternalOcNoteCopy(contentResolver, uri, contents, permit)
                }
            note.copyFailed = !note.saved
            if (note.saved) note.lastCopiedText = contents
        } finally {
            note.writing = false
            note.destination = null
            note.pendingCopy = null
        }
    }

    override fun onResume() {
        super.onResume()
        restoreStoredTaskAppearance()
    }

    override fun onDestroy() {
        releasePrivacy?.invoke()
        super.onDestroy()
    }

    private fun admitExternalLaunch(): Uri? {
        if (intent.action != Intent.ACTION_VIEW && intent.action != Intent.ACTION_EDIT) return null
        val read = Intent.FLAG_GRANT_READ_URI_PERMISSION
        return admittedUri(intent, read)?.takeIf { callerCanRead(it, read) }
    }

    private fun callerCanRead(
        uri: Uri,
        mode: Int,
    ): Boolean =
        if (Build.VERSION.SDK_INT >= 35) {
            runCatching { caller?.checkContentUriPermission(uri, mode) == PackageManager.PERMISSION_GRANTED }
                .getOrDefault(false)
        } else {
            true
        }

    private fun admittedUri(
        request: Intent?,
        mode: Int,
    ): Uri? =
        request?.data?.takeIf {
            request.flags and mode != 0 && externalOcNoteUri(packageName, it) && hasOcNoteUriGrant(this, it, mode)
        }

    companion object {
        fun openPickerIntent(context: Context): Intent = Intent(context, OpenCloudNotePickerActivity::class.java)
    }
}

class OpenCloudNotePickerActivity : OpenCloudNoteActivity() {
    override val chooseSource: Boolean = true
}

internal class ExternalOcNoteSession : ViewModel() {
    var openedPicker = false
    var source by mutableStateOf<Uri?>(null)
    var destination by mutableStateOf<Uri?>(null)
    var document by mutableStateOf<ExternalOcNoteDocument?>(null)
    var text by mutableStateOf("")
    var failed by mutableStateOf(false)
    var writing by mutableStateOf(false)
    var saved by mutableStateOf(false)
    var copyFailed by mutableStateOf(false)
    var pendingCopy: String? = null
    var lastCopiedText by mutableStateOf<String?>(null)
}
