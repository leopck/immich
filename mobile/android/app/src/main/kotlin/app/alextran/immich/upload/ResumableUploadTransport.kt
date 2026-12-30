package app.alextran.immich.upload

import app.alextran.immich.core.HttpClientManager
import java.io.File
import java.security.MessageDigest
import java.util.Base64
import java.util.Locale
import java.util.concurrent.ConcurrentHashMap
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import okhttp3.Call
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response

internal const val DEFAULT_UPLOAD_CHUNK_SIZE = 50L * 1024 * 1024
internal const val RUFH_INTEROP_VERSION = "11"
private const val MAX_ERROR_BODY_BYTES = 64L * 1024
private val MAX_APPEND_SIZE_REGEX = Regex("""(?:^|,\s*)max-append-size=(\d+)""")
private val VISIBILITY_TOKEN_REGEX = Regex("""^[A-Za-z][A-Za-z0-9_-]*$""")

internal enum class UploadHttpOperation {
  CREATE,
  INSPECT,
  APPEND,
}

internal open class UploadFailure(message: String, cause: Throwable? = null) : Exception(message, cause)

internal class UploadHttpException(
  val operation: UploadHttpOperation,
  val statusCode: Int,
  serverMessage: String? = null,
) : UploadFailure(serverMessage ?: "${operation.name.lowercase()} upload request failed with HTTP $statusCode") {
  val isRetryable: Boolean
    get() = statusCode == 408 || statusCode == 425 || statusCode == 429 || statusCode in 500..599
}

internal class UnsupportedUploadException :
  UploadFailure("The server does not support resumable uploads")

internal class MissingUploadSessionException :
  UploadFailure("The server no longer has the persisted upload resource")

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
  val isComplete: Boolean = false,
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

internal data class UploadAuthentication(
  val binding: String,
  val cookieHeader: String,
)

