package app.alextran.immich.upload

import java.io.EOFException
import java.io.File
import java.io.FileInputStream
import java.nio.ByteBuffer
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.RequestBody
import okio.BufferedSink

internal const val UPLOAD_STREAM_BUFFER_SIZE = 64 * 1024

internal class FileSliceRequestBody(
  private val file: File,
  private val offset: Long,
  private val length: Long,
) : RequestBody() {
  init {
    require(offset >= 0)
    require(length > 0)
    require(offset <= file.length())
    require(length <= file.length() - offset)
  }

  override fun contentType() = "application/offset+octet-stream".toMediaType()

  override fun contentLength() = length

  override fun isOneShot() = false

  override fun writeTo(sink: BufferedSink) {
    FileInputStream(file).channel.use { channel ->
      val buffer = ByteBuffer.allocate(UPLOAD_STREAM_BUFFER_SIZE)
      var position = offset
      var remaining = length
      while (remaining > 0) {
        buffer.clear()
        buffer.limit(minOf(buffer.capacity().toLong(), remaining).toInt())
        val read = channel.read(buffer, position)
        if (read < 0) throw EOFException("Upload file ended before the requested slice")
        if (read == 0) continue
        buffer.flip()
        sink.write(buffer)
        position += read
        remaining -= read
      }
      sink.flush()
    }
  }
}
