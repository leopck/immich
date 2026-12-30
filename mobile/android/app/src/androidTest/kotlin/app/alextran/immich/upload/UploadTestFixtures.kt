package app.alextran.immich.upload

import android.content.Context
import androidx.test.platform.app.InstrumentationRegistry
import java.io.File
import java.util.Collections
import java.util.UUID
import okio.Buffer

internal fun uploadTestContext(): Context = InstrumentationRegistry.getInstrumentation().targetContext

internal fun newUploadTestStore(): ResumableUploadStore =
  ResumableUploadStore(uploadTestContext(), "upload-test-${UUID.randomUUID()}")

internal fun nativeUploadRequest(
  file: File,
  taskId: String = "task",
  endpoint: String = "http://localhost/api",
): NativeUploadRequest = NativeUploadRequest(
  clientTaskId = taskId,
  serverEndpoint = endpoint,
  headers = mapOf("Authorization" to "test-token", "X-Custom" to "custom-value"),
  filePath = file.absolutePath,
  originalFileName = file.name,
  fileSize = file.length(),
  checksum = "a".repeat(40),
  fields = mapOf(
    "fileCreatedAt" to "2026-01-01T00:00:00.000Z",
    "fileModifiedAt" to "2026-01-01T00:00:00.000Z",
    "isFavorite" to "true",
    "duration" to "123",
    "metadata" to "[]",
    "deviceAssetId" to "legacy-asset-id",
    "deviceId" to "legacy-device-id",
  ),
  requiresWifi = false,
)

internal data class RecordedAppend(
  val offset: Long,
  val bytes: ByteArray,
)

internal class RecordingTransport(
  chunkBytes: Long = DEFAULT_UPLOAD_CHUNK_SIZE,
) : ResumableUploadTransport {
  val appends = mutableListOf<RecordedAppend>()
  val cancelled: MutableList<String> = Collections.synchronizedList(mutableListOf())
  var creates = 0
  var inspections = 0
  var createHandler: (PersistedUploadTask) -> UploadSession = { task ->
    UploadSession("session", chunkBytes, task.result.offset, "active", null)
  }
  var inspectHandler: (PersistedUploadTask) -> UploadInspection = { task ->
    UploadInspection(task.result.offset, task.request.fileSize, task.chunkSize)
  }
  var appendHandler: (PersistedUploadTask, Long, Long) -> AppendResponse = { task, offset, length ->
    AppendResponse.Accepted(
      offset + length,
      if (offset + length == task.request.fileSize) "asset" else null,
    )
  }

  override fun createOrRecover(task: PersistedUploadTask): UploadSession {
    creates += 1
    return createHandler(task)
  }

  override fun inspect(task: PersistedUploadTask): UploadInspection {
    inspections += 1
    return inspectHandler(task)
  }

  override fun append(task: PersistedUploadTask, offset: Long, length: Long): AppendResponse {
    val buffer = Buffer()
    FileSliceRequestBody(File(task.request.filePath), offset, length).writeTo(buffer)
    appends.add(RecordedAppend(offset, buffer.readByteArray()))
    return appendHandler(task, offset, length)
  }

  override fun cancel(clientTaskId: String) {
    cancelled.add(clientTaskId)
  }
}