internal class OkHttpResumableUploadTransport(
  private val client: OkHttpClient,
  private val authentication: (String) -> UploadAuthentication?,
) : ResumableUploadTransport {
  private val json = Json { ignoreUnknownKeys = true }
  private val activeCalls = ConcurrentHashMap<String, MutableSet<Call>>()

  override fun createOrRecover(task: PersistedUploadTask): UploadSession {
    val body = ByteArray(0).toRequestBody("application/octet-stream".toMediaType())
    val request = requestBuilder(task, task.request.serverEndpoint.uploadUrl())
      .header("Upload-Draft-Interop-Version", RUFH_INTEROP_VERSION)
      .header("Upload-Complete", "?0")
      .header("Upload-Length", task.request.fileSize.toString())
      .header("Repr-Digest", sha1HexToReprDigest(task.request.checksum))
      .header("X-Immich-Asset-Data", encodeAssetDataHeader(task.request))
      .post(body)
      .build()
    return execute(task.request.clientTaskId, request) { response ->
      when {
        response.code == 404 -> throw UnsupportedUploadException()
        response.code == 201 -> {
          val location = response.header("Location")?.trim().orEmpty()
          val uploadId = extractUploadId(location)
            ?: throw UploadFailure("The upload creation response did not include a valid Location header")
          val chunkSize = resolveChunkSize(response.header("Upload-Limit"), task.chunkSize)
          UploadSession(
            sessionId = uploadId,
            chunkSize = chunkSize,
            offset = 0L,
            status = "active",
            assetId = null,
          )
        }
        response.isSuccessful -> {
          val payload = json.parseToJsonElement(requireNotNull(response.body).string()).jsonObject
          val id = payload["id"]?.jsonPrimitive?.contentOrNull
            ?: throw UploadFailure("The upload response did not include an asset identifier")
          val status = payload["status"]?.jsonPrimitive?.contentOrNull ?: "created"
          val chunkSize = resolveChunkSize(response.header("Upload-Limit"), task.chunkSize)
          UploadSession(
            sessionId = id,
            chunkSize = chunkSize,
            offset = task.request.fileSize,
            status = if (status == "duplicate") "duplicate" else "completed",
            assetId = id,
          )
        }
        else -> throw response.toHttpException(UploadHttpOperation.CREATE)
      }
    }
  }

  override fun inspect(task: PersistedUploadTask): UploadInspection {
    val sessionId = requireNotNull(task.sessionId)
    val request = requestBuilder(task, task.request.serverEndpoint.uploadUrl(sessionId))
      .header("Upload-Draft-Interop-Version", RUFH_INTEROP_VERSION)
      .head()
      .build()
    return execute(task.request.clientTaskId, request) { response ->
      if (response.code == 404 || response.code == 410) throw MissingUploadSessionException()
      if (!response.isSuccessful) throw UploadHttpException(UploadHttpOperation.INSPECT, response.code)
      val offset = response.uploadOffset()
      val totalBytes = response.header("Upload-Length")?.toLongOrNull()
        ?: throw UploadFailure("The upload resource did not report its length")
      val chunkSize = resolveChunkSize(response.header("Upload-Limit"), task.chunkSize)
      val isComplete = response.header("Upload-Complete")?.substringBefore(';')?.trim() == "?1"
      UploadInspection(offset, totalBytes, chunkSize, isComplete)
    }
  }

  override fun append(task: PersistedUploadTask, offset: Long, length: Long): AppendResponse {
    val sessionId = requireNotNull(task.sessionId)
    val isFinal = offset + length == task.request.fileSize
    val body = FileSliceRequestBody(File(task.request.filePath), offset, length)
    val request = requestBuilder(task, task.request.serverEndpoint.uploadUrl(sessionId))
      .header("Upload-Draft-Interop-Version", RUFH_INTEROP_VERSION)
      .header("Upload-Offset", offset.toString())
      .header("Upload-Length", task.request.fileSize.toString())
      .header("Upload-Complete", if (isFinal) "?1" else "?0")
      .patch(body)
      .build()
    return execute(task.request.clientTaskId, request) { response ->
      when {
        response.code == 404 || response.code == 410 -> throw MissingUploadSessionException()
        response.code == 409 -> AppendResponse.Conflict(response.uploadOffset())
        response.code == 204 -> AppendResponse.Accepted(response.uploadOffset())
        response.isSuccessful -> {
          val asset = requireNotNull(response.body).string().takeIf { it.isNotBlank() }
            ?.let { json.parseToJsonElement(it).jsonObject }
          val assetId = asset?.get("id")?.jsonPrimitive?.contentOrNull
          val nextOffset = if (assetId != null && response.header("Upload-Offset") == null) {
            offset + length
          } else {
            response.uploadOffset()
          }
          AppendResponse.Accepted(nextOffset, assetId)
        }
        else -> throw response.toHttpException(UploadHttpOperation.APPEND)
      }
    }
  }

  override fun cancel(clientTaskId: String) {
    activeCalls[clientTaskId]?.forEach { it.cancel() }
  }

  private fun requestBuilder(task: PersistedUploadTask, url: okhttp3.HttpUrl): Request.Builder {
    val expectedBinding = task.authBinding
      ?: throw UploadFailure("The upload must be retried by the signed-in user")
    val currentAuthentication = authentication(task.request.serverEndpoint)
      ?: throw UploadFailure("The upload requires the original signed-in user")
    if (currentAuthentication.binding != expectedBinding) {
      throw UploadFailure("The signed-in account changed before the upload")
    }
    val builder = Request.Builder().url(url).header("Cache-Control", "no-store")
    task.request.headers.forEach { (name, value) -> builder.header(name, value) }
    if (currentAuthentication.cookieHeader.isNotEmpty()) {
      builder.header("Cookie", currentAuthentication.cookieHeader)
    }
    return builder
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

  private fun Response.toHttpException(operation: UploadHttpOperation): UploadHttpException {
    val message = runCatching {
      json.parseToJsonElement(peekBody(MAX_ERROR_BODY_BYTES).string()).jsonObject["message"]?.jsonPrimitive?.contentOrNull
    }.getOrNull()
    return UploadHttpException(operation, code, message)
  }

  private fun Response.uploadOffset(): Long = header("Upload-Offset")?.toLongOrNull()
    ?: throw UploadFailure("The upload resource did not report a valid offset")

  private fun String.uploadUrl(uploadId: String? = null): okhttp3.HttpUrl {
    val builder = trimEnd('/').toHttpUrl().newBuilder().addPathSegment("uploads")
    if (uploadId != null) builder.addPathSegment(uploadId)
    return builder.build()
  }
}

internal fun sha1HexToReprDigest(hex: String): String {
  require(hex.length == 40) { "The upload checksum must be 40 hex characters" }
  val bytes = ByteArray(20) { index ->
    hex.substring(index * 2, index * 2 + 2).toInt(16).toByte()
  }
  return "sha=:${Base64.getEncoder().encodeToString(bytes)}:"
}

internal fun encodeStructuredString(value: String): String {
  val isAsciiPrintable = value.all { ch -> ch.code in 0x20..0x7E }
  if (isAsciiPrintable) {
    val escaped = value.replace("\\", "\\\\").replace("\"", "\\\"")
    return "\"$escaped\""
  }
  val encoded = StringBuilder("%\"")
  for (byte in value.toByteArray(Charsets.UTF_8)) {
    val unsigned = byte.toInt() and 0xFF
    if (unsigned in 0x20..0x7E && unsigned != '%'.code && unsigned != '"'.code) {
      encoded.append(unsigned.toChar())
    } else {
      encoded.append(String.format(Locale.US, "%%%02x", unsigned))
    }
  }
  encoded.append('"')
  return encoded.toString()
}

internal fun encodeAssetDataHeader(request: NativeUploadRequest): String {
  val entries = mutableListOf<String>()
  entries.add("original-file-name=${encodeStructuredString(request.originalFileName)}")
  val modifiedAt = request.fields["fileModifiedAt"]
    ?: request.fields["fileCreatedAt"]
    ?: throw UploadFailure("The upload request is missing fileModifiedAt")
  val createdAt = request.fields["fileCreatedAt"] ?: modifiedAt
  entries.add("file-created-at=${encodeStructuredString(createdAt)}")
  entries.add("file-modified-at=${encodeStructuredString(modifiedAt)}")
  request.fields["isFavorite"]?.let { value ->
    when (value.lowercase(Locale.US)) {
      "true" -> entries.add("is-favorite=?1")
      "false" -> entries.add("is-favorite=?0")
    }
  }
  request.fields["visibility"]?.takeIf { it.isNotBlank() && VISIBILITY_TOKEN_REGEX.matches(it) }?.let { visibility ->
    entries.add("visibility=$visibility")
  }
  request.fields["livePhotoVideoId"]?.takeIf { it.isNotBlank() }?.let { livePhotoVideoId ->
    entries.add("live-photo-video-id=${encodeStructuredString(livePhotoVideoId)}")
  }
  val iCloudId = request.fields["iCloudId"] ?: request.fields["icloudId"]
  iCloudId?.takeIf { it.isNotBlank() }?.let { id ->
    entries.add("i-cloud-id=${encodeStructuredString(id)}")
  }
  return entries.joinToString(", ")
}

internal fun resolveChunkSize(uploadLimitHeader: String?, fallback: Long = DEFAULT_UPLOAD_CHUNK_SIZE): Long {
  val serverMax = uploadLimitHeader
    ?.let { MAX_APPEND_SIZE_REGEX.find(it)?.groupValues?.get(1)?.toLongOrNull() }
    ?.takeIf { it > 0 }
  if (serverMax != null) {
    return minOf(serverMax, DEFAULT_UPLOAD_CHUNK_SIZE)
  }
  return fallback.takeIf { it > 0 }?.let { minOf(it, DEFAULT_UPLOAD_CHUNK_SIZE) } ?: DEFAULT_UPLOAD_CHUNK_SIZE
}

internal fun extractUploadId(location: String): String? {
  val trimmed = location.trim().trimEnd('/')
  if (trimmed.isEmpty()) return null
  val segment = trimmed.substringAfterLast('/')
  return segment.takeIf { it.isNotBlank() && it != "uploads" }
}

internal fun currentUploadAuthentication(serverEndpoint: String): UploadAuthentication? {
  val cookieHeader = HttpClientManager.loadCookieHeader(serverEndpoint) ?: return null
  val accessToken = cookieHeader.split(';')
    .map { it.trim() }
    .firstOrNull { it.startsWith("immich_access_token=") }
    ?.substringAfter('=')
    ?.takeIf { it.isNotEmpty() }
    ?: return null
  val binding = MessageDigest.getInstance("SHA-256")
    .digest(accessToken.toByteArray(Charsets.UTF_8))
    .joinToString("") { byte -> "%02x".format(Locale.US, byte.toInt() and 0xff) }
  return UploadAuthentication(binding, cookieHeader)
}
