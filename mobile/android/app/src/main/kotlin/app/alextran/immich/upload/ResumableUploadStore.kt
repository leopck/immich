package app.alextran.immich.upload

import android.content.Context
import android.content.SharedPreferences
import kotlinx.serialization.json.Json

internal class ResumableUploadStore(
  context: Context,
  preferencesName: String = PREFERENCES_NAME,
) {
  private val preferences: SharedPreferences =
    context.applicationContext.getSharedPreferences(preferencesName, Context.MODE_PRIVATE)
  private val json = Json { ignoreUnknownKeys = true }

  fun beginUpload(request: NativeUploadRequest, authBinding: String? = null): UploadStart = synchronized(storeLock) {
    val existing = read(request.clientTaskId)
    removeFinishedTasks(except = request.clientTaskId)
    if (existing == null) {
      val task = PersistedUploadTask(
        request = request,
        result = NativeUploadResult(
          clientTaskId = request.clientTaskId,
          state = NativeUploadState.QUEUED,
          offset = 0,
          totalBytes = request.fileSize,
        ),
        authBinding = authBinding,
      )
      write(task)
      return@synchronized UploadStart(task, true)
    }
    require(existing.request.checksum == request.checksum && existing.request.fileSize == request.fileSize) {
      "The upload task identity does not match its persisted file"
    }

    val restart = existing.result.state.isTerminal
    val task = existing.copy(
      request = request,
      authBinding = authBinding,
      result = existing.result.copy(
        state = if (restart) NativeUploadState.QUEUED else existing.result.state,
        offset = if (existing.sessionId == null) 0 else existing.result.offset,
        totalBytes = request.fileSize,
        assetId = if (restart) null else existing.result.assetId,
        errorMessage = if (restart) null else existing.result.errorMessage,
      ),
      failedAttempts = if (restart) 0 else existing.failedAttempts,
    )
    write(task)
    UploadStart(task, restart)
  }

  fun task(clientTaskId: String): PersistedUploadTask? = synchronized(storeLock) {
    read(clientTaskId)
  }

  fun tasks(): List<PersistedUploadTask> = synchronized(storeLock) {
    taskIds().mapNotNull(::read).sortedBy { it.createdAt }
  }

  fun updateResult(
    clientTaskId: String,
    state: NativeUploadState,
    offset: Long? = null,
    assetId: String? = null,
    errorMessage: String? = null,
  ): PersistedUploadTask = synchronized(storeLock) {
    val task = requireNotNull(read(clientTaskId))
    val currentOffset = offset ?: task.result.offset
    val updated = task.copy(
      result = task.result.copy(
        state = state,
        offset = currentOffset,
        assetId = assetId,
        errorMessage = errorMessage,
      ),
      failedAttempts = if (currentOffset > task.result.offset) 0 else task.failedAttempts,
    )
    write(updated)
    updated
  }

  fun updateSession(
    clientTaskId: String,
    sessionId: String,
    chunkSize: Long,
    offset: Long,
  ): PersistedUploadTask = synchronized(storeLock) {
    val task = requireNotNull(read(clientTaskId))
    val updated = task.copy(
      result = task.result.copy(offset = offset, errorMessage = null),
      sessionId = sessionId,
      chunkSize = chunkSize,
      failedAttempts = if (offset > task.result.offset) 0 else task.failedAttempts,
    )
    write(updated)
    updated
  }

  fun recordFailedAttempt(clientTaskId: String): PersistedUploadTask? = synchronized(storeLock) {
    val task = read(clientTaskId) ?: return@synchronized null
    val updated = task.copy(failedAttempts = task.failedAttempts + 1)
    write(updated)
    updated
  }

  fun clearSession(clientTaskId: String): PersistedUploadTask = synchronized(storeLock) {
    val task = requireNotNull(read(clientTaskId))
    val updated = task.copy(
      result = task.result.copy(offset = 0, errorMessage = null),
      sessionId = null,
      chunkSize = 0,
    )
    write(updated)
    updated
  }

  fun cancel(clientTaskId: String): PersistedUploadTask? = synchronized(storeLock) {
    val task = read(clientTaskId) ?: return@synchronized null
    if (task.result.state.isTerminal) return@synchronized task
    val updated = task.copy(
      result = task.result.copy(
        state = NativeUploadState.CANCELLED,
        errorMessage = null,
      ),
    )
    write(updated)
    updated
  }

  private fun read(clientTaskId: String): PersistedUploadTask? {
    val encoded = preferences.getString(taskKey(clientTaskId), null) ?: return null
    return json.decodeFromString(PersistedUploadTask.serializer(), encoded)
  }

  private fun write(task: PersistedUploadTask) {
    val ids = taskIds() + task.request.clientTaskId
    val succeeded = preferences.edit()
      .putString(taskKey(task.request.clientTaskId), json.encodeToString(PersistedUploadTask.serializer(), task))
      .putStringSet(TASK_IDS_KEY, ids)
      .commit()
    check(succeeded) { "Unable to persist upload task" }
  }

  private fun removeFinishedTasks(except: String) {
    val finishedIds = taskIds().filter { it != except && read(it)?.result?.state?.isTerminal != false }
    if (finishedIds.isEmpty()) return
    val editor = preferences.edit()
    finishedIds.forEach { editor.remove(taskKey(it)) }
    check(editor.putStringSet(TASK_IDS_KEY, taskIds() - finishedIds.toSet()).commit()) {
      "Unable to remove finished upload tasks"
    }
  }

  private fun taskIds(): Set<String> = preferences.getStringSet(TASK_IDS_KEY, emptySet())?.toSet() ?: emptySet()

  private fun taskKey(clientTaskId: String) = "$TASK_KEY_PREFIX$clientTaskId"

  private companion object {
    const val PREFERENCES_NAME = "immich.resumable_uploads"
    const val TASK_IDS_KEY = "task_ids"
    const val TASK_KEY_PREFIX = "task:"
    val storeLock = Any()
  }
}
