package app.alextran.immich.upload

import java.io.File
import java.io.IOException

internal const val MAX_UPLOAD_CONFLICTS_WITHOUT_PROGRESS = 3

internal class RetryableUploadException(cause: Exception) :
  UploadFailure("The upload needs another network attempt", cause)

internal class ResumableUploadEngine(
  private val store: ResumableUploadStore,
  private val transport: ResumableUploadTransport,
  private val isStopped: () -> Boolean = { false },
  private val onUpdate: (NativeUploadResult) -> Unit = {},
) {
  fun execute(clientTaskId: String): NativeUploadResult {
    try {
      return executeTask(clientTaskId)
    } catch (error: Exception) {
      val current = store.task(clientTaskId)
      if (current == null || current.result.state == NativeUploadState.CANCELLED) {
        return current?.result ?: throw error
      }
      val result = when (error) {
        is RetryableUploadException -> throw error
        is MissingUploadSessionException -> {
          onUpdate(store.clearSession(clientTaskId).result)
          throw RetryableUploadException(error)
        }
        is UploadHttpException -> if (error.isRetryable) {
          val paused = store.updateResult(clientTaskId, NativeUploadState.PAUSED).result
          onUpdate(paused)
          throw RetryableUploadException(error)
        } else {
          store.updateResult(
            clientTaskId,
            NativeUploadState.FAILED,
            errorMessage = error.message,
          ).result
        }
        is UnsupportedUploadException -> store.updateResult(
          clientTaskId,
          NativeUploadState.UNSUPPORTED,
          errorMessage = error.message,
        ).result
        is IOException -> {
          val paused = store.updateResult(clientTaskId, NativeUploadState.PAUSED).result
          onUpdate(paused)
          throw RetryableUploadException(error)
        }
        else -> store.updateResult(
          clientTaskId,
          NativeUploadState.FAILED,
          errorMessage = error.message ?: error.javaClass.simpleName,
        ).result
      }
      onUpdate(result)
      return result
    }
  }

  private fun executeTask(clientTaskId: String): NativeUploadResult {
    var task = requireTask(clientTaskId)
    if (task.result.state == NativeUploadState.CANCELLED) return task.result
    validateRequest(task.request)

    task = store.updateResult(clientTaskId, NativeUploadState.RUNNING)
    onUpdate(task.result)

    if (task.sessionId != null) {
      try {
        val inspection = transport.inspect(task)
        task = requireActiveTask(clientTaskId)
        require(inspection.totalBytes == task.request.fileSize) { "The upload session length changed" }
        validateOffset(inspection.offset, task.request.fileSize)
        require(inspection.chunkSize > 0) { "The upload session returned an invalid chunk size" }
        task = store.updateSession(
          clientTaskId,
          requireNotNull(task.sessionId),
          inspection.chunkSize,
          inspection.offset,
        )
        onUpdate(task.result)
        if (inspection.isComplete) {
          return complete(task, task.sessionId)
        }
      } catch (_: MissingUploadSessionException) {
        requireActiveTask(clientTaskId)
        task = store.clearSession(clientTaskId)
        onUpdate(task.result)
      }
    }
    if (task.sessionId == null) {
      val session = transport.createOrRecover(task)
      task = requireActiveTask(clientTaskId)
      if (session.status == "completed" || session.status == "duplicate") {
        return complete(task, session.assetId)
      }
      require(session.status == "active") { "The server returned an invalid upload session status" }
      val sessionId = requireNotNull(session.sessionId) { "The upload session did not include an identifier" }
      validateOffset(session.offset, task.request.fileSize)
      require(session.chunkSize > 0) { "The upload session returned an invalid chunk size" }
      task = store.updateSession(clientTaskId, sessionId, session.chunkSize, session.offset)
      onUpdate(task.result)
    }

    var conflictsWithoutProgress = 0
    while (task.result.offset < task.request.fileSize) {
      task = requireActiveTask(clientTaskId)
      validateRequest(task.request)
      val offset = task.result.offset
      val length = minOf(task.chunkSize, task.request.fileSize - offset)
      require(length > 0) { "The upload session returned an invalid chunk size" }
      when (val response = transport.append(task, offset, length)) {
        is AppendResponse.Conflict -> {
          requireActiveTask(clientTaskId)
          validateOffset(response.offset, task.request.fileSize)
          conflictsWithoutProgress = if (response.offset > offset) 0 else conflictsWithoutProgress + 1
          if (conflictsWithoutProgress >= MAX_UPLOAD_CONFLICTS_WITHOUT_PROGRESS) {
            throw UploadFailure("The server repeatedly rejected the same upload offset")
          }
          task = store.updateSession(
            clientTaskId,
            requireNotNull(task.sessionId),
            task.chunkSize,
            response.offset,
          )
          onUpdate(task.result)
        }
        is AppendResponse.Accepted -> {
          conflictsWithoutProgress = 0
          task = requireActiveTask(clientTaskId)
          require(response.offset == offset + length) { "The server acknowledged an invalid upload offset" }
          task = store.updateResult(clientTaskId, NativeUploadState.RUNNING, response.offset)
          onUpdate(task.result)
          if (response.offset == task.request.fileSize && response.assetId != null) {
            return complete(task, response.assetId)
          }
        }
      }
    }

    return lookupCompletedAsset(requireActiveTask(clientTaskId))
  }

  private fun lookupCompletedAsset(task: PersistedUploadTask): NativeUploadResult {
    val session = transport.createOrRecover(task)
    val current = requireActiveTask(task.request.clientTaskId)
    require(session.status == "completed" || session.status == "duplicate") {
      "The upload reached its full length without completing"
    }
    return complete(current, session.assetId)
  }

  private fun complete(task: PersistedUploadTask, assetId: String?): NativeUploadResult {
    requireActiveTask(task.request.clientTaskId)
    require(!assetId.isNullOrBlank()) { "The completed upload did not include an asset identifier" }
    val result = store.updateResult(
      task.request.clientTaskId,
      NativeUploadState.COMPLETED,
      task.request.fileSize,
      assetId,
    ).result
    onUpdate(result)
    return result
  }

  private fun requireTask(clientTaskId: String): PersistedUploadTask =
    requireNotNull(store.task(clientTaskId)) { "The upload task no longer exists" }

  private fun requireActiveTask(clientTaskId: String): PersistedUploadTask {
    val task = requireTask(clientTaskId)
    if (task.result.state == NativeUploadState.CANCELLED) throw UploadCancelledException()
    if (isStopped()) throw RetryableUploadException(IOException("The upload worker was stopped"))
    require(!task.result.state.isTerminal) { "The upload task has already reached a terminal state" }
    return task
  }

  private fun validateRequest(request: NativeUploadRequest) {
    require(request.clientTaskId.isNotBlank()) { "The upload task identifier is empty" }
    require(request.fileSize > 0) { "The upload file is empty" }
    require(request.checksum.matches(Regex("[0-9a-f]{40}"))) { "The upload checksum is invalid" }
    val file = File(request.filePath)
    if (!file.isFile) throw UploadFailure("The upload file is unavailable")
    if (file.length() != request.fileSize) throw UploadFailure("The upload file size changed")
  }

  private fun validateOffset(offset: Long, totalBytes: Long) {
    require(offset in 0..totalBytes) { "The upload session returned an invalid offset" }
  }
}

private class UploadCancelledException : UploadFailure("The upload was cancelled")
