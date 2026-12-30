package app.alextran.immich.upload

import androidx.test.ext.junit.runners.AndroidJUnit4
import java.io.File
import java.net.SocketTimeoutException
import java.util.UUID
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class ResumableUploadEngineTest {
  @Test
  fun appendsSequentialChunksAndReportsCumulativeOffset() {
    val bytes = byteArrayOf(0, 1, 2, 3, 4, 5, 6, 7, 8, 9)
    val file = temporaryBytes(bytes)
    val store = newUploadTestStore()
    store.beginUpload(nativeUploadRequest(file))
    val transport = RecordingTransport(chunkBytes = 3)
    val updates = mutableListOf<NativeUploadResult>()

    val result = ResumableUploadEngine(store, transport) { updates.add(it) }.execute("task")

    assertEquals(NativeUploadState.COMPLETED, result.state)
    assertEquals(10L, result.offset)
    assertEquals("asset", result.assetId)
    assertEquals(listOf(0L, 3L, 6L, 9L), transport.appends.map { it.offset })
    assertArrayEquals(bytes, transport.appends.flatMap { it.bytes.toList() }.toByteArray())
    assertTrue(updates.filter { it.state == NativeUploadState.RUNNING }.map { it.offset }.containsAll(listOf(3L, 6L, 9L, 10L)))
    assertEquals(1, transport.creates)
  }

  @Test
  fun conflictUsesAuthoritativeOffsetAndStreamsRemainingBytes() {
    val bytes = byteArrayOf(10, 11, 12, 13, 14, 15, 16)
    val file = temporaryBytes(bytes)
    val store = newUploadTestStore()
    store.beginUpload(nativeUploadRequest(file))
    val transport = RecordingTransport(chunkBytes = 3)
    var conflicted = false
    transport.appendHandler = { _, offset, length ->
      if (!conflicted) {
        conflicted = true
        AppendResponse.Conflict(3)
      } else {
        AppendResponse.Accepted(offset + length, if (offset + length == 7L) "asset" else null)
      }
    }

    val result = ResumableUploadEngine(store, transport).execute("task")

    assertEquals(NativeUploadState.COMPLETED, result.state)
    assertTrue(conflicted)
    assertEquals(listOf(0L, 3L, 6L), transport.appends.map { it.offset })
    assertArrayEquals(byteArrayOf(10, 11, 12), transport.appends[0].bytes)
    assertArrayEquals(byteArrayOf(13, 14, 15), transport.appends[1].bytes)
    assertArrayEquals(byteArrayOf(16), transport.appends[2].bytes)
  }

  @Test
  fun repeatedConflictsWithoutProgressFailInsteadOfLooping() {
    val store = newUploadTestStore()
    store.beginUpload(nativeUploadRequest(temporaryBytes(byteArrayOf(1, 2, 3))))
    val transport = RecordingTransport()
    transport.appendHandler = { _, _, _ -> AppendResponse.Conflict(0) }

    val result = ResumableUploadEngine(store, transport).execute("task")

    assertEquals(NativeUploadState.FAILED, result.state)
    assertEquals(0L, result.offset)
    assertEquals(MAX_UPLOAD_CONFLICTS_WITHOUT_PROGRESS, transport.appends.size)
    assertTrue(result.errorMessage?.contains("same upload offset") == true)
  }

  @Test
  fun recoveredSessionUsesHeadAndSkipsCommittedBytes() {
    val bytes = byteArrayOf(0, 2, 4, 6, 8, 10)
    val file = temporaryBytes(bytes)
    val store = newUploadTestStore()
    store.beginUpload(nativeUploadRequest(file))
    store.updateSession("task", "session", 2, 3)
    store.updateResult("task", NativeUploadState.PAUSED)
    val transport = RecordingTransport()

    val result = ResumableUploadEngine(store, transport).execute("task")

    assertEquals(NativeUploadState.COMPLETED, result.state)
    assertEquals(0, transport.creates)
    assertEquals(1, transport.inspections)
    assertEquals(listOf(3L, 5L), transport.appends.map { it.offset })
    assertArrayEquals(byteArrayOf(6, 8), transport.appends[0].bytes)
    assertArrayEquals(byteArrayOf(10), transport.appends[1].bytes)
  }

  @Test
  fun networkFailurePausesAndNextAttemptInspectsBeforeRetrying() {
    val bytes = byteArrayOf(1, 3, 5, 7, 9)
    val file = temporaryBytes(bytes)
    val name = "upload-test-${UUID.randomUUID()}"
    val context = uploadTestContext()
    val store = ResumableUploadStore(context, name)
    store.beginUpload(nativeUploadRequest(file))
    val transport = RecordingTransport(chunkBytes = 2)
    transport.appendHandler = { _, _, _ -> throw SocketTimeoutException("offline") }

    assertThrows(RetryableUploadException::class.java) {
      ResumableUploadEngine(store, transport).execute("task")
    }
    assertEquals(NativeUploadState.PAUSED, store.task("task")?.result?.state)
    assertEquals(0L, store.task("task")?.result?.offset)
    assertEquals(1, transport.creates)

    transport.appendHandler = { task, offset, length ->
      AppendResponse.Accepted(offset + length, if (offset + length == task.request.fileSize) "asset" else null)
    }
    val recoveredStore = ResumableUploadStore(context, name)
    val result = ResumableUploadEngine(recoveredStore, transport).execute("task")

    assertEquals(NativeUploadState.COMPLETED, result.state)
    assertEquals(1, transport.creates)
    assertEquals(1, transport.inspections)
    assertEquals(listOf(0L, 0L, 2L, 4L), transport.appends.map { it.offset })
  }

  @Test
  fun cancellationDuringInterruptedAppendPreservesServerProgress() {
    val file = temporaryBytes(byteArrayOf(2, 4, 6, 8))
    val store = newUploadTestStore()
    store.beginUpload(nativeUploadRequest(file))
    store.updateSession("task", "session", 2, 1)
    store.updateResult("task", NativeUploadState.RUNNING)
    val transport = RecordingTransport()
    transport.appendHandler = { _, _, _ ->
      store.cancel("task")
      throw SocketTimeoutException("cancelled")
    }

    val result = ResumableUploadEngine(store, transport).execute("task")

    assertEquals(NativeUploadState.CANCELLED, result.state)
    assertEquals(1L, result.offset)
    assertEquals("session", store.task("task")?.sessionId)
    assertEquals(0, transport.creates)
    assertEquals(1L, transport.appends.single().offset)
  }

  @Test
  fun finalNoContentUsesCompletedCreateLookup() {
    val file = temporaryBytes(byteArrayOf(1, 2, 3))
    val store = newUploadTestStore()
    store.beginUpload(nativeUploadRequest(file))
    val transport = RecordingTransport(chunkBytes = 3)
    transport.createHandler = {
      if (transport.creates == 1) {
        UploadSession("session", 3, 0, "active", null)
      } else {
        UploadSession(null, 3, 3, "completed", "recovered-asset")
      }
    }
    transport.appendHandler = { _, offset, length -> AppendResponse.Accepted(offset + length) }

    val result = ResumableUploadEngine(store, transport).execute("task")

    assertEquals(NativeUploadState.COMPLETED, result.state)
    assertEquals("recovered-asset", result.assetId)
    assertEquals(2, transport.creates)
  }

  @Test
  fun transientServerResponsePausesAndRecoversOnNextAttempt() {
    val file = temporaryBytes(byteArrayOf(1, 2, 3))
    val store = newUploadTestStore()
    store.beginUpload(nativeUploadRequest(file))
    val transport = RecordingTransport(chunkBytes = 3)
    transport.appendHandler = { _, _, _ ->
      throw UploadHttpException(UploadHttpOperation.APPEND, 503)
    }

    assertThrows(RetryableUploadException::class.java) {
      ResumableUploadEngine(store, transport).execute("task")
    }
    assertEquals(NativeUploadState.PAUSED, store.task("task")?.result?.state)

    transport.appendHandler = { task, offset, length ->
      AppendResponse.Accepted(offset + length, if (offset + length == task.request.fileSize) "asset" else null)
    }
    val result = ResumableUploadEngine(store, transport).execute("task")

    assertEquals(NativeUploadState.COMPLETED, result.state)
    assertEquals(1, transport.creates)
    assertEquals(1, transport.inspections)
  }

  @Test
  fun sessionLostDuringAppendIsRecreatedOnNextAttempt() {
    val store = newUploadTestStore()
    store.beginUpload(nativeUploadRequest(temporaryBytes(byteArrayOf(1, 2, 3, 4))))
    val transport = RecordingTransport(chunkBytes = 4)
    val accept = transport.appendHandler
    transport.appendHandler = { _, _, _ -> throw MissingUploadSessionException() }

    assertThrows(RetryableUploadException::class.java) {
      ResumableUploadEngine(store, transport).execute("task")
    }
    assertEquals(null, store.task("task")?.sessionId)

    transport.appendHandler = accept
    val result = ResumableUploadEngine(store, transport).execute("task")

    assertEquals(NativeUploadState.COMPLETED, result.state)
    assertEquals(2, transport.creates)
  }

  @Test
  fun onlyUnsupportedCapabilityGetsFallbackState() {
    val unsupportedStore = newUploadTestStore()
    unsupportedStore.beginUpload(nativeUploadRequest(temporaryBytes(byteArrayOf(1))))
    val unsupportedTransport = RecordingTransport()
    unsupportedTransport.createHandler = { throw UnsupportedUploadException() }
    val unsupported = ResumableUploadEngine(unsupportedStore, unsupportedTransport).execute("task")
    assertEquals(NativeUploadState.UNSUPPORTED, unsupported.state)

    val unauthorizedStore = newUploadTestStore()
    unauthorizedStore.beginUpload(nativeUploadRequest(temporaryBytes(byteArrayOf(1))))
    val unauthorizedTransport = RecordingTransport()
    unauthorizedTransport.createHandler = {
      throw UploadHttpException(UploadHttpOperation.CREATE, 401)
    }
    val unauthorized = ResumableUploadEngine(unauthorizedStore, unauthorizedTransport).execute("task")
    assertEquals(NativeUploadState.FAILED, unauthorized.state)
  }

  @Test
  fun missingFileFailsWithoutCreatingSessionOrRetrying() {
    val file = temporaryBytes(byteArrayOf(1, 2))
    val store = newUploadTestStore()
    store.beginUpload(nativeUploadRequest(file))
    assertTrue(file.delete())
    val transport = RecordingTransport()

    val result = ResumableUploadEngine(store, transport).execute("task")

    assertEquals(NativeUploadState.FAILED, result.state)
    assertEquals(0, transport.creates)
    assertFalse(transport.appends.isNotEmpty())
  }

  private fun temporaryBytes(bytes: ByteArray): File =
    File.createTempFile("engine", ".bin", uploadTestContext().cacheDir).apply {
      writeBytes(bytes)
      deleteOnExit()
    }
}
