package app.alextran.immich.upload

import java.io.File
import java.util.concurrent.ConcurrentHashMap
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import okhttp3.Call
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response

internal const val DEFAULT_UPLOAD_CHUNK_SIZE = 50L * 1024 * 1024
private val PROTOCOL_CREATE_FIELDS = setOf(
  "fileCreatedAt",
  "fileModifiedAt",
  "isFavorite",
  "duration",
  "visibility",
  "livePhotoVideoId",
  "metadata",
)

internal enum class UploadHttpOperation {
  CREATE,
  INSPECT,
  APPEND,
}

internal open class UploadFailure(message: String, cause: Throwable? = null) : Exception(message, cause)

internal class UploadHttpException(
  val operation: UploadHttpOperation,
  val statusCode: Int,
) : UploadFailure("${operation.name.lowercase()} upload request failed with HTTP $statusCode")

internal class UnsupportedUploadException :
  UploadFailure("The server does not support resumable upload sessions")
internal class MissingUploadSessionException :
  UploadFailure("The server no longer has the persisted upload session")


internal data class UploadSession(
  val sessionId: String?,
  val chunkSize: Long,
  val offset: Long,
  val status: String,
  val assetId: String?,
)

internal data class UploadInspection(
  val offset: Long,
  val totalBytes: Long,
  val chunkSize: Long,
)

internal sealed interface AppendResponse {
  data class Accepted(val offset: Long, val assetId: String? = null) : AppendResponse
  data class Conflict(val offset: Long) : AppendResponse
}

internal interface ResumableUploadTransport {
  fun createOrRecover(task: PersistedUploadTask): UploadSession
  fun inspect(task: PersistedUploadTask): UploadInspection
  fun append(task: PersistedUploadTask, offset: Long, length: Long): AppendResponse
  fun cancel(clientTaskId: String)
}

internal class OkHttpResumableUploadTransport(
  private val client: OkHttpClient,
) : ResumableUploadTransport {
  private val json = Json { ignoreUnknownKeys = true }
  private val activeCalls = ConcurrentHashMap<String, MutableSet<Call>>()

  override fun createOrRecover(task: PersistedUploadTask): UploadSession {
    val body = buildJsonObject {
      put("filename", task.request.originalFileName)
      put("fileSize", task.request.fileSize)
      put("checksum", task.request.checksum)
      task.request.fields.forEach { (key, value) ->
        if (key !in PROTOCOL_CREATE_FIELDS) return@forEach
        when (key) {
          "isFavorite" -> put(key, value.toBooleanStrict())
          "duration" -> put(key, value.toLong())
          "metadata" -> put(key, metadata(value))
          else -> put(key, value)
        }
      }
    }.toString().toRequestBody("application/json; charset=utf-8".toMediaType())
    val request = requestBuilder(task, task.request.serverEndpoint.sessionUrl())
      .post(body)
      .build()
    return execute(task.request.clientTaskId, request) { response ->
      when {
        response.isSuccessful -> parseSession(response)
        response.code == 404 -> throw UnsupportedUploadException()
        else -> throw UploadHttpException(UploadHttpOperation.CREATE, response.code)
      }
    }
  }

  override fun inspect(task: PersistedUploadTask): UploadInspection {
    val sessionId = requireNotNull(task.sessionId)
    val request = requestBuilder(task, task.request.serverEndpoint.sessionUrl(sessionId))
      .head()
      .build()
    return execute(task.request.clientTaskId, request) { response ->
      if (response.code == 404 || response.code == 410) throw MissingUploadSessionException()
      if (!response.isSuccessful) throw UploadHttpException(UploadHttpOperation.INSPECT, response.code)
      val offset = response.uploadOffset()
      val totalBytes = response.header("Upload-Length")?.toLongOrNull()
        ?: throw UploadFailure("The upload session did not report its length")
      val chunkSize = response.header("Upload-Limit")
        ?.substringAfter("max-append-size=", "")
        ?.toLongOrNull()
        ?: task.chunkSize.takeIf { it > 0 }
        ?: DEFAULT_UPLOAD_CHUNK_SIZE
      UploadInspection(offset, totalBytes, chunkSize)
    }
  }

  override fun append(task: PersistedUploadTask, offset: Long, length: Long): AppendResponse {
    val sessionId = requireNotNull(task.sessionId)
    val body = FileSliceRequestBody(File(task.request.filePath), offset, length)
    val request = requestBuilder(task, task.request.serverEndpoint.sessionUrl(sessionId))
      .header("Upload-Offset", offset.toString())
      .patch(body)
      .build()
    return execute(task.request.clientTaskId, request) { response ->
      when {
        response.code == 409 -> AppendResponse.Conflict(response.uploadOffset())
        response.code == 204 -> AppendResponse.Accepted(response.uploadOffset())
        response.isSuccessful -> {
          val asset = response.body.string().takeIf { it.isNotBlank() }
            ?.let { json.parseToJsonElement(it).jsonObject }
          val assetId = asset?.get("id")?.jsonPrimitive?.contentOrNull
          val nextOffset = if (assetId != null && response.header("Upload-Offset") == null) {
            offset + length
          } else {
            response.uploadOffset()
          }
          AppendResponse.Accepted(nextOffset, assetId)
        }
        else -> throw UploadHttpException(UploadHttpOperation.APPEND, response.code)
      }
    }
  }

  override fun cancel(clientTaskId: String) {
    activeCalls[clientTaskId]?.forEach { it.cancel() }
  }

  private fun requestBuilder(task: PersistedUploadTask, url: okhttp3.HttpUrl): Request.Builder {
    val builder = Request.Builder().url(url).header("Cache-Control", "no-store")
    task.request.headers.forEach { (name, value) -> builder.header(name, value) }
    return builder
  }

  private fun metadata(value: String): JsonElement {
    val parsed = json.parseToJsonElement(value)
    require(parsed is JsonArray) { "Upload metadata must be a JSON array" }
    return parsed
  }

  private fun parseSession(response: Response): UploadSession {
    val body = json.parseToJsonElement(response.body.string()).jsonObject
    return UploadSession(
      sessionId = body["sessionId"]?.jsonPrimitive?.contentOrNull,
      chunkSize = body["chunkSize"]?.jsonPrimitive?.longOrNull ?: DEFAULT_UPLOAD_CHUNK_SIZE,
      offset = body["offset"]?.jsonPrimitive?.long ?: 0,
      status = body["status"]?.jsonPrimitive?.contentOrNull
        ?: throw UploadFailure("The upload session did not report its status"),
      assetId = body["assetId"]?.jsonPrimitive?.contentOrNull,
    )
  }

  private fun <T> execute(clientTaskId: String, request: Request, handler: (Response) -> T): T {
    val call = client.newCall(request)
    val calls = activeCalls.computeIfAbsent(clientTaskId) { ConcurrentHashMap.newKeySet() }
    calls.add(call)
    try {
      call.execute().use { response -> return handler(response) }
    } finally {
      calls.remove(call)
      if (calls.isEmpty()) activeCalls.remove(clientTaskId, calls)
    }
  }

  private fun Response.uploadOffset(): Long = header("Upload-Offset")?.toLongOrNull()
    ?: throw UploadFailure("The upload session did not report a valid offset")

  private fun String.sessionUrl(sessionId: String? = null): okhttp3.HttpUrl {
    val builder = trimEnd('/').toHttpUrl().newBuilder().addPathSegments("assets/upload-session")
    if (sessionId != null) builder.addPathSegment(sessionId)
    return builder.build()
  }
}
