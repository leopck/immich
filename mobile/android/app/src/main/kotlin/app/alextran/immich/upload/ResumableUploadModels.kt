package app.alextran.immich.upload

import kotlinx.serialization.Serializable

@Serializable
internal data class NativeUploadRequest(
  val clientTaskId: String,
  val serverEndpoint: String,
  val headers: Map<String, String>,
  val filePath: String,
  val originalFileName: String,
  val fileSize: Long,
  val checksum: String,
  val fields: Map<String, String>,
  val requiresWifi: Boolean,
)

@Serializable
internal enum class NativeUploadState {
  QUEUED,
  RUNNING,
  PAUSED,
  COMPLETED,
  FAILED,
  CANCELLED,
  UNSUPPORTED;

  val isTerminal: Boolean
    get() = this == COMPLETED || this == FAILED || this == CANCELLED || this == UNSUPPORTED
}

@Serializable
internal data class NativeUploadResult(
  val clientTaskId: String,
  val state: NativeUploadState,
  val offset: Long,
  val totalBytes: Long,
  val assetId: String? = null,
  val errorMessage: String? = null,
)

@Serializable
internal data class PersistedUploadTask(
  val request: NativeUploadRequest,
  val result: NativeUploadResult,
  val sessionId: String? = null,
  val chunkSize: Long = 0,
  val scheduled: Boolean = false,
  val authBinding: String? = null,
  val createdAt: Long = System.currentTimeMillis(),
)

internal data class UploadStart(
  val task: PersistedUploadTask,
  val schedule: Boolean,
)

internal fun ResumableUploadRequest.toNativeRequest() = NativeUploadRequest(
  clientTaskId = clientTaskId,
  serverEndpoint = serverEndpoint,
  headers = headers,
  filePath = filePath,
  originalFileName = originalFileName,
  fileSize = fileSize,
  checksum = checksum,
  fields = fields,
  requiresWifi = requiresWifi,
)

internal fun NativeUploadResult.toPigeonResult() = ResumableUploadResult(
  clientTaskId = clientTaskId,
  state = ResumableUploadState.valueOf(state.name),
  offset = offset,
  totalBytes = totalBytes,
  assetId = assetId,
  errorMessage = errorMessage,
)

internal fun NativeUploadResult.toProgress() = ResumableUploadProgress(
  clientTaskId = clientTaskId,
  offset = offset,
  totalBytes = totalBytes,
)
