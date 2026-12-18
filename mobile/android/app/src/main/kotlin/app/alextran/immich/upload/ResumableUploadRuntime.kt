package app.alextran.immich.upload

import android.content.Context
import android.os.Handler
import android.os.Looper
import androidx.work.BackoffPolicy
import androidx.work.Constraints
import androidx.work.Data
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequest
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkInfo
import app.alextran.immich.core.HttpClientManager
import java.util.UUID
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import okhttp3.CookieJar

internal enum class UploadWorkerOutcome {
  SUCCESS,
  RETRY,
}

internal const val MAX_UPLOAD_ATTEMPTS = 4

internal interface ResumableUploadWorkScheduler {
  fun enqueue(clientTaskId: String, requiresWifi: Boolean)

  fun reconcile(clientTaskId: String, requiresWifi: Boolean): Boolean

  fun cancel(clientTaskId: String)
}

internal class ResumableUploadScheduler(context: Context) : ResumableUploadWorkScheduler {
  private val workManager = WorkManager.getInstance(context.applicationContext)

  override fun enqueue(clientTaskId: String, requiresWifi: Boolean) {
    workManager.enqueueUniqueWork(
      WORK_QUEUE_NAME,
      ExistingWorkPolicy.APPEND_OR_REPLACE,
      workRequest(clientTaskId, requiresWifi),
    ).result.get()
  }
  override fun cancel(clientTaskId: String) {
    val tag = "$TASK_TAG_PREFIX$clientTaskId"
    workManager.getWorkInfosForUniqueWork(WORK_QUEUE_NAME).get()
      .filter { tag in it.tags && (it.state == WorkInfo.State.ENQUEUED || it.state == WorkInfo.State.BLOCKED) }
      .forEach { workInfo ->
        workManager.updateWork(workRequest(clientTaskId, requiresWifi = false, id = workInfo.id, allowOffline = true))
      }
  }

  override fun reconcile(clientTaskId: String, requiresWifi: Boolean): Boolean {
    val tag = "$TASK_TAG_PREFIX$clientTaskId"
    val workInfo = workManager.getWorkInfosForUniqueWork(WORK_QUEUE_NAME).get()
      .firstOrNull { tag in it.tags && !it.state.isFinished }
      ?: return false
    val networkType = if (requiresWifi) NetworkType.UNMETERED else NetworkType.CONNECTED
    if (workInfo.state != WorkInfo.State.RUNNING && workInfo.constraints.requiredNetworkType != networkType) {
      workManager.updateWork(workRequest(clientTaskId, requiresWifi, workInfo.id))
    }
    return true
  }

  private fun workRequest(
    clientTaskId: String,
    requiresWifi: Boolean,
    id: UUID? = null,
    allowOffline: Boolean = false,
  ): OneTimeWorkRequest {
    val constraints = Constraints.Builder().setRequiredNetworkType(
      when {
        allowOffline -> NetworkType.NOT_REQUIRED
        requiresWifi -> NetworkType.UNMETERED
        else -> NetworkType.CONNECTED
      },
    ).build()
    val builder = OneTimeWorkRequestBuilder<ResumableUploadWorker>()
    if (id != null) builder.setId(id)
    return builder
      .setInputData(Data.Builder().putString(ResumableUploadWorker.TASK_ID_KEY, clientTaskId).build())
      .setConstraints(constraints)
      .setBackoffCriteria(BackoffPolicy.EXPONENTIAL, 30, TimeUnit.SECONDS)
      .addTag("$TASK_TAG_PREFIX$clientTaskId")
      .build()
  }

  companion object {
    const val WORK_QUEUE_NAME = "immich/ResumableUploadV1"
    private const val TASK_TAG_PREFIX = "immich/ResumableUploadV1/task/"
  }
}

