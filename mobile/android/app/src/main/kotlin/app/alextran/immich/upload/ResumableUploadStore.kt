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

  fun beginUpload(request: NativeUploadRequest): UploadStart = synchronized(storeLock) {
    val existing = read(request.clientTaskId)
    if (existing == null) {
      val task = PersistedUploadTask(
        request = request,
        result = NativeUploadResult(
          clientTaskId = request.clientTaskId,
          state = NativeUploadState.QUEUED,
          offset = 0,
          totalBytes = request.fileSize,
        ),
        scheduled = true,
      )
      write(task)
      return@synchronized UploadStart(task, true)
    }
    require(existing.request.checksum == request.checksum && existing.request.fileSize == request.fileSize) {
      "The upload task identity does not match its persisted file"
    }

    if (!existing.result.state.isTerminal || existing.result.state == NativeUploadState.FAILED ||
      existing.result.state == NativeUploadState.CANCELLED
    ) {
      val schedule = !existing.scheduled || existing.result.state == NativeUploadState.FAILED ||
        existing.result.state == NativeUploadState.CANCELLED
      val task = existing.copy(
        request = request,
        result = existing.result.copy(
          state = if (schedule && existing.result.state.isTerminal) {
            NativeUploadState.QUEUED
          } else {
            existing.result.state
          },
          totalBytes = request.fileSize,
          assetId = if (schedule && existing.result.state.isTerminal) null else existing.result.assetId,
          errorMessage = if (schedule && existing.result.state.isTerminal) null else existing.result.errorMessage,
        ),
        scheduled = if (existing.result.state.isTerminal) schedule else true,
      )
      write(task)
      return@synchronized UploadStart(task, schedule)
    }

    UploadStart(existing, false)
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
    val updated = task.copy(
      result = task.result.copy(
        state = state,
        offset = offset ?: task.result.offset,
        assetId = assetId,
        errorMessage = errorMessage,
      ),
      scheduled = !state.isTerminal,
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
    )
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
      scheduled = false,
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

  private fun taskIds(): Set<String> = preferences.getStringSet(TASK_IDS_KEY, emptySet())?.toSet() ?: emptySet()

  private fun taskKey(clientTaskId: String) = "$TASK_KEY_PREFIX$clientTaskId"

  private companion object {
    const val PREFERENCES_NAME = "immich.resumable_uploads"
    const val TASK_IDS_KEY = "task_ids"
    const val TASK_KEY_PREFIX = "task:"
    val storeLock = Any()
  }
}
