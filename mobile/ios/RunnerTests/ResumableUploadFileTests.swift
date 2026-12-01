import XCTest
@testable import Runner

final class ResumableUploadFileTests: XCTestCase {
  private var directory: URL!

  override func setUpWithError() throws {
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("resumable-upload-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    if let directory {
      try? FileManager.default.removeItem(at: directory)
    }
  }

  func testSlicesExactFileBoundsWithBoundedReads() throws {
    let source = directory.appendingPathComponent("source.bin")
    let bytes = Data((0...255).map(UInt8.init))
    try bytes.write(to: source)
    let request = makeRequest(path: source.path, size: Int64(bytes.count))
    let slicer = ResumableUploadFileSlicer(bufferSize: 7)
    let destination = directory.appendingPathComponent("slice.bin")

    try slicer.writeSlice(request: request, offset: 31, length: 193, to: destination)

    let result = try Data(contentsOf: destination)
    XCTAssertEqual(result.count, 193)
    XCTAssertEqual(result, bytes.subdata(in: 31..<224))
    XCTAssertEqual(try Data(contentsOf: source), bytes)
    XCTAssertLessThanOrEqual(slicer.bufferSize, 7)
  }

  func testRejectsOutOfBoundsSlicesAndChangedSource() throws {
    let source = directory.appendingPathComponent("source.bin")
    try Data(repeating: 4, count: 16).write(to: source)
    let request = makeRequest(path: source.path, size: 16)
    let slicer = ResumableUploadFileSlicer(bufferSize: 2)
    let destination = directory.appendingPathComponent("slice.bin")

    XCTAssertThrowsError(try slicer.writeSlice(request: request, offset: 15, length: 2, to: destination))
    XCTAssertThrowsError(try slicer.writeSlice(request: request, offset: -1, length: 2, to: destination))

    try Data(repeating: 4, count: 17).write(to: source)
    XCTAssertThrowsError(try slicer.writeSlice(request: request, offset: 0, length: 2, to: destination))
  }

  func testStoreRecoversRequestAndSessionAcrossInstances() throws {
    let root = directory.appendingPathComponent("state", isDirectory: true)
    let store = try ResumableUploadTaskStore(rootDirectory: root)
    var record = ResumableUploadTaskRecord(request: makeRequest(path: "/old/export.mov", size: 100))
    record.sessionId = "session-id"
    record.chunkSize = 7
    record.offset = 63
    record.state = .paused
    record.needsReconciliation = true
    record.hasCreatedSession = true
    record.taskIdentifier = 19
    record.errorMessage = "connection lost"

    try store.save(record)
    let restored = try XCTUnwrap(ResumableUploadTaskStore(rootDirectory: root).load(clientTaskId: "task"))

    XCTAssertEqual(restored.request.headers, ["Authorization": "Bearer secret"])
    XCTAssertEqual(restored.sessionId, "session-id")
    XCTAssertEqual(restored.chunkSize, 7)
    XCTAssertEqual(restored.offset, 63)
    XCTAssertEqual(restored.state, .paused)
    XCTAssertEqual(restored.taskIdentifier, 19)
    XCTAssertTrue(restored.hasCreatedSession)
    XCTAssertTrue(restored.needsReconciliation)
    XCTAssertEqual(try ResumableUploadTaskStore(rootDirectory: root).loadAll().count, 1)
  }

  func testReplacementExportPathRetainsUploadIdentity() {
    let original = makeRequest(path: "/old/export.mov", size: 100)
    var replacement = original
    replacement.filePath = "/new/export.mov"
    replacement.headers = ["Authorization": "Bearer refreshed"]
    replacement.requiresWifi = false

    XCTAssertTrue(original.hasSameContent(as: replacement))

    replacement.checksum = String(repeating: "b", count: 40)
    XCTAssertFalse(original.hasSameContent(as: replacement))
  }

  func testRequestFactoryPreservesAPIPathAndCreationTypes() throws {
    var request = makeRequest(path: "/tmp/export.mov", size: 100)
    request.serverEndpoint = "https://example.test/custom/api/"
    request.fields = [
      "fileCreatedAt": "2025-01-02T03:04:05.000Z",
      "isFavorite": "true",
      "duration": "1234",
      "metadata": "[{\"key\":\"make\",\"value\":\"Apple\"}]",
    ]
    let (creation, body) = try ResumableUploadRequestFactory(taskRequest: request).creation()
    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])

    XCTAssertEqual(creation.url?.absoluteString, "https://example.test/custom/api/assets/upload-session")
    XCTAssertEqual(creation.httpMethod, "POST")
    XCTAssertFalse(creation.allowsCellularAccess)
    XCTAssertEqual(json["fileSize"] as? NSNumber, 100)
    XCTAssertEqual(json["isFavorite"] as? Bool, true)
    XCTAssertEqual(json["duration"] as? NSNumber, 1234)
    XCTAssertEqual((json["metadata"] as? [[String: String]])?.first?["value"], "Apple")

    let current = try ResumableUploadRequestFactory(taskRequest: request).currentByChecksum()
    XCTAssertEqual(current.url?.path, "/custom/api/assets/upload-session")
    XCTAssertEqual(current.url?.query, "checksum=\(String(repeating: "a", count: 40))")
    XCTAssertEqual(current.httpMethod, "GET")
  }

  func testResponseHeadersAreCaseInsensitive() {
    let response = ResumableUploadHTTPResponse(
      statusCode: 409,
      headers: ["uPlOaD-OfFsEt": "42"],
      body: Data("{\"message\":\"offset mismatch\"}".utf8)
    )

    XCTAssertEqual(response.integerHeader("Upload-Offset"), 42)
    XCTAssertEqual(response.errorMessage, "offset mismatch")
  }

  private func makeRequest(path: String, size: Int64) -> ResumableUploadTaskRequest {
    ResumableUploadTaskRequest(
      clientTaskId: "task",
      serverEndpoint: "https://example.test/api",
      headers: ["Authorization": "Bearer secret"],
      filePath: path,
      originalFileName: "export.mov",
      fileSize: size,
      checksum: String(repeating: "a", count: 40),
      fields: [:],
      requiresWifi: true
    )
  }
}
