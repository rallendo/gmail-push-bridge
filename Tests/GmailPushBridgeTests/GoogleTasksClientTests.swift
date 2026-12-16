import Foundation
import XCTest
@testable import GmailPushBridge

final class GoogleTasksClientTests: XCTestCase {
    override func tearDown() {
        MockGoogleTasksURLProtocol.reset()
        super.tearDown()
    }

    func testURLBuildersIncludeRequiredQueryParamsAndEncodePathSegments() {
        let listsURL = GoogleTasksClient.tasksListURL(pageToken: nil)
        XCTAssertNotNil(listsURL)
        if let listsURL {
            let components = URLComponents(url: listsURL, resolvingAgainstBaseURL: false)
            XCTAssertEqual(components?.scheme, "https")
            XCTAssertEqual(components?.host, "tasks.googleapis.com")
            XCTAssertEqual(components?.path, "/tasks/v1/users/@me/lists")
            let query = Dictionary(uniqueKeysWithValues: (components?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            XCTAssertNil(query["pageToken"])
        }

        let listsPagedURL = GoogleTasksClient.tasksListURL(pageToken: "next-page-1")
        XCTAssertNotNil(listsPagedURL)
        if let listsPagedURL {
            let components = URLComponents(url: listsPagedURL, resolvingAgainstBaseURL: false)
            let query = Dictionary(uniqueKeysWithValues: (components?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            XCTAssertEqual(query["pageToken"], "next-page-1")
        }

        let listId = "list/with spaces"
        let tasksURL = GoogleTasksClient.tasksURL(listId: listId, pageToken: "tok+2")
        XCTAssertNotNil(tasksURL)
        if let tasksURL {
            XCTAssertTrue(tasksURL.absoluteString.contains("/tasks/v1/lists/list%2Fwith%20spaces/tasks"))
            let components = URLComponents(url: tasksURL, resolvingAgainstBaseURL: false)
            let query = Dictionary(uniqueKeysWithValues: (components?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
            XCTAssertEqual(query["showCompleted"], "true")
            XCTAssertEqual(query["showHidden"], "true")
            XCTAssertEqual(query["showDeleted"], "true")
            XCTAssertEqual(query["maxResults"], "100")
            XCTAssertEqual(query["pageToken"], "tok+2")
        }

        let itemURL = GoogleTasksClient.taskItemURL(listId: "a/b", taskId: "task 1/2")
        XCTAssertNotNil(itemURL)
        if let itemURL {
            XCTAssertEqual(
                itemURL.absoluteString,
                "https://tasks.googleapis.com/tasks/v1/lists/a%2Fb/tasks/task%201%2F2"
            )
        }

        XCTAssertNil(GoogleTasksClient.tasksURL(listId: "", pageToken: nil))
        XCTAssertNil(GoogleTasksClient.taskItemURL(listId: "", taskId: "t1"))
        XCTAssertNil(GoogleTasksClient.taskItemURL(listId: "l1", taskId: ""))
    }

    func testGoogleTasksErrorDescriptionsAreNonEmpty() {
        let errors: [GoogleTasksError] = [
            .unauthorized("bad token"),
            .insufficientScope("missing tasks scope"),
            .apiNotEnabled("disabled"),
            .rateLimited("slow down"),
            .httpError(500, "internal"),
            .invalidURL,
            .decodingFailed("corrupt json"),
            .networkError("offline")
        ]
        for error in errors {
            XCTAssertFalse((error.errorDescription ?? "").isEmpty)
        }
    }

    func testParseDueDateYMDExtractsUTCDateWithoutLocalShift() {
        XCTAssertEqual(GoogleTasksClient.parseDueDateYMD("2026-12-20T00:00:00.000Z"), "2026-12-20")
        XCTAssertEqual(GoogleTasksClient.parseDueDateYMD("2026-01-01T00:00:00Z"), "2026-01-01")
        XCTAssertEqual(GoogleTasksClient.parseDueDateYMD("2026-03-01T23:59:59.999Z"), "2026-03-01")
        XCTAssertNil(GoogleTasksClient.parseDueDateYMD(nil))
        XCTAssertNil(GoogleTasksClient.parseDueDateYMD(""))
        XCTAssertNil(GoogleTasksClient.parseDueDateYMD("2026-12-20"))
        XCTAssertNil(GoogleTasksClient.parseDueDateYMD("not-a-timestamp"))
    }

    func testEncodeCompletionPatchBodyIncludesExplicitNullOnReopen() throws {
        let fixedDate = Date(timeIntervalSince1970: 1_797_459_079) // 2026-12-16T...Z

        let completedData = try GoogleTasksClient.encodeCompletionPatchBody(
            isCompleted: true,
            completedAt: fixedDate
        )
        let completedObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: completedData) as? [String: Any]
        )
        XCTAssertEqual(completedObject["status"] as? String, "completed")
        let completedTimestamp = try XCTUnwrap(completedObject["completed"] as? String)
        XCTAssertTrue(completedTimestamp.hasPrefix("2026-12-16T"))
        XCTAssertTrue(completedTimestamp.hasSuffix("Z"))

        let completedWithoutTimestampData = try GoogleTasksClient.encodeCompletionPatchBody(
            isCompleted: true,
            completedAt: nil
        )
        let completedWithoutTimestampObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: completedWithoutTimestampData) as? [String: Any]
        )
        XCTAssertEqual(completedWithoutTimestampObject["status"] as? String, "completed")
        XCTAssertNil(completedWithoutTimestampObject["completed"])

        let reopenData = try GoogleTasksClient.encodeCompletionPatchBody(
            isCompleted: false,
            completedAt: fixedDate
        )
        let reopenJSONString = try XCTUnwrap(String(data: reopenData, encoding: .utf8))
        XCTAssertTrue(reopenJSONString.contains("\"completed\":null"))
        XCTAssertTrue(reopenJSONString.contains("\"status\":\"needsAction\""))

        let reopenObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: reopenData) as? [String: Any]
        )
        XCTAssertEqual(reopenObject["status"] as? String, "needsAction")
        XCTAssertTrue(reopenObject["completed"] is NSNull)
    }

