package app.alextran.immich.upload

import androidx.test.ext.junit.runners.AndroidJUnit4
import java.io.File
import java.net.InetAddress
import java.net.ServerSocket
import java.util.concurrent.ExecutionException
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import kotlin.concurrent.thread
import okhttp3.OkHttpClient
import okhttp3.mockwebserver.MockResponse
import okhttp3.mockwebserver.MockWebServer
import okhttp3.mockwebserver.SocketPolicy
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith

@RunWith(AndroidJUnit4::class)
class OkHttpResumableUploadTransportTest {
  @Test
  fun streamsMultipleChunksWithAuthenticationAndOffsets() {
    val server = MockWebServer()
    server.start()
    try {
      server.enqueue(
        MockResponse()
          .setResponseCode(201)
          .setHeader("Location", "/api/uploads/session")
          .setHeader("Upload-Complete", "?0")
          .setHeader("Upload-Limit", "min-size=1, max-append-size=3, max-age=259200")
      )
      server.enqueue(
        MockResponse()
          .setResponseCode(204)
          .setHeader("Upload-Offset", "3")
          .setHeader("Upload-Complete", "?0")
      )
      server.enqueue(
        MockResponse()
          .setResponseCode(200)
          .setHeader("Content-Type", "application/json")
          .setHeader("Upload-Complete", "?1")
          .setBody("{\"id\":\"asset\",\"status\":\"created\"}")
      )
      val file = File.createTempFile("http", ".jpg", uploadTestContext().cacheDir).apply {
        writeBytes(byteArrayOf(1, 2, 3, 4, 5, 6))
        deleteOnExit()
      }
      val store = newUploadTestStore()
      val request = nativeUploadRequest(file, endpoint = server.url("/api").toString())
      store.beginUpload(request, TEST_UPLOAD_AUTH_BINDING)

      val result = ResumableUploadEngine(
        store,
        newUploadTransport(),
      ).execute("task")

      assertEquals(NativeUploadState.COMPLETED, result.state)
      assertEquals("asset", result.assetId)
      val create = server.takeRequest(5, TimeUnit.SECONDS)!!
      assertEquals("POST", create.method)
      assertEquals("/api/uploads", create.path)
      assertEquals("11", create.getHeader("Upload-Draft-Interop-Version"))
      assertEquals("?0", create.getHeader("Upload-Complete"))
      assertEquals("6", create.getHeader("Upload-Length"))
      assertEquals(sha1HexToReprDigest("a".repeat(40)), create.getHeader("Repr-Digest"))
      assertEquals("test-token", create.getHeader("Authorization"))
      assertEquals("custom-value", create.getHeader("X-Custom"))
      assertEquals("immich_access_token=test-cookie", create.getHeader("Cookie"))
      val assetData = create.getHeader("X-Immich-Asset-Data")!!
      assertTrue(assetData.contains("original-file-name=\"${file.name}\""))
      assertTrue(assetData.contains("is-favorite=?1"))
      assertTrue(!assetData.contains("deviceAssetId"))
      assertTrue(!assetData.contains("deviceId"))
      assertEquals(0L, create.bodySize)

      val first = server.takeRequest(5, TimeUnit.SECONDS)!!
      val second = server.takeRequest(5, TimeUnit.SECONDS)!!
      assertEquals("PATCH", first.method)
      assertEquals("application/partial-upload", first.getHeader("Content-Type"))
      assertEquals("11", first.getHeader("Upload-Draft-Interop-Version"))
      assertEquals("0", first.getHeader("Upload-Offset"))
      assertEquals("6", first.getHeader("Upload-Length"))
      assertEquals("?0", first.getHeader("Upload-Complete"))
      assertEquals("3", first.getHeader("Content-Length"))
      assertEquals("test-token", first.getHeader("Authorization"))
      assertEquals("custom-value", first.getHeader("X-Custom"))
      assertEquals("3", second.getHeader("Upload-Offset"))
      assertEquals("?1", second.getHeader("Upload-Complete"))
      assertEquals("3", second.getHeader("Content-Length"))
      assertEquals("010203", first.body.readByteString().hex())
      assertEquals("040506", second.body.readByteString().hex())
      assertEquals("/api/uploads/session", first.path)
      assertEquals("/api/uploads/session", second.path)
    } finally {
      server.shutdown()
    }
  }