internal class ResumableUploadCoordinator(
  private val store: ResumableUploadStore,
  private val scheduler: ResumableUploadWorkScheduler,
  private val transport: ResumableUploadTransport,
  private val authenticationBinding: (String) -> String? = { null },
) {
  private val scheduleLock = Any()
  private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
  private val mainHandler = Handler(Looper.getMainLooper())
  private val waitersLock = Any()
  private val eventsLock = Any()
  private val waiters =
    mutableMapOf<String, MutableList<(Result<ResumableUploadResult>) -> Unit>>()
  private val eventApis = mutableSetOf<ResumableUploadEventApi>()

  fun addEventApi(api: ResumableUploadEventApi) {
    synchronized(eventsLock) { eventApis.add(api) }
  }

  fun removeEventApi(api: ResumableUploadEventApi) {
    synchronized(eventsLock) { eventApis.remove(api) }
  }

  fun upload(request: ResumableUploadRequest, callback: (Result<ResumableUploadResult>) -> Unit) {
    synchronized(waitersLock) {
      waiters.getOrPut(request.clientTaskId) { mutableListOf() }.add(callback)
    }
    scope.launch {
      try {
        publish(startOrJoin(request.toNativeRequest()))
      } catch (error: Exception) {
        completeWithError(request.clientTaskId, callback, error)
      }
    }
  }

  fun getUploads(callback: (Result<List<ResumableUploadResult>>) -> Unit) {
    scope.launch {
      val result = runCatching { store.tasks().map { it.result.toPigeonResult() } }
      mainHandler.post { callback(result) }
    }
  }

  fun cancel(clientTaskId: String, callback: (Result<ResumableUploadResult>) -> Unit) {
    scope.launch {
      val result = runCatching {
        val task = store.cancel(clientTaskId)
        scheduler.cancel(clientTaskId)
        transport.cancel(clientTaskId)
        val nativeResult = task?.result ?: NativeUploadResult(
          clientTaskId = clientTaskId,
          state = NativeUploadState.CANCELLED,
          offset = 0,
          totalBytes = 0,
          errorMessage = "The upload task does not exist",
        )
        publish(nativeResult)
        nativeResult.toPigeonResult()
      }
      mainHandler.post { callback(result) }
    }
  }

  suspend fun executeWorker(clientTaskId: String, runAttemptCount: Int): UploadWorkerOutcome =
    withContext(Dispatchers.IO) {
      val task = store.task(clientTaskId) ?: return@withContext UploadWorkerOutcome.SUCCESS
      if (task.result.state.isTerminal) {
        publish(task.result)
        return@withContext UploadWorkerOutcome.SUCCESS
      }
      try {
        ResumableUploadEngine(store, transport, ::publish).execute(clientTaskId)
        UploadWorkerOutcome.SUCCESS
      } catch (_: RetryableUploadException) {
        if (runAttemptCount + 1 < MAX_UPLOAD_ATTEMPTS) return@withContext UploadWorkerOutcome.RETRY
        val current = store.task(clientTaskId)
        if (current != null && !current.result.state.isTerminal) {
          publish(
            store.updateResult(
              clientTaskId,
              NativeUploadState.FAILED,
              errorMessage = "Network upload failed after $MAX_UPLOAD_ATTEMPTS attempts",
            ).result
          )
        }
        UploadWorkerOutcome.SUCCESS
      } catch (error: Exception) {
        val current = store.task(clientTaskId)
        if (current != null && !current.result.state.isTerminal) {
          publish(
            store.updateResult(
              clientTaskId,
              NativeUploadState.FAILED,
              errorMessage = error.message ?: error.javaClass.simpleName,
            ).result
          )
        }
        UploadWorkerOutcome.SUCCESS
      }
    }

  internal fun startOrJoin(request: NativeUploadRequest): NativeUploadResult = synchronized(scheduleLock) {
    val start = store.beginUpload(request, authenticationBinding(request.serverEndpoint))
    if (!start.task.result.state.isTerminal) {
      try {
        val workPresent = !start.schedule && scheduler.reconcile(request.clientTaskId, request.requiresWifi)
        if (!workPresent) {
          scheduler.enqueue(request.clientTaskId, request.requiresWifi)
        }
      } catch (error: Exception) {
        return@synchronized store.updateResult(
          request.clientTaskId,
          NativeUploadState.FAILED,
          errorMessage = error.message ?: error.javaClass.simpleName,
        ).result
      }
    }
    store.task(request.clientTaskId)?.result ?: start.task.result
  }

  private fun publish(result: NativeUploadResult) {
    mainHandler.post {
      val apis = synchronized(eventsLock) { eventApis.toList() }
      if (result.state.isTerminal) {
        apis.forEach { it.onComplete(result.toPigeonResult()) {} }
        val callbacks = synchronized(waitersLock) {
          waiters.remove(result.clientTaskId).orEmpty()
        }
        val pigeonResult = result.toPigeonResult()
        callbacks.forEach { callback -> callback(Result.success(pigeonResult)) }
      } else {
        apis.forEach { it.onProgress(result.toProgress()) {} }
      }
    }
  }

  private fun completeWithError(
    clientTaskId: String,
    callback: (Result<ResumableUploadResult>) -> Unit,
    error: Exception,
  ) {
    mainHandler.post {
      val remaining = synchronized(waitersLock) {
        val callbacks = waiters[clientTaskId]
        callbacks?.remove(callback)
        val removed = callbacks != null
        if (callbacks?.isEmpty() == true) waiters.remove(clientTaskId)
        removed
      }
      if (remaining) callback(Result.failure(error))
    }
  }
}

internal object ResumableUploadRuntime {
  @Volatile
  private var coordinator: ResumableUploadCoordinator? = null

  fun get(context: Context): ResumableUploadCoordinator {
    coordinator?.let { return it }
    return synchronized(this) {
      coordinator ?: run {
        val appContext = context.applicationContext
        HttpClientManager.initialize(appContext)
        ResumableUploadCoordinator(
          store = ResumableUploadStore(appContext),
          scheduler = ResumableUploadScheduler(appContext),
          transport = OkHttpResumableUploadTransport(
            HttpClientManager.getClient().newBuilder()
              .cookieJar(CookieJar.NO_COOKIES)
              .followRedirects(false)
              .readTimeout(60, TimeUnit.SECONDS)
              .writeTimeout(60, TimeUnit.SECONDS)
              .build(),
            ::currentUploadAuthentication,
          ),
          authenticationBinding = { currentUploadAuthentication(it)?.binding },
        ).also { coordinator = it }
      }
    }
  }
}