    func testClassifyHTTPErrorDistinguishesServiceDisabledInsufficientScopeUnauthorizedAndRateLimit() {
        let serviceDisabledBody = Data("""
        {
          "error": {
            "code": 403,
            "message": "Google Tasks API has not been used in project 123 before or it is disabled.",
            "errors": [{"reason": "accessNotConfigured", "domain": "usageLimits", "message": "Disabled"}],
            "details": [{"@type": "type.googleapis.com/google.rpc.ErrorInfo", "reason": "SERVICE_DISABLED"}]
          }
        }
        """.utf8)
        XCTAssertEqual(
            GoogleTasksClient.classifyHTTPError(statusCode: 403, data: serviceDisabledBody),
            .apiNotEnabled("Google Tasks API has not been used in project 123 before or it is disabled.")
        )

        let accessNotConfiguredOnlyBody = Data("""
        {
          "error": {
            "code": 403,
            "message": "Access Not Configured.",
            "errors": [{"reason": "accessNotConfigured", "message": "Access Not Configured."}]
          }
        }
        """.utf8)
        XCTAssertEqual(
            GoogleTasksClient.classifyHTTPError(statusCode: 403, data: accessNotConfiguredOnlyBody),
            .apiNotEnabled("Access Not Configured.")
        )

        let scopeErrorBody = Data("""
        {
          "error": {
            "code": 403,
            "message": "Request had insufficient authentication scopes.",
            "errors": [{"reason": "insufficientPermissions", "message": "Insufficient Permission"}],
            "details": [{"@type": "type.googleapis.com/google.rpc.ErrorInfo", "reason": "ACCESS_TOKEN_SCOPE_INSUFFICIENT"}]
          }
        }
        """.utf8)
        XCTAssertEqual(
            GoogleTasksClient.classifyHTTPError(statusCode: 403, data: scopeErrorBody),
            .insufficientScope("Request had insufficient authentication scopes.")
        )

        let insufficientPermissionsOnlyBody = Data("""
        {
          "error": {
            "code": 403,
            "message": "Insufficient Permission",
            "errors": [{"reason": "insufficientPermissions", "message": "Insufficient Permission"}]
          }
        }
        """.utf8)
        XCTAssertEqual(
            GoogleTasksClient.classifyHTTPError(statusCode: 403, data: insufficientPermissionsOnlyBody),
            .insufficientScope("Insufficient Permission")
        )

        let unauthorizedBody = Data("""
        {"error":{"code":401,"message":"Invalid Credentials"}}
        """.utf8)
        XCTAssertEqual(
            GoogleTasksClient.classifyHTTPError(statusCode: 401, data: unauthorizedBody),
            .unauthorized("Invalid Credentials")
        )

        let rateLimitBody = Data("""
        {"error":{"code":429,"message":"Quota exceeded"}}
        """.utf8)
        XCTAssertEqual(
            GoogleTasksClient.classifyHTTPError(statusCode: 429, data: rateLimitBody),
            .rateLimited("Quota exceeded")
        )

        XCTAssertEqual(
            GoogleTasksClient.classifyHTTPError(statusCode: 500, data: Data("Server Error".utf8)),
            .httpError(500, "Server Error")
        )
    }