  @Test
  fun createNotFoundIsUnsupportedButExpiredInspectRecovers() {
    val createServer = MockWebServer()
    createServer.start()
    try {
      createServer.enqueue(MockResponse().setResponseCode(404))
      val file = File.createTempFile("unsupported", ".jpg", uploadTestContext().cacheDir).apply {
        writeBytes(byteArrayOf(1))
        deleteOnExit()
      }
      val store = newUploadTestStore()
      store.beginUpload(nativeUploadRequest(file, endpoint = createServer.url("/api").toString()), TEST_UPLOAD_AUTH_BINDING)
      val result = ResumableUploadEngine(
        store,
        newUploadTransport(),
      ).execute("task")
      assertEquals(NativeUploadState.UNSUPPORTED, result.state)
      assertEquals(1, createServer.requestCount)
    } finally {
      createServer.shutdown()
    }

    for (statusCode in listOf(404, 410)) {
      val inspectServer = MockWebServer()
      inspectServer.start()
      try {
        inspectServer.enqueue(MockResponse().setResponseCode(statusCode))
        inspectServer.enqueue(
          MockResponse()
            .setResponseCode(201)
            .setHeader("Location", "/api/uploads/new-session")
            .setHeader("Upload-Complete", "?0")
            .setHeader("Upload-Limit", "min-size=1, max-append-size=2, max-age=259200")
        )
        inspectServer.enqueue(MockResponse().setResponseCode(204).setHeader("Upload-Offset", "2"))
        inspectServer.enqueue(
          MockResponse()
            .setResponseCode(200)
            .setHeader("Content-Type", "application/json")
            .setBody("{\"id\":\"recovered-asset\",\"status\":\"created\"}")
        )
        val file = File.createTempFile("inspect-$statusCode", ".jpg", uploadTestContext().cacheDir).apply {
          writeBytes(byteArrayOf(1, 2, 3))
          deleteOnExit()
        }
        val store = newUploadTestStore()
        store.beginUpload(nativeUploadRequest(file, endpoint = inspectServer.url("/api").toString()), TEST_UPLOAD_AUTH_BINDING)
        store.updateSession("task", "expired-session", 2, 2)

        val result = ResumableUploadEngine(
          store,
          newUploadTransport(),
        ).execute("task")

        assertEquals(NativeUploadState.COMPLETED, result.state)
        assertEquals("recovered-asset", result.assetId)
        assertEquals(3L, result.offset)
        assertEquals("new-session", store.task("task")?.sessionId)
        assertEquals(4, inspectServer.requestCount)
        val inspection = inspectServer.takeRequest(5, TimeUnit.SECONDS)!!
        val creation = inspectServer.takeRequest(5, TimeUnit.SECONDS)!!
        val first = inspectServer.takeRequest(5, TimeUnit.SECONDS)!!
        val second = inspectServer.takeRequest(5, TimeUnit.SECONDS)!!
        assertEquals("HEAD", inspection.method)
        assertEquals("POST", creation.method)
        assertEquals(listOf("0", "2"), listOf(first.getHeader("Upload-Offset"), second.getHeader("Upload-Offset")))
        assertEquals("/api/uploads/new-session", first.path)
        assertEquals("0102", first.body.readByteString().hex())
        assertEquals("03", second.body.readByteString().hex())
      } finally {
        inspectServer.shutdown()
      }
    }
  }

  @Test
  fun accountChangeAndLegacyUnboundTasksFailBeforeSending() {
    for (originalBinding in listOf("original-binding", null)) {
      val server = MockWebServer()
      server.start()
      try {
        val file = File.createTempFile("account-change", ".jpg", uploadTestContext().cacheDir).apply {
          writeBytes(byteArrayOf(1))
          deleteOnExit()
        }
        val store = newUploadTestStore()
        store.beginUpload(nativeUploadRequest(file, endpoint = server.url("/api").toString()), originalBinding)
        val transport = OkHttpResumableUploadTransport(OkHttpClient()) {
          UploadAuthentication("replacement-binding", "immich_access_token=replacement-cookie")
        }

        val result = ResumableUploadEngine(store, transport).execute("task")

        assertEquals(NativeUploadState.FAILED, result.state)
        assertEquals(0, server.requestCount)
      } finally {
        server.shutdown()
      }
    }
  }

