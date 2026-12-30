import XCTest
@testable import Runner

final class ResumableUploadEngineTests: XCTestCase {
  private var directory: URL!

  override func setUpWithError() throws {
    directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("resumable-upload-engine-tests-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    ResumableUploadURLProtocol.reset()
  }

  override func tearDownWithError() throws {
    ResumableUploadURLProtocol.handler = nil
    if let directory {
      try? FileManager.default.removeItem(at: directory)
    }
  }

  func testMultipleAppendsCompleteAndReplayPersistedResult() throws {
    let source = try makeFile(name: "asset.mov", data: Data("abcdefghij".utf8))
    let store = try makeStore()
    var chunks: [Data] = []
    ResumableUploadURLProtocol.handler = { request, body in
      guard request.httpMethod == "PATCH" else {
        return .failure(URLError(.unsupportedURL))
      }
      chunks.append(body)
      let offset = Int64(request.value(forHTTPHeaderField: "Upload-Offset")!)!
      let finalOffset = offset + Int64(body.count)
      if finalOffset == 10 {
        return .success(ResumableUploadURLProtocol.Payload(
          statusCode: 200,
          body: Data("{\"id\":\"asset-id\",\"status\":\"created\"}".utf8)
        ))
      }
      return .success(ResumableUploadURLProtocol.Payload(
        statusCode: 204,
        headers: ["Upload-Offset": String(finalOffset)]
      ))
    }
    var creationCount = 0
    let control = ResumableUploadTestControl { request in
      XCTAssertFalse(request.httpShouldHandleCookies)
      XCTAssertTrue(request.value(forHTTPHeaderField: "Cookie")?.contains("immich_access_token=test-token") == true)
      switch request.httpMethod {
      case "POST":
        creationCount += 1
        return .success(self.sessionResponse(offset: 0, chunkSize: 3))
      case "HEAD":
        return .success(ResumableUploadHTTPResponse(
          statusCode: 204,
          headers: ["Upload-Offset": "10", "Upload-Length": "10", "Upload-Complete": "?1"]
        ))
      default:
        XCTFail("Unexpected control method \(request.httpMethod ?? "nil")")
        return .failure(URLError(.badURL))
      }
    }
    let engine = makeEngine(store: store, control: control)
    let completed = expectation(description: "completed upload")
    var finalResult: ResumableUploadTaskResult?
    engine.upload(makeRequest(path: source.path, size: 10)) { result in
      finalResult = result
      completed.fulfill()
    }

    wait(for: [completed], timeout: 5)
    XCTAssertEqual(finalResult?.state, .completed)
    XCTAssertEqual(finalResult?.assetId, "asset-id")
    XCTAssertEqual(finalResult?.offset, 10)
    XCTAssertEqual(chunks, [Data("abc".utf8), Data("def".utf8), Data("ghi".utf8), Data("j".utf8)])
    XCTAssertEqual(creationCount, 1)

    let replayed = expectation(description: "replayed completed result")
    engine.upload(makeRequest(path: source.path, size: 10)) { result in
      XCTAssertEqual(result.state, .completed)
      XCTAssertEqual(result.assetId, "asset-id")
      replayed.fulfill()
    }
    wait(for: [replayed], timeout: 2)
    XCTAssertEqual(creationCount, 1)
    XCTAssertEqual(chunks.count, 4)
    XCTAssertEqual(try store.load(clientTaskId: "task")?.state, .completed)
  }

  func testRestartInspectsSessionAndUsesAuthoritativeOffset() throws {
    let source = try makeFile(name: "asset.mov", data: Data("abcdefgh".utf8))
    let store = try makeStore()
    var record = ResumableUploadTaskRecord(request: makeRequest(path: "/removed-export.mov", size: 8))
    record.sessionId = "persisted-session"
    record.chunkSize = 3
    record.offset = 3
    record.state = .running
    record.needsReconciliation = true
    record.taskIdentifier = 91
    try store.save(record)

    var headCount = 0
    let control = ResumableUploadTestControl { request in
      switch request.httpMethod {
      case "HEAD":
        headCount += 1
        XCTAssertEqual(request.url?.path, "/api/uploads/persisted-session")
        return .success(ResumableUploadHTTPResponse(
          statusCode: 204,
          headers: ["Upload-Offset": "5", "Upload-Length": "8"]
        ))
      default:
        XCTFail("Unexpected control method \(request.httpMethod ?? "nil")")
        return .failure(URLError(.badURL))
      }
    }
    var uploaded = Data()
    ResumableUploadURLProtocol.handler = { request, body in
      XCTAssertEqual(request.value(forHTTPHeaderField: "Upload-Offset"), "5")
      uploaded = body
      return .success(ResumableUploadURLProtocol.Payload(
        statusCode: 200,
        body: Data("{\"id\":\"recovered-asset\",\"status\":\"created\"}".utf8)
      ))
    }
    var reconcile: (([URLSessionTask]) -> Void)?
    let engine = makeEngine(store: store, control: control) { _, completion in
      reconcile = completion
    }
    let completed = expectation(description: "recovered upload")
    var recoveredResult: ResumableUploadTaskResult?
    engine.upload(makeRequest(path: source.path, size: 8)) { result in
      recoveredResult = result
      completed.fulfill()
    }
    reconcile?([])

    wait(for: [completed], timeout: 5)
    XCTAssertEqual(recoveredResult?.state, .completed)
    XCTAssertEqual(recoveredResult?.offset, 8)
    XCTAssertEqual(recoveredResult?.assetId, "recovered-asset")
    XCTAssertEqual(headCount, 1)
    XCTAssertEqual(uploaded, Data("fgh".utf8))
    let restored = try XCTUnwrap(store.load(clientTaskId: "task"))
    XCTAssertEqual(restored.request.filePath, store.sourceURL(clientTaskId: "task").path)
    XCTAssertFalse(FileManager.default.fileExists(atPath: restored.request.filePath))
    XCTAssertEqual(try Data(contentsOf: source), Data("abcdefgh".utf8))
    XCTAssertNil(restored.taskIdentifier)
    XCTAssertFalse(restored.needsReconciliation)
  }

  func testQueuedUploadsHaveOnlyOneNativeChunkTaskAtATime() throws {
    let first = try makeFile(name: "first.mov", data: Data("abcdef".utf8))
    let second = try makeFile(name: "second.mov", data: Data("uvwxyz".utf8))
    let store = try makeStore()
    let control = ResumableUploadTestControl { _ in
      .success(self.sessionResponse(offset: 0, chunkSize: 4))
    }
    ResumableUploadURLProtocol.handler = { request, body in
      let offset = Int64(request.value(forHTTPHeaderField: "Upload-Offset")!)!
      let newOffset = offset + Int64(body.count)
      guard newOffset < 6 else {
        return .success(ResumableUploadURLProtocol.Payload(
          statusCode: 200,
          body: Data("{\"id\":\"asset-\(newOffset)\",\"status\":\"created\"}".utf8)
        ))
      }
      return .success(ResumableUploadURLProtocol.Payload(
        statusCode: 204,
        headers: ["Upload-Offset": String(newOffset)]
      ))
    }
    let engine = makeEngine(store: store, control: control)
    let completed = expectation(description: "both queued tasks")
    completed.expectedFulfillmentCount = 2
    let firstRequest = makeRequest(path: first.path, size: 6, clientTaskId: "first")
    let secondRequest = makeRequest(path: second.path, size: 6, clientTaskId: "second")

    engine.upload(firstRequest) { result in
      XCTAssertEqual(result.state, .completed)
      completed.fulfill()
    }
    engine.upload(secondRequest) { result in
      XCTAssertEqual(result.state, .completed)
      completed.fulfill()
    }

    wait(for: [completed], timeout: 5)
    XCTAssertEqual(ResumableUploadURLProtocol.maximumActiveTasks, 1)
    XCTAssertEqual(try store.loadAll().map(\.state), [.completed, .completed])
  }

  func testCancellationPreservesProgressAndCanResume() throws {
    let source = try makeFile(name: "asset.mov", data: Data("abcdefgh".utf8))
    let store = try makeStore()
    var record = ResumableUploadTaskRecord(request: makeRequest(path: source.path, size: 8))
    record.sessionId = "kept-session"
    record.offset = 4
    record.state = .paused
    record.needsReconciliation = true
    try store.save(record)

    var headCount = 0
    let control = ResumableUploadTestControl { request in
      headCount += 1
      return .success(ResumableUploadHTTPResponse(
        statusCode: 204,
        headers: ["Upload-Offset": "6", "Upload-Length": "8"]
      ))
    }
    ResumableUploadURLProtocol.handler = { _, body in
      XCTAssertEqual(body, Data("gh".utf8))
      return .success(ResumableUploadURLProtocol.Payload(
        statusCode: 200,
        body: Data("{\"id\":\"resumed-asset\",\"status\":\"created\"}".utf8)
      ))
    }
    let engine = makeEngine(store: store, control: control)
    let cancelled = expectation(description: "cancelled upload")
    engine.cancel(clientTaskId: "task") { result in
      XCTAssertEqual(result.state, .cancelled)
      XCTAssertEqual(result.offset, 4)
      cancelled.fulfill()
    }
    wait(for: [cancelled], timeout: 2)
    XCTAssertEqual(try store.load(clientTaskId: "task")?.sessionId, "kept-session")
    XCTAssertEqual(try store.load(clientTaskId: "task")?.offset, 4)

    let resumed = expectation(description: "resumed upload")
    engine.upload(makeRequest(path: source.path, size: 8)) { result in
      XCTAssertEqual(result.state, .completed)
      XCTAssertEqual(result.assetId, "resumed-asset")
      resumed.fulfill()
    }
    wait(for: [resumed], timeout: 5)
    XCTAssertEqual(headCount, 1)
  }

  func testMissingSessionRecreatesUploadBeforeAppending() throws {
    let source = try makeFile(name: "asset.mov", data: Data("abcdefgh".utf8))
    let store = try makeStore()
    var record = ResumableUploadTaskRecord(request: makeRequest(path: source.path, size: 8))
    record.sessionId = "expired-session"
    record.offset = 2
    record.state = .paused
    try store.save(record)

    let control = ResumableUploadTestControl { request in
      switch request.httpMethod {
      case "HEAD":
        return .success(ResumableUploadHTTPResponse(statusCode: 404))
      case "POST":
        XCTAssertEqual(request.url?.path, "/api/uploads")
        return .success(self.sessionResponse(sessionId: "current-session", offset: 0, chunkSize: 4))
      default:
        XCTFail("Unexpected control method \(request.httpMethod ?? "nil")")
        return .failure(URLError(.badURL))
      }
    }
    var receivedOffsets: [String] = []
    ResumableUploadURLProtocol.handler = { request, body in
      XCTAssertEqual(request.url?.path, "/api/uploads/current-session")
      let offset = request.value(forHTTPHeaderField: "Upload-Offset")!
      receivedOffsets.append(offset)
      if offset == "0" {
        XCTAssertEqual(body, Data("abcd".utf8))
        return .success(ResumableUploadURLProtocol.Payload(
          statusCode: 204,
          headers: ["Upload-Offset": "4"]
        ))
      }
      XCTAssertEqual(body, Data("efgh".utf8))
      return .success(ResumableUploadURLProtocol.Payload(
        statusCode: 200,
        body: Data("{\"id\":\"found-asset\",\"status\":\"created\"}".utf8)
      ))
    }
    let engine = makeEngine(store: store, control: control)
    let completed = expectation(description: "recreated upload completed")
    engine.upload(makeRequest(path: source.path, size: 8)) { result in
      XCTAssertEqual(result.state, .completed)
      XCTAssertEqual(result.assetId, "found-asset")
      completed.fulfill()
    }

    wait(for: [completed], timeout: 5)
    XCTAssertEqual(receivedOffsets, ["0", "4"])
    XCTAssertEqual(try store.load(clientTaskId: "task")?.sessionId, "current-session")
  }

  func testNetworkFailurePausesAndRetainsSession() throws {
    let source = try makeFile(name: "asset.mov", data: Data("abcdefgh".utf8))
    let store = try makeStore()
    let control = ResumableUploadTestControl { _ in .success(self.sessionResponse(offset: 0, chunkSize: 8)) }
    ResumableUploadURLProtocol.handler = { _, _ in .failure(URLError(.networkConnectionLost)) }
    let engine = makeEngine(store: store, control: control)
    let paused = expectation(description: "paused after network loss")
    engine.upload(makeRequest(path: source.path, size: 8)) { result in
      XCTAssertEqual(result.state, .paused)
      paused.fulfill()
    }

    wait(for: [paused], timeout: 5)
    let record = try XCTUnwrap(store.load(clientTaskId: "task"))
    XCTAssertEqual(record.state, .paused)
    XCTAssertEqual(record.sessionId, "session")
    XCTAssertEqual(record.offset, 0)
    XCTAssertTrue(record.needsReconciliation)
    XCTAssertFalse(FileManager.default.fileExists(atPath: store.chunkURL(clientTaskId: "task").path))
  }

  func testTransientServerErrorRetriesTheChunk() throws {
    let source = try makeFile(name: "asset.mov", data: Data("abcdefgh".utf8))
    let store = try makeStore()
    let control = ResumableUploadTestControl { _ in .success(self.sessionResponse(offset: 0, chunkSize: 8)) }
    var attempts = 0
    ResumableUploadURLProtocol.handler = { _, _ in
      attempts += 1
      guard attempts > 2 else {
        return .success(ResumableUploadURLProtocol.Payload(statusCode: 503))
      }
      return .success(ResumableUploadURLProtocol.Payload(
        statusCode: 200,
        body: Data("{\"id\":\"asset-id\",\"status\":\"created\"}".utf8)
      ))
    }
    let engine = makeEngine(store: store, control: control, retryDelays: [0, 0])
    let completed = expectation(description: "completed after transient errors")
    engine.upload(makeRequest(path: source.path, size: 8)) { result in
      XCTAssertEqual(result.state, .completed)
      completed.fulfill()
    }

    wait(for: [completed], timeout: 5)
    XCTAssertEqual(attempts, 3)
  }

  func testIncompleteRetainedSourceIsReplaced() throws {
    let source = try makeFile(name: "asset.mov", data: Data("abcdefgh".utf8))
    let store = try makeStore()
    try Data("abc".utf8).write(to: store.sourceURL(clientTaskId: "task"))
    let control = ResumableUploadTestControl { _ in .success(self.sessionResponse(offset: 0, chunkSize: 8)) }
    var uploaded: Data?
    ResumableUploadURLProtocol.handler = { _, body in
      uploaded = body
      return .success(ResumableUploadURLProtocol.Payload(
        statusCode: 200,
        body: Data("{\"id\":\"asset-id\",\"status\":\"created\"}".utf8)
      ))
    }
    let engine = makeEngine(store: store, control: control)
    let completed = expectation(description: "completed from the replacement source")
    engine.upload(makeRequest(path: source.path, size: 8)) { result in
      XCTAssertEqual(result.state, .completed)
      completed.fulfill()
    }

    wait(for: [completed], timeout: 5)
    XCTAssertEqual(uploaded, Data("abcdefgh".utf8))
  }

  func testOldServerReturnsUnsupportedWithoutPatching() throws {
    let source = try makeFile(name: "asset.mov", data: Data("abcdefgh".utf8))
    let store = try makeStore()
    var creationCount = 0
    let control = ResumableUploadTestControl { _ in
      creationCount += 1
      return .success(ResumableUploadHTTPResponse(statusCode: 404))
    }
    ResumableUploadURLProtocol.handler = { _, _ in
      XCTFail("An unsupported server must not receive an append")
      return .failure(URLError(.unsupportedURL))
    }
    let engine = makeEngine(store: store, control: control)

    for attempt in 0..<2 {
      let resultReceived = expectation(description: "unsupported result \(attempt)")
      engine.upload(makeRequest(path: source.path, size: 8)) { result in
        XCTAssertEqual(result.state, .unsupported)
        resultReceived.fulfill()
      }
      wait(for: [resultReceived], timeout: 2)
    }
    XCTAssertEqual(creationCount, 2)
  }

  func testNewTaskAfterReconciliationCreatesSessionAndCompletes() throws {
    let source = try makeFile(name: "new-task.mov", data: Data("abcdefgh".utf8))
    let store = try makeStore()
    var reconcileNativeTasks: (([URLSessionTask]) -> Void)?
    var creationCount = 0
    let control = ResumableUploadTestControl { request in
      creationCount += 1
      XCTAssertEqual(request.httpMethod, "POST")
      return .success(self.sessionResponse(offset: 0, chunkSize: 8))
    }
    ResumableUploadURLProtocol.handler = { request, body in
      XCTAssertEqual(request.value(forHTTPHeaderField: "Upload-Offset"), "0")
      XCTAssertEqual(body, Data("abcdefgh".utf8))
      return .success(ResumableUploadURLProtocol.Payload(
        statusCode: 200,
        body: Data("{\"id\":\"new-asset\",\"status\":\"created\"}".utf8)
      ))
    }
    let engine = makeEngine(store: store, control: control) { _, completion in
      reconcileNativeTasks = completion
    }
    reconcileNativeTasks?([])
    let completed = expectation(description: "new task after reconciliation")

    engine.upload(makeRequest(path: source.path, size: 8)) { result in
      XCTAssertEqual(result.state, .completed)
      XCTAssertEqual(result.assetId, "new-asset")
      completed.fulfill()
    }

    wait(for: [completed], timeout: 5)
    XCTAssertEqual(creationCount, 1)
    XCTAssertEqual(try store.load(clientTaskId: "task")?.sessionId, "session")
  }

  func testBackgroundCompletionWaitsForDeferredEventReconciliation() throws {
    let source = try makeFile(name: "background-task.mov", data: Data("abcdefgh".utf8))
    let store = try makeStore()
    let staleSession = URLSession(configuration: .ephemeral)
    let staleTask = staleSession.uploadTask(
      with: URLRequest(url: URL(string: "https://example.test/api/uploads/session")!),
      fromFile: source
    )
    staleTask.taskDescription = "task"
    var record = ResumableUploadTaskRecord(request: makeRequest(path: source.path, size: 8))
    record.sessionId = "session"
    record.offset = 1
    record.state = .running
    record.needsReconciliation = true
    record.taskIdentifier = staleTask.taskIdentifier
    try store.save(record)

    let inspectionStarted = expectation(description: "offset inspection started")
    let releaseInspection = DispatchSemaphore(value: 0)
    var events: [String] = []
    let control = ResumableUploadTestControl { request in
      XCTAssertEqual(request.httpMethod, "HEAD")
      events.append("inspection-started")
      inspectionStarted.fulfill()
      XCTAssertEqual(releaseInspection.wait(timeout: .now() + 2), .success)
      events.append("inspection-finished")
      return .success(ResumableUploadHTTPResponse(
        statusCode: 204,
        headers: ["Upload-Offset": "2", "Upload-Length": "8"]
      ))
    }
    ResumableUploadURLProtocol.handler = { _, body in
      XCTAssertEqual(body, Data("cdefgh".utf8))
      return .success(ResumableUploadURLProtocol.Payload(
        statusCode: 200,
        body: Data("{\"id\":\"background-asset\",\"status\":\"created\"}".utf8)
      ))
    }
    var reconcileNativeTasks: (([URLSessionTask]) -> Void)?
    let engine = makeEngine(store: store, control: control) { _, completion in
      reconcileNativeTasks = completion
    }
    let applicationFinished = expectation(description: "application events released")
    var scheduledChunkIdentifier: Int?
    var completedResult: ResumableUploadTaskResult?
    let uploadCompleted = expectation(description: "background upload completed")

    engine.upload(makeRequest(path: source.path, size: 8)) { result in
      completedResult = result
      uploadCompleted.fulfill()
    }
    engine.urlSession(staleSession, task: staleTask, didCompleteWithError: URLError(.networkConnectionLost))
    engine.handleEventsForBackgroundURLSession(
      identifier: ResumableUploadEngine.backgroundSessionIdentifier
    ) {
      XCTAssertFalse(events.contains("application-released"))
      events.append("application-released")
      scheduledChunkIdentifier = try? store.load(clientTaskId: "task")?.taskIdentifier
      applicationFinished.fulfill()
    }
    engine.urlSessionDidFinishEvents(forBackgroundURLSession: staleSession)
    reconcileNativeTasks?([])

    wait(for: [inspectionStarted], timeout: 2)
    XCTAssertFalse(events.contains("application-released"))
    releaseInspection.signal()
    wait(for: [applicationFinished], timeout: 2)
    XCTAssertNotNil(scheduledChunkIdentifier)
    XCTAssertTrue(events.contains("application-released"))
    XCTAssertLessThan(
      events.firstIndex(of: "inspection-finished")!,
      events.firstIndex(of: "application-released")!
    )
    wait(for: [uploadCompleted], timeout: 2)
    XCTAssertEqual(completedResult?.state, .completed)
    staleSession.invalidateAndCancel()
  }

  func testNewUploadPersistenceFailureCompletesWithFailedResult() throws {
    let source = try makeFile(name: "failed-save.mov", data: Data("abcdefgh".utf8))
    let store = ResumableUploadFailingStore(base: try makeStore())
    store.failWrites = true
    let engine = makeEngine(store: store, control: ResumableUploadTestControl { _ in
      .failure(URLError(.networkConnectionLost))
    })
    let completed = expectation(description: "new upload persistence error")
    var receivedResult: ResumableUploadTaskResult?

    engine.upload(makeRequest(path: source.path, size: 8)) { result in
      receivedResult = result
      completed.fulfill()
    }

    wait(for: [completed], timeout: 2)
    XCTAssertEqual(receivedResult?.state, .failed)
    XCTAssertNotEqual(receivedResult?.state, .queued)
    XCTAssertTrue(receivedResult?.errorMessage?.contains("Could not persist upload state") == true)
  }

  func testReplayPersistenceFailureCompletesWithFailedResult() throws {
    let source = try makeFile(name: "failed-replay.mov", data: Data("abcdefgh".utf8))
    let store = ResumableUploadFailingStore(base: try makeStore())
    var record = ResumableUploadTaskRecord(request: makeRequest(path: source.path, size: 8))
    record.sessionId = "session"
    record.offset = 8
    record.state = .completed
    record.assetId = "existing-asset"
    try store.save(record)
    store.failWrites = true
    let engine = makeEngine(store: store, control: ResumableUploadTestControl { _ in
      .failure(URLError(.networkConnectionLost))
    })
    let completed = expectation(description: "replay persistence error")
    var receivedResult: ResumableUploadTaskResult?

    engine.upload(makeRequest(path: source.path, size: 8)) { result in
      receivedResult = result
      completed.fulfill()
    }

    wait(for: [completed], timeout: 2)
    XCTAssertEqual(receivedResult?.state, .failed)
    XCTAssertTrue(receivedResult?.errorMessage?.contains("Could not persist upload state") == true)
  }

  func testCancelPersistenceFailureCompletesWithFailedResult() throws {
    let source = try makeFile(name: "failed-cancel.mov", data: Data("abcdefgh".utf8))
    let store = ResumableUploadFailingStore(base: try makeStore())
    var record = ResumableUploadTaskRecord(request: makeRequest(path: source.path, size: 8))
    record.sessionId = "session"
    record.offset = 4
    record.state = .paused
    try store.save(record)
    store.failWrites = true
    let engine = makeEngine(store: store, control: ResumableUploadTestControl { _ in
      .failure(URLError(.networkConnectionLost))
    })
    let completed = expectation(description: "cancellation persistence error")
    var receivedResult: ResumableUploadTaskResult?

    engine.cancel(clientTaskId: "task") { result in
      receivedResult = result
      completed.fulfill()
    }

    wait(for: [completed], timeout: 2)
    XCTAssertEqual(receivedResult?.state, .failed)
    XCTAssertTrue(receivedResult?.errorMessage?.contains("Could not persist upload state") == true)
  }

  func testIntermediatePersistenceFailureCompletesJoinedCallersOnce() throws {
    let source = try makeFile(name: "failed-intermediate.mov", data: Data("abcdefgh".utf8))
    let store = ResumableUploadFailingStore(base: try makeStore())
    store.shouldFail = { record in
      guard record.sessionId == "session" && record.state == .running else { return false }
      store.failWrites = true
      return true
    }
    let creationStarted = expectation(description: "session creation started")
    let releaseCreation = DispatchSemaphore(value: 0)
    let control = ResumableUploadTestControl { request in
      XCTAssertEqual(request.httpMethod, "POST")
      creationStarted.fulfill()
      XCTAssertEqual(releaseCreation.wait(timeout: .now() + 2), .success)
      return .success(self.sessionResponse(offset: 0, chunkSize: 8))
    }
    let engine = makeEngine(store: store, control: control)
    let completed = expectation(description: "joined callers received persistence failure")
    completed.expectedFulfillmentCount = 2
    var receivedResults: [ResumableUploadTaskResult] = []
    var terminalResults: [ResumableUploadTaskResult] = []
    engine.onComplete = { terminalResults.append($0) }

    engine.upload(makeRequest(path: source.path, size: 8)) { result in
      receivedResults.append(result)
      completed.fulfill()
    }
    engine.upload(makeRequest(path: source.path, size: 8)) { result in
      receivedResults.append(result)
      completed.fulfill()
    }
    wait(for: [creationStarted], timeout: 2)
    releaseCreation.signal()

    wait(for: [completed], timeout: 2)
    XCTAssertEqual(receivedResults.count, 2)
    XCTAssertTrue(receivedResults.allSatisfy { $0.state == .failed })
    XCTAssertTrue(receivedResults.allSatisfy { $0.errorMessage?.contains("Could not persist upload state") == true })
    XCTAssertEqual(terminalResults.map(\.state), [.failed])
    XCTAssertEqual(try store.base.load(clientTaskId: "task")?.state, .running)
    XCTAssertNil(try store.base.load(clientTaskId: "task")?.sessionId)
  }

  func testCompletionPersistenceFailureReturnsFailedResultOnce() throws {
    let source = try makeFile(name: "failed-completion.mov", data: Data("abcdefgh".utf8))
    let store = ResumableUploadFailingStore(base: try makeStore())
    store.shouldFail = { $0.state == .completed }
    let control = ResumableUploadTestControl { _ in .success(self.sessionResponse(offset: 0, chunkSize: 8)) }
    ResumableUploadURLProtocol.handler = { _, _ in
      .success(ResumableUploadURLProtocol.Payload(
        statusCode: 200,
        body: Data("{\"id\":\"created-asset\",\"status\":\"created\"}".utf8)
      ))
    }
    let engine = makeEngine(store: store, control: control)
    let completed = expectation(description: "completion persistence failure")
    var receivedResults: [ResumableUploadTaskResult] = []
    var terminalResults: [ResumableUploadTaskResult] = []
    engine.onComplete = { terminalResults.append($0) }

    engine.upload(makeRequest(path: source.path, size: 8)) { result in
      receivedResults.append(result)
      completed.fulfill()
    }

    wait(for: [completed], timeout: 2)
    XCTAssertEqual(receivedResults.map(\.state), [.failed])
    XCTAssertEqual(terminalResults.map(\.state), [.failed])
    XCTAssertTrue(receivedResults[0].errorMessage?.contains("Could not persist upload state") == true)
    XCTAssertEqual(try store.base.load(clientTaskId: "task")?.state, .failed)
  }

  func testCancelPersistenceFailureCompletesUploadAndCancelCallersOnce() throws {
    let source = try makeFile(name: "failed-joined-cancel.mov", data: Data("abcdefgh".utf8))
    let store = ResumableUploadFailingStore(base: try makeStore())
    var record = ResumableUploadTaskRecord(request: makeRequest(path: source.path, size: 8))
    record.sessionId = "session"
    record.offset = 4
    record.state = .paused
    try store.save(record)
    let inspectionStarted = expectation(description: "inspection before cancellation")
    let releaseInspection = DispatchSemaphore(value: 0)
    let control = ResumableUploadTestControl { _ in
      inspectionStarted.fulfill()
      XCTAssertEqual(releaseInspection.wait(timeout: .now() + 2), .success)
      return .success(ResumableUploadHTTPResponse(
        statusCode: 204,
        headers: ["Upload-Offset": "4", "Upload-Length": "8"]
      ))
    }
    let engine = makeEngine(store: store, control: control)
    let completed = expectation(description: "upload and cancel callers received persistence failure")
    completed.expectedFulfillmentCount = 2
    var receivedResults: [ResumableUploadTaskResult] = []
    var terminalResults: [ResumableUploadTaskResult] = []
    engine.onComplete = { terminalResults.append($0) }

    engine.upload(makeRequest(path: source.path, size: 8)) { result in
      receivedResults.append(result)
      completed.fulfill()
    }
    wait(for: [inspectionStarted], timeout: 2)
    store.failWrites = true
    engine.cancel(clientTaskId: "task") { result in
      receivedResults.append(result)
      completed.fulfill()
    }

    wait(for: [completed], timeout: 2)
    releaseInspection.signal()
    XCTAssertEqual(receivedResults.count, 2)
    XCTAssertTrue(receivedResults.allSatisfy { $0.state == .failed })
    XCTAssertEqual(terminalResults.map(\.state), [.failed])
  }

  func testCompletedUploadRecreatesSessionAfterRemoteDeletion() throws {
    let source = try makeFile(name: "deleted-asset.mov", data: Data("abcdefgh".utf8))
    let store = try makeStore()
    var record = ResumableUploadTaskRecord(request: makeRequest(path: source.path, size: 8))
    record.state = .completed
    record.offset = 8
    record.sessionId = "deleted-session"
    record.assetId = "deleted-asset"
    record.needsReconciliation = false
    try store.save(record)
    var methods: [String] = []
    let control = ResumableUploadTestControl { request in
      let method = request.httpMethod ?? ""
      methods.append(method)
      if method == "HEAD" {
        return .success(ResumableUploadHTTPResponse(statusCode: 404))
      }
      return .success(ResumableUploadHTTPResponse(
        statusCode: 200,
        body: Data("{\"id\":\"replacement-asset\",\"status\":\"created\"}".utf8)
      ))
    }
    let engine = makeEngine(store: store, control: control)
    let completed = expectation(description: "remote deletion recovered")

    engine.upload(makeRequest(path: source.path, size: 8)) { result in
      XCTAssertEqual(result.state, .completed)
      XCTAssertEqual(result.assetId, "replacement-asset")
      completed.fulfill()
    }

    wait(for: [completed], timeout: 5)
    XCTAssertEqual(methods, ["HEAD", "POST"])
    XCTAssertEqual(try store.load(clientTaskId: "task")?.assetId, "replacement-asset")
  }

  func testExplicitSubmissionReplacesFailedCredentialAndMetadata() throws {
    let source = try makeFile(name: "new-login.mov", data: Data("abcdefgh".utf8))
    let store = try makeStore()
    var oldRequest = makeRequest(path: "/removed-old-export.mov", size: 8)
    oldRequest.fields = ["isFavorite": "false"]
    var record = ResumableUploadTaskRecord(request: oldRequest)
    record.state = .failed
    record.sessionId = "old-login-session"
    record.accessTokenHash = "old-login-hash"
    try store.save(record)
    var methods: [String] = []
    let control = ResumableUploadTestControl { request in
      methods.append(request.httpMethod ?? "")
      return .success(ResumableUploadHTTPResponse(
        statusCode: 200,
        body: Data("{\"id\":\"new-login-asset\",\"status\":\"created\"}".utf8)
      ))
    }
    let engine = makeEngine(store: store, control: control, accessToken: "new-login-token")
    let completed = expectation(description: "new login starts a fresh upload")
    var request = makeRequest(path: source.path, size: 8)
    request.fields = ["isFavorite": "true"]

    engine.upload(request) { result in
      XCTAssertEqual(result.state, .completed)
      XCTAssertEqual(result.assetId, "new-login-asset")
      completed.fulfill()
    }

    wait(for: [completed], timeout: 5)
    let restored = try XCTUnwrap(store.load(clientTaskId: "task"))
    XCTAssertEqual(methods, ["POST"])
    XCTAssertNil(restored.sessionId)
    XCTAssertEqual(restored.request.fields, ["isFavorite": "true"])
    XCTAssertNotEqual(restored.accessTokenHash, "old-login-hash")
    XCTAssertNotEqual(restored.accessTokenHash, "new-login-token")
  }

  func testQueuedUploadDoesNotRunUnderDifferentCredential() throws {
    let source = try makeFile(name: "old-account.mov", data: Data("abcdefgh".utf8))
    let store = try makeStore()
    var record = ResumableUploadTaskRecord(request: makeRequest(path: source.path, size: 8))
    record.accessTokenHash = "old-account-hash"
    try store.save(record)
    let control = ResumableUploadTestControl { _ in
      XCTFail("A queued task must not use another account's cookie")
      return .failure(URLError(.userAuthenticationRequired))
    }
    var reconcile: (([URLSessionTask]) -> Void)?
    let engine = makeEngine(store: store, control: control, accessToken: "new-account-token") { _, completion in
      reconcile = completion
    }
    let rejected = expectation(description: "queued account mismatch rejected")

    engine.onComplete = { result in
      XCTAssertEqual(result.state, .failed)
      XCTAssertTrue(result.errorMessage?.contains("account") == true)
      rejected.fulfill()
    }
    reconcile?([])

    wait(for: [rejected], timeout: 2)
    XCTAssertEqual(try store.load(clientTaskId: "task")?.accessTokenHash, "old-account-hash")
  }

  func testSourceSurvivesDartCleanupUntilCompletion() throws {
    let source = try makeFile(name: "temporary-source.mov", data: Data("abcdefgh".utf8))
    let store = try makeStore()
    let control = ResumableUploadTestControl { _ in
      do {
        try FileManager.default.removeItem(at: source)
      } catch {
        return .failure(error)
      }
      return .success(self.sessionResponse(offset: 0, chunkSize: 8))
    }
    ResumableUploadURLProtocol.handler = { _, body in
      XCTAssertEqual(body, Data("abcdefgh".utf8))
      return .success(ResumableUploadURLProtocol.Payload(
        statusCode: 200,
        body: Data("{\"id\":\"durable-source-asset\",\"status\":\"created\"}".utf8)
      ))
    }
    let engine = makeEngine(store: store, control: control)
    let completed = expectation(description: "durable source completed")

    engine.upload(makeRequest(path: source.path, size: 8)) { result in
      XCTAssertEqual(result.state, .completed)
      completed.fulfill()
    }

    wait(for: [completed], timeout: 5)
    XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
    XCTAssertFalse(FileManager.default.fileExists(atPath: store.sourceURL(clientTaskId: "task").path))
  }

  func testRepeatedOffsetConflictsStopAfterThreeAttempts() throws {
    let source = try makeFile(name: "conflict-loop.mov", data: Data("abcdefgh".utf8))
    let store = try makeStore()
    var headCount = 0
    let control = ResumableUploadTestControl { request in
      if request.httpMethod == "POST" {
        return .success(self.sessionResponse(offset: 0, chunkSize: 8))
      }
      headCount += 1
      return .success(ResumableUploadHTTPResponse(
        statusCode: 204,
        headers: ["Upload-Offset": "0", "Upload-Length": "8"]
      ))
    }
    var appendCount = 0
    ResumableUploadURLProtocol.handler = { _, _ in
      appendCount += 1
      return .success(ResumableUploadURLProtocol.Payload(
        statusCode: 409,
        headers: ["Upload-Offset": "0"]
      ))
    }
    let engine = makeEngine(store: store, control: control)
    let failed = expectation(description: "bounded offset conflicts")

    engine.upload(makeRequest(path: source.path, size: 8)) { result in
      XCTAssertEqual(result.state, .failed)
      XCTAssertTrue(result.errorMessage?.contains("repeatedly rejected") == true)
      failed.fulfill()
    }

    wait(for: [failed], timeout: 5)
    XCTAssertEqual(appendCount, 3)
    XCTAssertEqual(headCount, 2)
  }

  func testRepeatedMissingSessionsStopAfterBoundedRecovery() throws {
    let source = try makeFile(name: "missing-loop.mov", data: Data("abcdefgh".utf8))
    let store = try makeStore()
    var creationCount = 0
    let control = ResumableUploadTestControl { _ in
      creationCount += 1
      return .success(self.sessionResponse(offset: 0, chunkSize: 8))
    }
    var appendCount = 0
    ResumableUploadURLProtocol.handler = { _, _ in
      appendCount += 1
      return .success(ResumableUploadURLProtocol.Payload(statusCode: 404))
    }
    let engine = makeEngine(store: store, control: control)
    let failed = expectation(description: "bounded missing session recovery")

    engine.upload(makeRequest(path: source.path, size: 8)) { result in
      XCTAssertEqual(result.state, .failed)
      XCTAssertTrue(result.errorMessage?.contains("repeatedly discarded") == true)
      failed.fulfill()
    }

    wait(for: [failed], timeout: 5)
    XCTAssertEqual(creationCount, 4)
    XCTAssertEqual(appendCount, 4)
  }

  func testAppendRejectsUnexpectedCommittedOffset() throws {
    let source = try makeFile(name: "wrong-offset.mov", data: Data("abcdefgh".utf8))
    let store = try makeStore()
    let control = ResumableUploadTestControl { _ in
      .success(self.sessionResponse(offset: 0, chunkSize: 4))
    }
    ResumableUploadURLProtocol.handler = { _, _ in
      .success(ResumableUploadURLProtocol.Payload(
        statusCode: 204,
        headers: ["Upload-Offset": "8"]
      ))
    }
    let engine = makeEngine(store: store, control: control)
    let failed = expectation(description: "unexpected committed offset")

    engine.upload(makeRequest(path: source.path, size: 8)) { result in
      XCTAssertEqual(result.state, .failed)
      XCTAssertEqual(result.offset, 0)
      XCTAssertTrue(result.errorMessage?.contains("invalid committed Upload-Offset") == true)
      failed.fulfill()
    }

    wait(for: [failed], timeout: 5)
    XCTAssertEqual(try store.load(clientTaskId: "task")?.offset, 0)
  }

  func testCancellingControlRequestReleasesNextUploadAndIgnoresLateResult() throws {
    let firstSource = try makeFile(name: "cancel-control.mov", data: Data("abcdefgh".utf8))
    let secondSource = try makeFile(name: "next-control.mov", data: Data("uvwxyz".utf8))
    let store = try makeStore()
    let firstStarted = expectation(description: "first creation started")
    let releaseFirst = DispatchSemaphore(value: 0)
    var creationCount = 0
    var cancellationCount = 0
    let control = ResumableUploadTestControl { _ in
      creationCount += 1
      if creationCount == 1 {
        firstStarted.fulfill()
        XCTAssertEqual(releaseFirst.wait(timeout: .now() + 2), .success)
      }
      return .success(self.sessionResponse(offset: 0, chunkSize: 8))
    }
    control.onCancel = { cancellationCount += 1 }
    ResumableUploadURLProtocol.handler = { _, body in
      XCTAssertEqual(body, Data("uvwxyz".utf8))
      return .success(ResumableUploadURLProtocol.Payload(
        statusCode: 200,
        body: Data("{\"id\":\"next-asset\",\"status\":\"created\"}".utf8)
      ))
    }
    let engine = makeEngine(store: store, control: control)
    let cancelled = expectation(description: "first upload cancelled")
    let completed = expectation(description: "next upload completed")
    engine.upload(makeRequest(path: firstSource.path, size: 8)) { _ in }
    engine.upload(makeRequest(path: secondSource.path, size: 6, clientTaskId: "second")) { result in
      XCTAssertEqual(result.state, .completed)
      XCTAssertEqual(result.assetId, "next-asset")
      completed.fulfill()
    }
    wait(for: [firstStarted], timeout: 2)

    engine.cancel(clientTaskId: "task") { result in
      XCTAssertEqual(result.state, .cancelled)
      cancelled.fulfill()
    }

    wait(for: [cancelled, completed], timeout: 5)
    XCTAssertEqual(cancellationCount, 1)
    releaseFirst.signal()
  }

  private func makeStore() throws -> ResumableUploadTaskStore {
    try ResumableUploadTaskStore(rootDirectory: directory.appendingPathComponent("state", isDirectory: true))
  }

  private func makeFile(name: String, data: Data) throws -> URL {
    let url = directory.appendingPathComponent(name)
    try data.write(to: url)
    return url
  }

  private func makeEngine(
    store: ResumableUploadTaskStoring,
    control: ResumableUploadTestControl,
    accessToken: String? = "test-token",
    retryDelays: [TimeInterval] = [],
    nativeTaskProvider: @escaping (
      URLSession,
      @escaping ([URLSessionTask]) -> Void
    ) -> Void = { session, completion in
      session.getAllTasks { tasks in completion(tasks) }
    }
  ) -> ResumableUploadEngine {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [ResumableUploadURLProtocol.self]
    return ResumableUploadEngine(
      store: store,
      chunkConfiguration: configuration,
      control: control,
      retryDelays: retryDelays,
      accessTokenProvider: { _ in accessToken },
      nativeTaskProvider: nativeTaskProvider
    )
  }

  private func makeRequest(
    path: String,
    size: Int64,
    clientTaskId: String = "task"
  ) -> ResumableUploadTaskRequest {
    ResumableUploadTaskRequest(
      clientTaskId: clientTaskId,
      serverEndpoint: "https://example.test/api",
      headers: ["Authorization": "Bearer test-token"],
      filePath: path,
      originalFileName: "asset.mov",
      fileSize: size,
      checksum: String(repeating: "a", count: 40),
      fields: [:],
      requiresWifi: true
    )
  }

  private func sessionResponse(
    sessionId: String = "session",
    offset: Int64,
    chunkSize: Int64
  ) -> ResumableUploadHTTPResponse {
    _ = offset
    return ResumableUploadHTTPResponse(
      statusCode: 201,
      headers: [
        "Location": "/api/uploads/\(sessionId)",
        "Upload-Complete": "?0",
        "Upload-Limit": "min-size=1, max-append-size=\(chunkSize), max-age=259200",
      ]
    )
  }
}

private final class ResumableUploadFailingStore: ResumableUploadTaskStoring {
  let base: ResumableUploadTaskStore
  var failWrites = false
  var shouldFail: ((ResumableUploadTaskRecord) -> Bool)?

