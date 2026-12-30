package app.alextran.immich.upload

import androidx.test.ext.junit.runners.AndroidJUnit4
import java.io.File
import okio.Buffer
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class FileSliceRequestBodyTest {
  @Test
  fun writesOnlyRequestedBytesWithFixedReusableBuffer() {
    val bytes = ByteArray(300_000) { index -> (index * 31 % 251).toByte() }
    val file = File.createTempFile("slice", ".bin", uploadTestContext().cacheDir).apply {
      writeBytes(bytes)
      deleteOnExit()
    }
    val offset = 4_097L
    val length = 150_013L
    val body = FileSliceRequestBody(file, offset, length)

    val first = Buffer()
    body.writeTo(first)
    val second = Buffer()
    body.writeTo(second)

    assertEquals(length, body.contentLength())
    assertEquals("application/partial-upload", body.contentType().toString())
    assertFalse(body.isOneShot())
    assertTrue(UPLOAD_STREAM_BUFFER_SIZE <= 64 * 1024)
    assertArrayEquals(bytes.copyOfRange(offset.toInt(), (offset + length).toInt()), first.readByteArray())
    assertArrayEquals(bytes.copyOfRange(offset.toInt(), (offset + length).toInt()), second.readByteArray())
  }

  @Test
  fun rejectsSlicePastEndOfFile() {
    val file = File.createTempFile("slice-bounds", ".bin", uploadTestContext().cacheDir).apply {
      writeBytes(ByteArray(16))
      deleteOnExit()
    }

    assertThrows(IllegalArgumentException::class.java) {
      FileSliceRequestBody(file, 15, 2)
    }
  }
}
