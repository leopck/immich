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

    XCTAssertEqual(restored.request.headers, [:])
    XCTAssertEqual(restored.sessionId, "session-id")
    XCTAssertEqual(restored.chunkSize, 7)
    XCTAssertEqual(restored.offset, 63)
    XCTAssertEqual(restored.state, .paused)
    XCTAssertEqual(restored.taskIdentifier, 19)
    XCTAssertTrue(restored.hasCreatedSession)
    XCTAssertTrue(restored.needsReconciliation)
    XCTAssertEqual(try ResumableUploadTaskStore(rootDirectory: root).loadAll().count, 1)
    let storedURL = try XCTUnwrap(FileManager.default.contentsOfDirectory(
      at: root,
      includingPropertiesForKeys: nil
    ).first(where: { $0.pathExtension == "json" }))
    let storedText = try String(contentsOf: storedURL, encoding: .utf8)
    XCTAssertFalse(storedText.contains("Bearer secret"))

    try Data("not-json".utf8).write(to: root.appendingPathComponent("damaged.json"))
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

  func testRequestFactoryPreservesAPIPathAndBuildsRUFHHeaders() throws {
    var request = makeRequest(path: "/tmp/export.mov", size: 100)
    request.serverEndpoint = "https://example.test/custom/api/"
    request.originalFileName = "été.mov"
    request.fields = [
      "fileCreatedAt": "2025-01-02T03:04:05.000Z",
      "fileModifiedAt": "2025-01-02T03:04:05.000Z",
      "isFavorite": "true",
      "visibility": "timeline",
      "iCloudId": "icloud-1",
    ]
    let (creation, body) = try ResumableUploadRequestFactory(taskRequest: request).creation()

    XCTAssertEqual(creation.url?.absoluteString, "https://example.test/custom/api/uploads")
    XCTAssertEqual(creation.httpMethod, "POST")
    XCTAssertEqual(body.count, 0)
    XCTAssertFalse(creation.allowsCellularAccess)
    XCTAssertEqual(creation.value(forHTTPHeaderField: "Upload-Draft-Interop-Version"), "11")
    XCTAssertEqual(creation.value(forHTTPHeaderField: "Upload-Complete"), "?0")
    XCTAssertEqual(creation.value(forHTTPHeaderField: "Upload-Length"), "100")
    XCTAssertEqual(
      creation.value(forHTTPHeaderField: "Repr-Digest"),
      try ResumableUploadRequestFactory.sha1HexToReprDigest(String(repeating: "a", count: 40))
    )
    let assetData = try XCTUnwrap(creation.value(forHTTPHeaderField: "X-Immich-Asset-Data"))
    XCTAssertTrue(assetData.contains("original-file-name=%\"%c3%a9t%c3%a9.mov\""))
    XCTAssertTrue(assetData.contains("is-favorite=?1"))
    XCTAssertTrue(assetData.contains("visibility=timeline"))
    XCTAssertTrue(assetData.contains("i-cloud-id=\"icloud-1\""))

    let append = try ResumableUploadRequestFactory(taskRequest: request).append(sessionId: "upload-1", offset: 60, length: 40)
    XCTAssertEqual(append.url?.path, "/custom/api/uploads/upload-1")
    XCTAssertEqual(append.httpMethod, "PATCH")
    XCTAssertEqual(append.value(forHTTPHeaderField: "Content-Type"), "application/partial-upload")
    XCTAssertEqual(append.value(forHTTPHeaderField: "Upload-Offset"), "60")
    XCTAssertEqual(append.value(forHTTPHeaderField: "Upload-Complete"), "?1")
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
