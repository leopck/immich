package app.alextran.immich.upload

import io.flutter.embedding.engine.plugins.FlutterPlugin

class ResumableUploadPlugin : FlutterPlugin {
  private var coordinator: ResumableUploadCoordinator? = null
  private var eventApi: ResumableUploadEventApi? = null

  override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
    val coordinator = ResumableUploadRuntime.get(binding.applicationContext)
    val eventApi = ResumableUploadEventApi(binding.binaryMessenger)
    this.coordinator = coordinator
    this.eventApi = eventApi
    coordinator.addEventApi(eventApi)
    ResumableUploadApi.setUp(binding.binaryMessenger, ResumableUploadApiImpl(coordinator))
  }

  override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
    ResumableUploadApi.setUp(binding.binaryMessenger, null)
    eventApi?.let { coordinator?.removeEventApi(it) }
    eventApi = null
    coordinator = null
  }
}

private class ResumableUploadApiImpl(
  private val coordinator: ResumableUploadCoordinator,
) : ResumableUploadApi {
  override fun upload(
    request: ResumableUploadRequest,
    callback: (Result<ResumableUploadResult>) -> Unit,
  ) = coordinator.upload(request, callback)

  override fun getUploads(callback: (Result<List<ResumableUploadResult>>) -> Unit) =
    coordinator.getUploads(callback)

  override fun cancel(
    clientTaskId: String,
    callback: (Result<ResumableUploadResult>) -> Unit,
  ) = coordinator.cancel(clientTaskId, callback)
}
