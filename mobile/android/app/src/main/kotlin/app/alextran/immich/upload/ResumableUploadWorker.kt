package app.alextran.immich.upload

import android.content.Context
import androidx.work.CoroutineWorker
import androidx.work.WorkerParameters

internal class ResumableUploadWorker(
  context: Context,
  parameters: WorkerParameters,
) : CoroutineWorker(context, parameters) {
  override suspend fun doWork(): Result {
    val clientTaskId = inputData.getString(TASK_ID_KEY) ?: return Result.failure()
    return when (
      ResumableUploadRuntime.get(applicationContext).executeWorker(clientTaskId, runAttemptCount)
    ) {
      UploadWorkerOutcome.SUCCESS -> Result.success()
      UploadWorkerOutcome.RETRY -> Result.retry()
    }
  }

  companion object {
    const val TASK_ID_KEY = "clientTaskId"
  }
}
