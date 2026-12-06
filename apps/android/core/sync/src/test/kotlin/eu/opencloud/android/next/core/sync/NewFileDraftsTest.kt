package eu.opencloud.android.next.core.sync

import androidx.room.Room
import eu.opencloud.android.next.core.database.AccountEntity
import eu.opencloud.android.next.core.database.FileBrowserDatabase
import eu.opencloud.android.next.core.database.FileBrowserStore
import eu.opencloud.android.next.core.database.ResourceEntity
import eu.opencloud.android.next.core.database.SpaceEntity
import eu.opencloud.android.next.core.database.StaleResourceException
import eu.opencloud.android.next.core.model.ResourceKind
import eu.opencloud.android.next.core.model.cacheIdentity
import eu.opencloud.android.next.core.network.OpenCloudError
import eu.opencloud.android.next.core.network.OpenCloudException
import eu.opencloud.android.next.core.network.TransferConflictException
import kotlinx.coroutines.test.runTest
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import java.io.File
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
class NewFileDraftsTest {
    private val context = RuntimeEnvironment.getApplication()
    private val database = Room.inMemoryDatabaseBuilder(context, FileBrowserDatabase::class.java).build()
    private val store = FileBrowserStore(database)
    private val root = NewFileFolder("account", "space", null)
    private val documents = root.copy(parentId = "documents")

    @After fun closeDatabase() {
        database.close()
    }

    @Test fun `offline create reopens and saves exact text without enqueuing a transfer`() =
        runTest {
            insertSpace(root)
            insertResource(documents, ResourceKind.FOLDER)
            val source = "# Review\r\n日本語 🗂\n"
            val initial = NewFileDrafts(context, store).create(documents, "Review.md", "text/markdown", source)

            assertEquals("/documents/Review.md", initial.path)
            assertEquals("text/markdown", initial.mimeType)
            assertEquals(source, initial.text)
            assertEquals("", initial.baseETag)
            val reopened = NewFileDrafts(context, store)
            assertEquals(initial, reopened.load(documents, initial.resourceId))
            val edited = initial.copy(text = source + "\n- Keep trailing space \r\n")
            reopened.save(documents, edited)
            assertEquals(edited, NewFileDrafts(context, store).load(documents, initial.resourceId))
            assertTrue(store.activeTransfers(root.accountId).isEmpty())
        }

    @Test fun `listing uses the original account and folder even when names match`() =
        runTest {
            insertSpace(root)
            val otherAccountDocuments = documents.copy(accountId = "other")
            insertSpace(otherAccountDocuments)
            insertResource(documents, ResourceKind.FOLDER)
            insertResource(otherAccountDocuments, ResourceKind.FOLDER)
            val drafts = NewFileDrafts(context, store)
            val first = drafts.create(documents, "Notes.txt", "text/plain", "one")
            val otherFolder = drafts.create(root, "Notes.txt", "text/plain", "two")
            val otherAccount = drafts.create(otherAccountDocuments, "Notes.txt", "text/plain", "three")
            val reopened = NewFileDrafts(context, store)

            assertEquals(listOf(NewFileDraftEntry(first.resourceId, first.name)), reopened.inventory(documents).entries)
            assertEquals(
                listOf(NewFileDraftEntry(otherFolder.resourceId, otherFolder.name)),
                reopened.inventory(root).entries,
            )
            assertEquals(
                listOf(NewFileDraftEntry(otherAccount.resourceId, otherAccount.name)),
                reopened.inventory(otherAccountDocuments).entries,
            )
            assertTrue(runCatching { reopened.load(otherAccountDocuments, first.resourceId) }.isFailure)
            assertTrue(runCatching { reopened.save(root, first) }.isFailure)
            assertTrue(runCatching { reopened.save(documents, first.copy(path = "/elsewhere/Notes.txt")) }.isFailure)
            assertEquals(first, reopened.load(documents, first.resourceId))
        }

    @Test fun `unreadable drafts leave other drafts available`() =
        runTest {
            insertSpace(root)
            val drafts = NewFileDrafts(context, store)
            val damaged = drafts.create(root, "Damaged.txt", "text/plain", "one")
            val intact = drafts.create(root, "Intact.txt", "text/plain", "two")
            val account = cacheIdentity(root.accountId)
            val space = cacheIdentity(root.spaceId)
            val parent = cacheIdentity("")
            val file =
                File(
                    context.noBackupFilesDir,
                    "text-drafts/$account/$space/new-files/$parent/${damaged.resourceId}.json",
                )
            file.writeText("{")
            val inventory = drafts.inventory(root)
            assertTrue(inventory.hasUnreadableDrafts)
            assertEquals(listOf(NewFileDraftEntry(intact.resourceId, intact.name)), inventory.entries)
        }

    @Test fun `creation refuses a file as parent a missing folder and an invalid filename`() =
        runTest {
            insertSpace(root)
            val nonFolder = root.copy(parentId = "regular-file")
            insertResource(nonFolder, ResourceKind.FILE)
            val drafts = NewFileDrafts(context, store)

            for (invalidFolder in listOf(nonFolder, documents)) {
                val failure =
                    runCatching {
                        drafts.create(
                            invalidFolder,
                            "Notes.txt",
                            "text/plain",
                            "",
                        )
                    }.exceptionOrNull()
                assertTrue(failure is StaleResourceException)
                assertTrue(drafts.inventory(invalidFolder).entries.isEmpty())
            }
            val failure = runCatching { drafts.create(root, "../Notes.txt", "text/plain", "") }.exceptionOrNull()
            assertTrue(failure is IllegalArgumentException)
            assertTrue(drafts.inventory(root).entries.isEmpty())
        }