  init(base: ResumableUploadTaskStore) {
    self.base = base
  }

  func loadAll() throws -> [ResumableUploadTaskRecord] {
    try base.loadAll()
  }

  func save(_ record: ResumableUploadTaskRecord) throws {
    if failWrites || shouldFail?(record) == true {
      throw CocoaError(.fileWriteUnknown)
    }
    try base.save(record)
  }

  func chunkURL(clientTaskId: String) -> URL {
    base.chunkURL(clientTaskId: clientTaskId)
  }

  func removeChunk(clientTaskId: String) {
    base.removeChunk(clientTaskId: clientTaskId)
  }

  func sourceURL(clientTaskId: String) -> URL {
    base.sourceURL(clientTaskId: clientTaskId)
  }

  func removeSource(clientTaskId: String) {
    base.removeSource(clientTaskId: clientTaskId)
  }
}

private final class ResumableUploadTestControl: ResumableUploadControlTransport {
  private let handler: (URLRequest) -> Result<ResumableUploadHTTPResponse, Error>
  var onCancel: (() -> Void)?

  init(handler: @escaping (URLRequest) -> Result<ResumableUploadHTTPResponse, Error>) {
    self.handler = handler
  }

  @discardableResult
  func perform(
    _ request: URLRequest,
    completion: @escaping (Result<ResumableUploadHTTPResponse, Error>) -> Void
  ) -> (() -> Void)? {
    DispatchQueue.global().async {
      completion(self.handler(request))
    }
    return { self.onCancel?() }
  }
}

private final class ResumableUploadURLProtocol: URLProtocol {
  struct Payload {
    let statusCode: Int
    var headers: [String: String] = [:]
    var body: Data = Data()
  }

