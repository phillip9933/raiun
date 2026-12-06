package eu.opencloud.android.next.core.sync

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner

@RunWith(RobolectricTestRunner::class)
class FileShortcutTargetTest {
    @Test fun `file URI round trips and is distinct across kinds accounts and spaces`() {
        val file = FileShortcutTarget("account/a", "space!root", "file 日本語")
        assertEquals(file, FileShortcutTarget.parse(file.uri().toString()))
        assertNull(FolderShortcutTarget.parse(file.uri().toString()))
        assertNotEquals(FolderShortcutTarget(file.account, file.space, file.file).shortcutId(), file.shortcutId())
        assertNotEquals(file.copy(account = "elsewhere").shortcutId(), file.shortcutId())
        assertNotEquals(file.copy(space = "elsewhere").shortcutId(), file.shortcutId())
    }

    @Test fun `rejects aliases unrelated URI kinds and extra fields`() {
        listOf(
            null,
            "raiun-folder://folder/v1/a/s/f",
            "https://file/v1/a/s/f",
            "raiun-folder://file/v2/a/s/f",
            "raiun-folder://file/v1/a/s",
            "raiun-folder://f%69le/v1/a/s/f",
            "raiun-folder://file/v1/a/s/%66",
            "raiun-folder://file/v1/a//s/f",
            "raiun-folder://file/v1/a/s/f/",
            "raiun-folder://file/v1/a/s/%00",
            "raiun-folder://file/v1/a/s/f?token=synthetic",
            "raiun-folder://file/v1/a/s/f#extra",
        ).forEach { assertNull(FileShortcutTarget.parse(it)) }
    }
}