    @Test fun `inactive account cannot create or reopen drafts`() =
        runTest {
            insertSpace(root)
            val drafts = NewFileDrafts(context, store)
            val existing = drafts.create(root, "Existing.txt", "text/plain", "private")
            database.accountDao().markRemoving(root.accountId)

            assertTrue(runCatching { drafts.create(root, "New.txt", "text/plain", "") }.isFailure)
            val failure = runCatching { drafts.load(root, existing.resourceId) }.exceptionOrNull()
            assertEquals(OpenCloudError.AccessDenied, (failure as? OpenCloudException)?.error)
        }

    @Test fun `publication proves the current folder then creates and verifies the exact draft bytes`() =
        runTest {
            MockWebServer().use { server ->
                insertSpace(root, server.url("/dav/").toString().replace("http:", "https:"))
                insertResource(documents, ResourceKind.FOLDER)
                val drafts = NewFileDrafts(context, store)
                val draft = drafts.create(documents, "Note.md", "text/markdown", "# Team notes\n")
                val before = requireNotNull(store.resource(root.accountId, root.spaceId, "documents"))
                database.resourceDao().update(before.copy(path = "/Renamed", name = "Renamed"))

                server.enqueue(folderProof("different-folder"))
                val wrongParent = runCatching { publish(documents, draft) }.exceptionOrNull()
                assertEquals(OpenCloudError.PreconditionFailed, (wrongParent as? OpenCloudException)?.error)
                assertEquals("PROPFIND", requireNotNull(server.takeRequest(3, TimeUnit.SECONDS)).method)
                assertEquals(1, server.requestCount)

                server.enqueue(folderProof("documents"))
                server.enqueue(MockResponse().setResponseCode(404))
                server.enqueue(MockResponse().setResponseCode(412))
                assertTrue(runCatching { publish(documents, draft) }.exceptionOrNull() is TransferConflictException)
                assertEquals("PROPFIND", requireNotNull(server.takeRequest(3, TimeUnit.SECONDS)).method)
                assertEquals("HEAD", requireNotNull(server.takeRequest(3, TimeUnit.SECONDS)).method)
                assertEquals("*", requireNotNull(server.takeRequest(3, TimeUnit.SECONDS)).getHeader("If-None-Match"))
                assertEquals(draft, drafts.load(documents, draft.resourceId))

                server.enqueue(folderProof("documents"))
                server.enqueue(MockResponse().setResponseCode(404))
                server.enqueue(MockResponse().setResponseCode(201).setHeader("ETag", "\"v1\""))
                server.enqueue(MockResponse().setResponseCode(405))
                server.enqueue(MockResponse().setResponseCode(200).setBody(draft.text).setHeader("ETag", "\"v1\""))
                publish(documents, draft)

                assertEquals("/dav/Renamed", requireNotNull(server.takeRequest(3, TimeUnit.SECONDS)).path?.trimEnd('/'))
                assertEquals("HEAD", requireNotNull(server.takeRequest(3, TimeUnit.SECONDS)).method)
                val put = requireNotNull(server.takeRequest(3, TimeUnit.SECONDS))
                assertEquals("/dav/Renamed/Note.md", put.path)
                assertEquals("*", put.getHeader("If-None-Match"))
                assertEquals(draft.text, put.body.readUtf8())
                assertEquals("PROPFIND", requireNotNull(server.takeRequest(3, TimeUnit.SECONDS)).method)
                assertEquals("GET", requireNotNull(server.takeRequest(3, TimeUnit.SECONDS)).method)
            }
        }

    private suspend fun publish(
        folder: NewFileFolder,
        draft: TextDraft,
    ) {
        val localClient =
            OkHttpClient
                .Builder()
                .addInterceptor { chain ->
                    val request = chain.request()
                    chain.proceed(
                        request
                            .newBuilder()
                            .url(
                                request.url
                                    .newBuilder()
                                    .scheme("http")
                                    .build(),
                            ).build(),
                    )
                }.build()
        NewFilePublication(
            context,
            store,
            authorizationFor = { "Bearer fixture" },
            clientFor = { localClient },
            accountLeaseFor = { { true } },
        ).publish(folder, draft)
    }

    private fun folderProof(id: String): MockResponse =
        MockResponse().setResponseCode(207).setBody(
            """
            <d:multistatus xmlns:d="DAV:" xmlns:oc="http://owncloud.org/ns">
              <d:response><d:href>/dav/Renamed/</d:href><d:propstat><d:prop>
                <d:resourcetype><d:collection/></d:resourcetype><oc:fileid>$id</oc:fileid><oc:name>Renamed</oc:name>
              </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>
            </d:multistatus>
            """.trimIndent(),
        )

    private suspend fun insertSpace(
        folder: NewFileFolder,
        rootUrl: String? = null,
    ) {
        database.accountDao().upsert(
            AccountEntity(
                folder.accountId,
                rootUrl ?: "https://offline.example.invalid",
                "user",
                "User",
                "BASIC",
                false,
            ),
        )
        database.spaceDao().insert(
            SpaceEntity(folder.accountId, folder.spaceId, "Space", "personal", null, null, "root", rootUrl, null, null),
        )
    }

    private suspend fun insertResource(
        folder: NewFileFolder,
        kind: ResourceKind,
    ) {
        val name = requireNotNull(folder.parentId)
        database.resourceDao().insert(
            ResourceEntity(
                accountId = folder.accountId,
                spaceId = folder.spaceId,
                remoteId = name,
                parentId = null,
                path = "/$name",
                name = name,
                kind = kind,
                mimeType = null,
                sizeBytes = 0L,
                eTag = null,
                modifiedAtEpochMillis = 0L,
                createdAtEpochMillis = 0L,
            ),
        )
    }
}
