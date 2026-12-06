package eu.opencloud.android.next.feature.files

import androidx.annotation.StringRes

enum class NewFileType(
    val extension: String,
    val mimeType: String,
    @param:StringRes internal val label: Int,
) {
    Text(".txt", "text/plain", R.string.browser_new_file_text),
    Markdown(".md", "text/markdown", R.string.browser_new_file_markdown),
    OpenCloudNote(".ocnote", "application/octet-stream", R.string.browser_new_file_opencloud_note),
}