    func testFetchTaskListsAndTasksFollowsPaginationWithMockURLProtocol() async throws {
        var recordedRequests: [URLRequest] = []
        MockGoogleTasksURLProtocol.setHandler { request in
            recordedRequests.append(request)
            let url = try XCTUnwrap(request.url)
            let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
            let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })

            if components.path == "/tasks/v1/users/@me/lists" {
                let json: String
                if query["pageToken"] == nil {
                    json = """
                    {
                      "items": [{"id": "list-1", "title": "My Tasks", "updated": "2026-12-16T10:00:00.000Z"}],
                      "nextPageToken": "lists-p2"
                    }
                    """
                } else if query["pageToken"] == "lists-p2" {
                    json = """
                    {
                      "items": [{"id": "list-2", "title": "Work", "updated": null}]
                    }
                    """
                } else {
                    XCTFail("Unexpected list pageToken: \(String(describing: query["pageToken"]))")
                    json = "{}"
                }
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, Data(json.utf8))
            }

            if components.path == "/tasks/v1/lists/list-1/tasks" {
                XCTAssertEqual(query["showCompleted"], "true")
                XCTAssertEqual(query["showHidden"], "true")
                XCTAssertEqual(query["showDeleted"], "true")
                XCTAssertEqual(query["maxResults"], "100")

                let json: String
                if query["pageToken"] == nil {
                    json = """
                    {
                      "items": [
                        {
                          "id": "task-1",
                          "title": "Buy milk",
                          "notes": "2%",
                          "status": "needsAction",
                          "due": "2026-12-20T00:00:00.000Z",
                          "updated": "2026-12-16T09:00:00.000Z"
                        }
                      ],
                      "nextPageToken": "tasks-p2"
                    }
                    """
                } else if query["pageToken"] == "tasks-p2" {
                    json = """
                    {
                      "items": [
                        {
                          "id": "task-2",
                          "title": "Done task",
                          "status": "completed",
                          "completed": "2026-12-15T12:00:00.000Z",
                          "hidden": true
                        }
                      ]
                    }
                    """
                } else {
                    XCTFail("Unexpected task pageToken: \(String(describing: query["pageToken"]))")
                    json = "{}"
                }
                let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (response, Data(json.utf8))
            }

            XCTFail("Unexpected path: \(components.path)")
            let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            return (response, Data())
        }

        let client = GoogleTasksClient(urlSession: makeMockSession()) {
            "test-access-token"
        }

        let lists = try await client.fetchTaskLists()
        XCTAssertEqual(lists, [
            GoogleTaskList(id: "list-1", title: "My Tasks", updated: "2026-12-16T10:00:00.000Z"),
            GoogleTaskList(id: "list-2", title: "Work", updated: nil)
        ])

        let tasks = try await client.fetchTasks(inList: "list-1")
        XCTAssertEqual(tasks, [
            GoogleTask(
                id: "task-1",
                title: "Buy milk",
                notes: "2%",
                status: "needsAction",
                due: "2026-12-20T00:00:00.000Z",
                completed: nil,
                updated: "2026-12-16T09:00:00.000Z",
                parent: nil,
                deleted: nil,
                hidden: nil
            ),
            GoogleTask(
                id: "task-2",
                title: "Done task",
                notes: nil,
                status: "completed",
                due: nil,
                completed: "2026-12-15T12:00:00.000Z",
                updated: nil,
                parent: nil,
                deleted: nil,
                hidden: true
            )
        ])

        XCTAssertEqual(recordedRequests.count, 4)
        for req in recordedRequests {
            XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer test-access-token")
            XCTAssertEqual(req.httpMethod, "GET")
        }
    }

    func testPatchTaskCompletionSendsPATCHWithExplicitNullWhenReopening() async throws {
        var capturedMethod: String?
        var capturedAuth: String?
        var capturedContentType: String?
        var capturedBody: Data?

        MockGoogleTasksURLProtocol.setHandler { request in
            capturedMethod = request.httpMethod
            capturedAuth = request.value(forHTTPHeaderField: "Authorization")
            capturedContentType = request.value(forHTTPHeaderField: "Content-Type")
            capturedBody = Self.readBody(from: request)

            let url = try XCTUnwrap(request.url)
            let json = """
            {
              "id": "task-99",
              "title": "Reopened task",
              "status": "needsAction",
              "updated": "2026-12-16T18:00:00.000Z"
            }
            """
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(json.utf8))
        }

        let client = GoogleTasksClient(urlSession: makeMockSession()) {
            "patch-token"
        }

        let updated = try await client.patchTaskCompletion(
            listId: "list-1",
            taskId: "task-99",
            isCompleted: false,
            completedAt: nil
        )

        XCTAssertEqual(capturedMethod, "PATCH")
        XCTAssertEqual(capturedAuth, "Bearer patch-token")
        XCTAssertEqual(capturedContentType, "application/json")
        let bodyString = try XCTUnwrap(capturedBody.flatMap { String(data: $0, encoding: .utf8) })
        XCTAssertTrue(bodyString.contains("\"completed\":null"))
        XCTAssertTrue(bodyString.contains("\"status\":\"needsAction\""))
        XCTAssertEqual(updated.id, "task-99")
        XCTAssertEqual(updated.status, "needsAction")
        XCTAssertNil(updated.completed)
    }

    func testFetchTasksHandlesMissingItemsFieldAsEmptyArray() async throws {
        MockGoogleTasksURLProtocol.setHandler { request in
            let url = try XCTUnwrap(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data("{\"kind\":\"tasks#tasks\"}".utf8))
        }

        let client = GoogleTasksClient(urlSession: makeMockSession()) { "tok" }
        let tasks = try await client.fetchTasks(inList: "@default")
        XCTAssertEqual(tasks, [])
    }

    func testClientPropagatesInvalidURLHTTPErrorDecodingErrorAndNetworkError() async {
        let client = GoogleTasksClient(urlSession: makeMockSession()) { "tok" }

        do {
            _ = try await client.fetchTasks(inList: "")
            XCTFail("Expected invalidURL")
        } catch let error as GoogleTasksError {
            XCTAssertEqual(error, .invalidURL)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        MockGoogleTasksURLProtocol.setHandler { request in
            let url = try XCTUnwrap(request.url)
            let body = Data("""
            {"error":{"code":403,"message":"Disabled","details":[{"reason":"SERVICE_DISABLED"}]}}
            """.utf8)
            let response = HTTPURLResponse(url: url, statusCode: 403, httpVersion: nil, headerFields: nil)!
            return (response, body)
        }
        do {
            _ = try await client.fetchTaskLists()
            XCTFail("Expected apiNotEnabled")
        } catch let error as GoogleTasksError {
            XCTAssertEqual(error, .apiNotEnabled("Disabled"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        MockGoogleTasksURLProtocol.setHandler { request in
            let url = try XCTUnwrap(request.url)
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data("not-json".utf8))
        }
        do {
            _ = try await client.fetchTaskLists()
            XCTFail("Expected decodingFailed")
        } catch let error as GoogleTasksError {
            guard case .decodingFailed = error else {
                return XCTFail("Expected decodingFailed, got \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        MockGoogleTasksURLProtocol.setHandler { _ in
            throw URLError(.notConnectedToInternet)
        }
        do {
            _ = try await client.fetchTaskLists()
            XCTFail("Expected networkError")
        } catch let error as GoogleTasksError {
            guard case .networkError = error else {
                return XCTFail("Expected networkError, got \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testDecodeOmittedOrNullTitleAndStatusOnTasksAndTaskLists() async throws {
        MockGoogleTasksURLProtocol.setHandler { request in
            let url = try XCTUnwrap(request.url)
            let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))

            let json: String
            if components.path == "/tasks/v1/users/@me/lists" {
                json = """
                {
                  "items": [
                    {"id": "list-untitled"},
                    {"id": "list-null-title", "title": null},
                    {"id": "list-ok", "title": "Work"}
                  ]
                }
                """
            } else if components.path == "/tasks/v1/lists/list-1/tasks" {
                json = """
                {
                  "items": [
                    {"id": "t-deleted", "deleted": true},
                    {"id": "t-untitled", "status": "needsAction"},
                    {"id": "t-nulls", "title": null, "status": null},
                    {"id": "t-normal", "title": "Pay rent", "status": "completed"}
                  ]
                }
                """
            } else {
                XCTFail("Unexpected path: \(components.path)")
                json = "{}"
            }

            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(json.utf8))
        }

        let client = GoogleTasksClient(urlSession: makeMockSession()) { "tok" }

        let lists = try await client.fetchTaskLists()
        XCTAssertEqual(lists, [
            GoogleTaskList(id: "list-untitled", title: ""),
            GoogleTaskList(id: "list-null-title", title: ""),
            GoogleTaskList(id: "list-ok", title: "Work")
        ])

        let tasks = try await client.fetchTasks(inList: "list-1")
        XCTAssertEqual(tasks, [
            GoogleTask(id: "t-deleted", title: "", status: "needsAction", deleted: true),
            GoogleTask(id: "t-untitled", title: "", status: "needsAction"),
            GoogleTask(id: "t-nulls", title: "", status: "needsAction"),
            GoogleTask(id: "t-normal", title: "Pay rent", status: "completed")
        ])
    }

    func testURLErrorCancelledPropagatesAsCancellationError() async {
        MockGoogleTasksURLProtocol.setHandler { _ in
            throw URLError(.cancelled)
        }

        let client = GoogleTasksClient(urlSession: makeMockSession()) { "tok" }

        do {
            _ = try await client.fetchTaskLists()
            XCTFail("Expected CancellationError from fetchTaskLists")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        do {
            _ = try await client.fetchTasks(inList: "list-1")
            XCTFail("Expected CancellationError from fetchTasks")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        do {
            _ = try await client.patchTaskCompletion(
                listId: "list-1",
                taskId: "task-1",
                isCompleted: true,
                completedAt: nil
            )
            XCTFail("Expected CancellationError from patchTaskCompletion")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockGoogleTasksURLProtocol.self]
        return URLSession(configuration: config)
    }

    private static func readBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        var buffer = [UInt8](repeating: 0, count: bufferSize)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: bufferSize)
            if count > 0 {
                data.append(buffer, count: count)
            } else {
                break
            }
        }
        return data
    }
}

private final class MockGoogleTasksURLProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    static func setHandler(_ newHandler: @escaping (URLRequest) throws -> (HTTPURLResponse, Data)) {
        lock.lock()
        handler = newHandler
        lock.unlock()
    }

    static func reset() {
        lock.lock()
        handler = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        Self.lock.lock()
        let currentHandler = Self.handler
        Self.lock.unlock()

        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }

        do {
            let (response, data) = try currentHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