  @Test
  fun creationWaitsForTheFinalResponseAfterAnInterimOne() {
    ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { server ->
      val headers = "Location: /api/uploads/new-session\r\nUpload-Limit: min-size=1, max-append-size=2\r\n"
      val peer = thread {
        server.accept().use { socket ->
          val reader = socket.getInputStream().bufferedReader()
          while (reader.readLine().isNotEmpty()) Unit
          socket.getOutputStream().write(
            ("HTTP/1.1 104 Upload Resumption Supported\r\n$headers\r\n" +
              "HTTP/1.1 201 Created\r\n${headers}Content-Length: 0\r\nConnection: close\r\n\r\n").toByteArray()
          )
        }
      }
      val file = File.createTempFile("interim", ".mov", uploadTestContext().cacheDir).apply {
        writeBytes(byteArrayOf(1, 2, 3))
        deleteOnExit()
      }
      val store = newUploadTestStore()
      val endpoint = "http://127.0.0.1:${server.localPort}/api"
      store.beginUpload(nativeUploadRequest(file, endpoint = endpoint), TEST_UPLOAD_AUTH_BINDING)

      val session = newUploadTransport().createOrRecover(store.task("task")!!)
      peer.join(5_000)

      assertEquals("new-session", session.sessionId)
      assertEquals(2L, session.chunkSize)
      assertEquals("active", session.status)
    }
  }

  @Test
  fun rejectedUploadReportsTheServerMessage() {
    val server = MockWebServer()
    server.start()
    try {
      server.enqueue(MockResponse().setResponseCode(400).setBody("""{"message":"Quota has been exceeded!"}"""))
      server.enqueue(MockResponse().setResponseCode(413).setBody("<html>Request Entity Too Large</html>"))
      val file = File.createTempFile("rejected", ".mov", uploadTestContext().cacheDir).apply {
        writeBytes(byteArrayOf(1, 2, 3))
        deleteOnExit()
      }

      val messages = List(2) {
        val store = newUploadTestStore()
        store.beginUpload(nativeUploadRequest(file, endpoint = server.url("/api").toString()), TEST_UPLOAD_AUTH_BINDING)
        ResumableUploadEngine(store, newUploadTransport()).execute("task").errorMessage
      }

      assertEquals(listOf("Quota has been exceeded!", "create upload request failed with HTTP 413"), messages)
    } finally {
      server.shutdown()
    }
  }

  @Test
  fun cancellingActiveCallPreservesSessionWithoutDeleteRequest() {
    val server = MockWebServer()
    server.start()
    val executor = Executors.newSingleThreadExecutor()
    try {
      server.enqueue(MockResponse().setSocketPolicy(SocketPolicy.NO_RESPONSE))
      val file = File.createTempFile("cancel", ".jpg", uploadTestContext().cacheDir).apply {
        writeBytes(byteArrayOf(1, 2, 3, 4))
        deleteOnExit()
      }
      val store = newUploadTestStore()
      store.beginUpload(nativeUploadRequest(file, endpoint = server.url("/api").toString()), TEST_UPLOAD_AUTH_BINDING)
      store.updateSession("task", "session", 2, 2)
      store.updateResult("task", NativeUploadState.RUNNING)
      val transport = newUploadTransport()
      val task = store.task("task")!!
      val call = executor.submit<UploadInspection> { transport.inspect(task) }
      val request = server.takeRequest(5, TimeUnit.SECONDS)!!

      transport.cancel("task")
      assertThrows(ExecutionException::class.java) { call.get(5, TimeUnit.SECONDS) }
      val cancelled = store.cancel("task")

      assertEquals("HEAD", request.method)
      assertEquals(1, server.requestCount)
      assertEquals("session", cancelled?.sessionId)
      assertEquals(2L, cancelled?.result?.offset)
      assertEquals(NativeUploadState.CANCELLED, cancelled?.result?.state)
    } finally {
      executor.shutdownNow()
      server.shutdown()
    }
  }
}

private const val TEST_UPLOAD_AUTH_BINDING = "test-auth-binding"

private fun newUploadTransport() = OkHttpResumableUploadTransport(OkHttpClient()) {
  UploadAuthentication(TEST_UPLOAD_AUTH_BINDING, "immich_access_token=test-cookie")
}
