package app.alextran.immich.upload

import androidx.test.ext.junit.runners.AndroidJUnit4
import java.io.File
import java.net.SocketTimeoutException
import java.util.UUID
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.cancelAndJoin
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class ResumableUploadCoordinatorTest {
  @Test
  fun persistedScheduleIsReconciledWithActualWork() {
    val original = temporaryBytes(byteArrayOf(1, 2, 3, 4))
    val recovered = temporaryBytes(byteArrayOf(1, 2, 3, 4))
    val name = "upload-test-${UUID.randomUUID()}"
    val context = uploadTestContext()
    val store = ResumableUploadStore(context, name)
    store.beginUpload(nativeUploadRequest(original))
    store.updateSession("task", "session", 2, 2)
    store.updateResult("task", NativeUploadState.PAUSED)
    val scheduler = RecordingScheduler(scheduled = false)
    val coordinator = ResumableUploadCoordinator(
      ResumableUploadStore(context, name),
      scheduler,
      RecordingTransport(),
    )
    val replacement = nativeUploadRequest(recovered).copy(requiresWifi = true)

    val recoveredResult = coordinator.startOrJoin(replacement)
    val joinedResult = coordinator.startOrJoin(replacement)
    val freshProcessResult = ResumableUploadCoordinator(
      ResumableUploadStore(context, name),
      scheduler,
      RecordingTransport(),
    ).startOrJoin(replacement)

    assertEquals(1, scheduler.enqueues)
    assertEquals("session", store.task("task")?.sessionId)
    assertEquals(2L, recoveredResult.offset)
    assertEquals(recovered.absolutePath, store.task("task")?.request?.filePath)
    assertTrue(store.task("task")?.request?.requiresWifi == true)
    assertEquals(NativeUploadState.PAUSED, joinedResult.state)
    assertEquals(NativeUploadState.PAUSED, freshProcessResult.state)

    scheduler.scheduled = false
    ResumableUploadCoordinator(
      ResumableUploadStore(context, name),
      scheduler,
      RecordingTransport(),
    ).startOrJoin(replacement)
    assertEquals(2, scheduler.enqueues)
  }

  @Test
  fun networkRetryBoundPersistsTerminalFailureAndAllowsLaterResume() {
    val store = newUploadTestStore()
    store.beginUpload(nativeUploadRequest(temporaryBytes(byteArrayOf(1, 2, 3))))
    val scheduler = RecordingScheduler(scheduled = true)
    val transport = RecordingTransport()
    transport.appendHandler = { _, _, _ -> throw SocketTimeoutException("offline") }
    val coordinator = ResumableUploadCoordinator(store, scheduler, transport)

    val outcomes = List(MAX_UPLOAD_ATTEMPTS) { runBlocking { coordinator.executeWorker("task") } }

    assertEquals(List(MAX_UPLOAD_ATTEMPTS - 1) { UploadWorkerOutcome.RETRY }, outcomes.dropLast(1))
    assertEquals(UploadWorkerOutcome.SUCCESS, outcomes.last())
    val failed = store.task("task")?.result
    assertEquals(NativeUploadState.FAILED, failed?.state)
    assertTrue(failed?.errorMessage?.contains("4 attempts") == true)
    assertEquals(MAX_UPLOAD_ATTEMPTS, transport.appends.size)

    scheduler.scheduled = false
    val resumed = coordinator.startOrJoin(nativeUploadRequest(File(store.task("task")?.request?.filePath!!)))
    assertEquals(NativeUploadState.QUEUED, resumed.state)
    assertEquals(1, scheduler.enqueues)
    assertEquals("session", store.task("task")?.sessionId)
    assertFalse(store.task("task")?.result?.state == NativeUploadState.PAUSED)
  }

  @Test
  fun retriesContinueWhileTheServerKeepsReceivingBytes() {
    val store = newUploadTestStore()
    store.beginUpload(nativeUploadRequest(temporaryBytes(ByteArray(10))))
    val transport = RecordingTransport()
    var committed = 0L
    transport.inspectHandler = { task -> UploadInspection(committed, task.request.fileSize, task.chunkSize) }
    transport.appendHandler = { _, _, _ ->
      committed += 1
      throw SocketTimeoutException("slow uplink")
    }
    val coordinator = ResumableUploadCoordinator(store, RecordingScheduler(scheduled = true), transport)

    val outcomes = List(MAX_UPLOAD_ATTEMPTS * 2) { runBlocking { coordinator.executeWorker("task") } }

    assertTrue(outcomes.all { it == UploadWorkerOutcome.RETRY })
    assertEquals(NativeUploadState.PAUSED, store.task("task")?.result?.state)
  }

  @Test
  fun stoppingTheWorkerCancelsTheTransferWithoutSpendingAnAttempt() {
    val store = newUploadTestStore()
    store.beginUpload(nativeUploadRequest(temporaryBytes(ByteArray(4))))
    val transport = RecordingTransport(chunkBytes = 2)
    val started = CountDownLatch(1)
    val release = CountDownLatch(1)
    val finished = CountDownLatch(1)
    transport.appendHandler = { _, offset, length ->
      started.countDown()
      release.await(5, TimeUnit.SECONDS)
      finished.countDown()
      AppendResponse.Accepted(offset + length)
    }
    val coordinator = ResumableUploadCoordinator(store, RecordingScheduler(scheduled = true), transport)

    runBlocking {
      val worker = launch(Dispatchers.IO) { coordinator.executeWorker("task") }
      assertTrue(started.await(5, TimeUnit.SECONDS))
      worker.cancelAndJoin()
      release.countDown()
      assertTrue(finished.await(5, TimeUnit.SECONDS))
    }
    Thread.sleep(200)

    assertEquals(listOf("task"), transport.cancelled.toList())
    assertEquals(1, transport.appends.size)
    assertEquals(0, store.task("task")?.failedAttempts)
    assertFalse(store.task("task")?.result?.state?.isTerminal == true)
  }

  @Test
  fun terminalResultsStartFreshWorkAndRevalidateWithTheServer() {
    for (state in listOf(NativeUploadState.COMPLETED, NativeUploadState.UNSUPPORTED)) {
      val store = newUploadTestStore()
      val request = nativeUploadRequest(temporaryBytes(byteArrayOf(1, 2, 3)))
      store.beginUpload(request)
      if (state == NativeUploadState.COMPLETED) {
        store.updateSession("task", "deleted-asset", 3, 3)
      }
      store.updateResult("task", state, offset = 3, assetId = "stale-asset")
      val scheduler = RecordingScheduler(scheduled = true).apply { running = true }
      val transport = RecordingTransport(chunkBytes = 3)
      transport.inspectHandler = { throw MissingUploadSessionException() }
      val coordinator = ResumableUploadCoordinator(store, scheduler, transport)

      val restarted = coordinator.startOrJoin(request)
      assertEquals(NativeUploadState.QUEUED, restarted.state)
      assertEquals(null, restarted.assetId)
      assertEquals(1, scheduler.enqueues)
      assertTrue(scheduler.reconciledWifiRequirements.isEmpty())

      val outcome = runBlocking { coordinator.executeWorker("task") }
      assertEquals(UploadWorkerOutcome.SUCCESS, outcome)
      assertEquals(NativeUploadState.COMPLETED, store.task("task")?.result?.state)
      assertEquals("asset", store.task("task")?.result?.assetId)
      assertEquals(1, transport.creates)
    }
  }

  @Test
  fun refreshedWifiPolicyUpdatesPendingWorkWithoutReplacingRunningWork() {
    val file = temporaryBytes(byteArrayOf(1, 2, 3, 4))
    val request = nativeUploadRequest(file).copy(requiresWifi = true)
    val store = newUploadTestStore()
    store.beginUpload(request)
    store.updateSession("task", "session", 2, 2)
    store.updateResult("task", NativeUploadState.PAUSED)
    val scheduler = RecordingScheduler(scheduled = true)
    val coordinator = ResumableUploadCoordinator(store, scheduler, RecordingTransport())

    coordinator.startOrJoin(request.copy(requiresWifi = false))

    assertEquals(listOf(false), scheduler.reconciledWifiRequirements)
    assertEquals(0, scheduler.enqueues)
    assertEquals("session", store.task("task")?.sessionId)
    assertEquals(2L, store.task("task")?.result?.offset)

    scheduler.running = true
    coordinator.startOrJoin(request.copy(requiresWifi = true))

    assertEquals(listOf(false), scheduler.reconciledWifiRequirements)
    assertEquals(0, scheduler.enqueues)
    assertTrue(store.task("task")?.request?.requiresWifi == true)
  }

  private fun temporaryBytes(bytes: ByteArray): File =
    File.createTempFile("coordinator", ".bin", uploadTestContext().cacheDir).apply {
      writeBytes(bytes)
      deleteOnExit()
    }
}

private class RecordingScheduler(
  var scheduled: Boolean,
) : ResumableUploadWorkScheduler {
  var enqueues = 0
  var running = false
  val reconciledWifiRequirements = mutableListOf<Boolean>()
  val cancelledTasks = mutableListOf<String>()

  override fun enqueue(clientTaskId: String, requiresWifi: Boolean) {
    enqueues += 1
    scheduled = true
  }

  override fun cancel(clientTaskId: String) {
    cancelledTasks.add(clientTaskId)
  }

  override fun reconcile(clientTaskId: String, requiresWifi: Boolean): Boolean {
    if (scheduled && !running) reconciledWifiRequirements.add(requiresWifi)
    return scheduled
  }
}
