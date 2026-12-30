package app.alextran.immich.upload

import androidx.test.ext.junit.runners.AndroidJUnit4
import java.io.File
import java.util.UUID
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class ResumableUploadStoreTest {
  @Test
  fun duplicateJoinUsesOneScheduleAndRefreshesRecoveredRequest() {
    val source = temporaryBytes("source", byteArrayOf(0, 1, 2, 3, 4, 5, 6))
    val recovered = temporaryBytes("recovered", byteArrayOf(0, 1, 2, 3, 4, 5, 6))
    val name = "upload-test-${UUID.randomUUID()}"
    val context = uploadTestContext()
    val store = ResumableUploadStore(context, name)
    val request = nativeUploadRequest(source)
    assertTrue(store.beginUpload(request).schedule)
    assertFalse(store.beginUpload(request).schedule)
    store.updateSession(request.clientTaskId, "session", 3, 4)
    store.updateResult(request.clientTaskId, NativeUploadState.PAUSED)

    val replacement = nativeUploadRequest(recovered).copy(
      headers = mapOf("Authorization" to "refreshed-token"),
      requiresWifi = true,
    )
    val joined = ResumableUploadStore(context, name).beginUpload(replacement)

    assertFalse(joined.schedule)
    val task = joined.task
    assertEquals(recovered.absolutePath, task.request.filePath)
    assertEquals("refreshed-token", task.request.headers["Authorization"])
    assertTrue(task.request.requiresWifi)
    assertEquals("session", task.sessionId)
    assertEquals(4L, task.result.offset)
    assertEquals(NativeUploadState.PAUSED, task.result.state)
    assertEquals(1, store.tasks().size)
  }

  @Test
  fun cancelledUploadResumesWithoutDeletingSessionOrOffset() {
    val original = temporaryBytes("original", byteArrayOf(0, 1, 2, 3, 4, 5))
    val restored = temporaryBytes("restored", byteArrayOf(0, 1, 2, 3, 4, 5))
    val name = "upload-test-${UUID.randomUUID()}"
    val context = uploadTestContext()
    val store = ResumableUploadStore(context, name)
    store.beginUpload(nativeUploadRequest(original))
    store.updateSession("task", "session", 2, 3)
    store.updateResult("task", NativeUploadState.RUNNING)

    val cancelled = store.cancel("task")
    assertEquals(NativeUploadState.CANCELLED, cancelled?.result?.state)
    assertEquals(3L, cancelled?.result?.offset)
    assertEquals("session", cancelled?.sessionId)

    val replacement = nativeUploadRequest(restored).copy(requiresWifi = true)
    val resumed = ResumableUploadStore(context, name).beginUpload(replacement)

    assertTrue(resumed.schedule)
    assertEquals(NativeUploadState.QUEUED, resumed.task.result.state)
    assertEquals(3L, resumed.task.result.offset)
    assertEquals("session", resumed.task.sessionId)
    assertEquals(restored.absolutePath, resumed.task.request.filePath)
    assertTrue(resumed.task.request.requiresWifi)
  }

  @Test
  fun startingAnUploadForgetsOtherFinishedUploads() {
    val file = temporaryBytes("finished", byteArrayOf(1, 2, 3))
    val store = newUploadTestStore()
    listOf("finished", "active", "next").forEach { id ->
      store.beginUpload(nativeUploadRequest(file).copy(clientTaskId = id))
      if (id == "finished") store.updateResult(id, NativeUploadState.COMPLETED, 3, "asset")
    }

    assertEquals(setOf("active", "next"), store.tasks().map { it.request.clientTaskId }.toSet())
    assertEquals(null, store.task("finished"))
  }

  @Test
  fun joinRejectsDifferentFileIdentity() {
    val file = temporaryBytes("identity", byteArrayOf(1, 2, 3))
    val store = newUploadTestStore()
    store.beginUpload(nativeUploadRequest(file))
    val different = nativeUploadRequest(file).copy(checksum = "b".repeat(40))

    assertThrows(IllegalArgumentException::class.java) { store.beginUpload(different) }
    assertEquals("a".repeat(40), store.task("task")?.request?.checksum)
  }

  private fun temporaryBytes(prefix: String, bytes: ByteArray): File =
    File.createTempFile(prefix, ".bin", uploadTestContext().cacheDir).apply {
      writeBytes(bytes)
      deleteOnExit()
    }
}