  static var handler: ((URLRequest, Data) -> Result<Payload, Error>)?
  private static let lock = NSLock()
  private static var activeTasks = 0
  private static var peakActiveTasks = 0

  static var maximumActiveTasks: Int {
    lock.lock()
    defer { lock.unlock() }
    return peakActiveTasks
  }

  static func reset() {
    lock.lock()
    activeTasks = 0
    peakActiveTasks = 0
    lock.unlock()
  }

  override class func canInit(with request: URLRequest) -> Bool {
    request.httpMethod == "PATCH"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    Self.lock.lock()
    Self.activeTasks += 1
    Self.peakActiveTasks = max(Self.peakActiveTasks, Self.activeTasks)
    Self.lock.unlock()

    let result = Self.handler?(request, bodyData(request)) ?? .failure(URLError(.badURL))
    DispatchQueue.global().asyncAfter(deadline: .now() + 0.01) {
      Self.lock.lock()
      Self.activeTasks -= 1
      Self.lock.unlock()
      switch result {
      case let .success(payload):
        let response = HTTPURLResponse(
          url: self.request.url!,
          statusCode: payload.statusCode,
          httpVersion: nil,
          headerFields: payload.headers
        )!
        self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if !payload.body.isEmpty {
          self.client?.urlProtocol(self, didLoad: payload.body)
        }
        self.client?.urlProtocolDidFinishLoading(self)
      case let .failure(error):
        self.client?.urlProtocol(self, didFailWithError: error)
      }
    }
  }

  override func stopLoading() {}

  private func bodyData(_ request: URLRequest) -> Data {
    if let body = request.httpBody {
      return body
    }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var result = Data()
    let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 1024)
    defer { buffer.deallocate() }
    while true {
      let count = stream.read(buffer, maxLength: 1024)
      if count <= 0 {
        break
      }
      result.append(buffer, count: count)
    }
    return result
  }
}
