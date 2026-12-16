import Foundation

struct GoogleTaskList: Codable, Equatable, Sendable {
    let id: String
    let title: String
    let updated: String?

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case updated
    }

    init(id: String, title: String, updated: String? = nil) {
        self.id = id
        self.title = title
        self.updated = updated
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        updated = try container.decodeIfPresent(String.self, forKey: .updated)
    }
}

struct GoogleTask: Codable, Equatable, Sendable {
    let id: String
    let title: String
    let notes: String?
    let status: String
    let due: String?
    let completed: String?
    let updated: String?
    let parent: String?
    let deleted: Bool?
    let hidden: Bool?

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case notes
        case status
        case due
        case completed
        case updated
        case parent
        case deleted
        case hidden
    }

    init(
        id: String,
        title: String,
        notes: String? = nil,
        status: String,
        due: String? = nil,
        completed: String? = nil,
        updated: String? = nil,
        parent: String? = nil,
        deleted: Bool? = nil,
        hidden: Bool? = nil
    ) {
        self.id = id
        self.title = title
        self.notes = notes
        self.status = status
        self.due = due
        self.completed = completed
        self.updated = updated
        self.parent = parent
        self.deleted = deleted
        self.hidden = hidden
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        notes = try container.decodeIfPresent(String.self, forKey: .notes)
        status = try container.decodeIfPresent(String.self, forKey: .status) ?? "needsAction"
        due = try container.decodeIfPresent(String.self, forKey: .due)
        completed = try container.decodeIfPresent(String.self, forKey: .completed)
        updated = try container.decodeIfPresent(String.self, forKey: .updated)
        parent = try container.decodeIfPresent(String.self, forKey: .parent)
        deleted = try container.decodeIfPresent(Bool.self, forKey: .deleted)
        hidden = try container.decodeIfPresent(Bool.self, forKey: .hidden)
    }
}

enum GoogleTasksError: LocalizedError, Equatable, Sendable {
    case unauthorized(String)
    case insufficientScope(String)
    case apiNotEnabled(String)
    case rateLimited(String)
    case httpError(Int, String)
    case invalidURL
    case decodingFailed(String)
    case networkError(String)

    var errorDescription: String? {
        switch self {
        case .unauthorized(let message):
            return "Google Tasks authentication failed: \(message)"
        case .insufficientScope(let message):
            return "Google Tasks permission scope is missing: \(message)"
        case .apiNotEnabled(let message):
            return "Google Tasks API is not enabled for this Google Cloud project: \(message)"
        case .rateLimited(let message):
            return "Google Tasks API rate limit exceeded: \(message)"
        case .httpError(let statusCode, let message):
            return "Google Tasks API returned HTTP \(statusCode): \(message)"
        case .invalidURL:
            return "Could not construct Google Tasks API request URL."
        case .decodingFailed(let message):
            return "Failed to decode Google Tasks API response: \(message)"
        case .networkError(let message):
            return "Google Tasks network request failed: \(message)"
        }
    }
}

protocol GoogleTasksAPI: Sendable {
    func fetchTaskLists() async throws -> [GoogleTaskList]
    func fetchTasks(inList listId: String) async throws -> [GoogleTask]
    func patchTaskCompletion(listId: String, taskId: String, isCompleted: Bool, completedAt: Date?) async throws -> GoogleTask
}

final class GoogleTasksClient: GoogleTasksAPI, @unchecked Sendable {
    private struct TaskListsResponse: Decodable {
        let items: [GoogleTaskList]?
        let nextPageToken: String?
    }

    private struct TasksResponse: Decodable {
        let items: [GoogleTask]?
        let nextPageToken: String?
    }

    private struct CompletionPatchPayload: Encodable {
        let status: String
        let completed: String?
        let includeNullCompleted: Bool

        enum CodingKeys: String, CodingKey {
            case status
            case completed
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(status, forKey: .status)
            if includeNullCompleted {
                try container.encodeNil(forKey: .completed)
            } else if let completed {
                try container.encode(completed, forKey: .completed)
            }
        }
    }

    private struct GoogleAPIErrorEnvelope: Decodable {
        struct ErrorBody: Decodable {
            struct LegacyErrorItem: Decodable {
                let reason: String?
            }

            struct ErrorDetail: Decodable {
                let reason: String?
            }

            let code: Int?
            let message: String?
            let status: String?
            let errors: [LegacyErrorItem]?
            let details: [ErrorDetail]?
        }

        let error: ErrorBody?
    }

    private static let baseScheme = "https"
    private static let baseHost = "tasks.googleapis.com"
    private static let defaultMaxResults = "100"

    private let urlSession: URLSession
    private let accessTokenProvider: @Sendable () async throws -> String

    init(
        urlSession: URLSession = GoogleTasksClient.makeDefaultURLSession(),
        accessTokenProvider: @escaping @Sendable () async throws -> String
    ) {
        self.urlSession = urlSession
        self.accessTokenProvider = accessTokenProvider
    }

    static func makeDefaultURLSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        config.urlCache = nil
        return URLSession(configuration: config)
    }

    // MARK: - API Methods

    func fetchTaskLists() async throws -> [GoogleTaskList] {
        try await fetchPaginated(
            buildURL: { Self.tasksListURL(pageToken: $0) },
            extractPage: { (response: TaskListsResponse) in
                (response.items ?? [], response.nextPageToken)
            }
        )
    }

    func fetchTasks(inList listId: String) async throws -> [GoogleTask] {
        try await fetchPaginated(
            buildURL: { Self.tasksURL(listId: listId, pageToken: $0) },
            extractPage: { (response: TasksResponse) in
                (response.items ?? [], response.nextPageToken)
            }
        )
    }

    func patchTaskCompletion(
        listId: String,
        taskId: String,
        isCompleted: Bool,
        completedAt: Date?
    ) async throws -> GoogleTask {
        guard let url = Self.taskItemURL(listId: listId, taskId: taskId) else {
            throw GoogleTasksError.invalidURL
        }
        let body = try Self.encodeCompletionPatchBody(isCompleted: isCompleted, completedAt: completedAt)
        return try await performRequest(url: url, method: "PATCH", body: body, decodeAs: GoogleTask.self)
    }

    // MARK: - Static Helpers

    static func parseDueDateYMD(_ rfc3339: String?) -> String? {
        guard let raw = rfc3339?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }

        let date: Date?
        let fractionalFormatter = ISO8601DateFormatter()
        fractionalFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let parsed = fractionalFormatter.date(from: raw) {
            date = parsed
        } else {
            let standardFormatter = ISO8601DateFormatter()
            standardFormatter.formatOptions = [.withInternetDateTime]
            date = standardFormatter.date(from: raw)
        }

        guard let parsedDate = date else {
            return nil
        }

        var calendar = Calendar(identifier: .gregorian)
        guard let utc = TimeZone(secondsFromGMT: 0) else {
            return nil
        }
        calendar.timeZone = utc

        let components = calendar.dateComponents([.year, .month, .day], from: parsedDate)
        guard let year = components.year, let month = components.month, let day = components.day else {
            return nil
        }
        return String(format: "%04d-%02d-%02d", year, month, day)
    }

    static func encodeCompletionPatchBody(isCompleted: Bool, completedAt: Date?) throws -> Data {
        let payload: CompletionPatchPayload
        if isCompleted {
            let timestamp: String?
            if let completedAt {
                let formatter = ISO8601DateFormatter()
                formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                formatter.timeZone = TimeZone(secondsFromGMT: 0)
                timestamp = formatter.string(from: completedAt)
            } else {
                timestamp = nil
            }
            payload = CompletionPatchPayload(
                status: "completed",
                completed: timestamp,
                includeNullCompleted: false
            )
        } else {
            payload = CompletionPatchPayload(
                status: "needsAction",
                completed: nil,
                includeNullCompleted: true
            )
        }

        let encoder = JSONEncoder()
        return try encoder.encode(payload)
    }

    static func tasksListURL(pageToken: String?) -> URL? {
        var components = baseURLComponents()
        components.path = "/tasks/v1/users/@me/lists"
        var queryItems = [
            URLQueryItem(name: "maxResults", value: defaultMaxResults)
        ]
        if let pageToken, !pageToken.isEmpty {
            queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
        }
        components.queryItems = queryItems
        return components.url
    }

    static func tasksURL(listId: String, pageToken: String?) -> URL? {
        guard !listId.isEmpty, let encodedListId = percentEncodePathSegment(listId) else {
            return nil
        }
        var components = baseURLComponents()
        components.percentEncodedPath = "/tasks/v1/lists/\(encodedListId)/tasks"
        var queryItems = [
            URLQueryItem(name: "showCompleted", value: "true"),
            URLQueryItem(name: "showHidden", value: "true"),
            URLQueryItem(name: "showDeleted", value: "true"),
            URLQueryItem(name: "maxResults", value: defaultMaxResults)
        ]
        if let pageToken, !pageToken.isEmpty {
            queryItems.append(URLQueryItem(name: "pageToken", value: pageToken))
        }
        components.queryItems = queryItems
        return components.url
    }

    static func taskItemURL(listId: String, taskId: String) -> URL? {
        guard !listId.isEmpty,
              !taskId.isEmpty,
              let encodedListId = percentEncodePathSegment(listId),
              let encodedTaskId = percentEncodePathSegment(taskId)
        else {
            return nil
        }
        var components = baseURLComponents()
        components.percentEncodedPath = "/tasks/v1/lists/\(encodedListId)/tasks/\(encodedTaskId)"
        return components.url
    }

    static func classifyHTTPError(statusCode: Int, data: Data) -> GoogleTasksError {
        let envelope = try? JSONDecoder().decode(GoogleAPIErrorEnvelope.self, from: data)
        let rawBody = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let message: String
        if let apiMessage = envelope?.error?.message?.trimmingCharacters(in: .whitespacesAndNewlines),
           !apiMessage.isEmpty {
            message = apiMessage
        } else if !rawBody.isEmpty {
            message = String(rawBody.prefix(500))
        } else {
            message = "HTTP \(statusCode)"
        }

        var reasons = Set<String>()
        if let errors = envelope?.error?.errors {
            for item in errors {
                if let reason = item.reason {
                    reasons.insert(reason)
                }
            }
        }
        if let details = envelope?.error?.details {
            for detail in details {
                if let reason = detail.reason {
                    reasons.insert(reason)
                }
            }
        }

        switch statusCode {
        case 401:
            return .unauthorized(message)
        case 429:
            return .rateLimited(message)
        case 403:
            if reasons.contains("SERVICE_DISABLED")
                || reasons.contains("accessNotConfigured")
                || rawBody.contains("SERVICE_DISABLED")
                || rawBody.contains("accessNotConfigured")
            {
                return .apiNotEnabled(message)
            }
            if reasons.contains("ACCESS_TOKEN_SCOPE_INSUFFICIENT")
                || reasons.contains("insufficientPermissions")
                || rawBody.contains("ACCESS_TOKEN_SCOPE_INSUFFICIENT")
                || rawBody.contains("insufficientPermissions")
            {
                return .insufficientScope(message)
            }
            return .httpError(statusCode, message)
        default:
            return .httpError(statusCode, message)
        }
    }

    // MARK: - Private Helpers

    private static func baseURLComponents() -> URLComponents {
        var components = URLComponents()
        components.scheme = baseScheme
        components.host = baseHost
        return components
    }

    private static func percentEncodePathSegment(_ segment: String) -> String? {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/;?")
        return segment.addingPercentEncoding(withAllowedCharacters: allowed)
    }

    private func fetchPaginated<Response: Decodable, Item>(
        buildURL: (String?) -> URL?,
        extractPage: (Response) -> ([Item], String?)
    ) async throws -> [Item] {
        var collected: [Item] = []
        var pageToken: String? = nil
        var seenTokens = Set<String>()

        while true {
            guard let url = buildURL(pageToken) else {
                throw GoogleTasksError.invalidURL
            }
            let response = try await performRequest(url: url, method: "GET", body: nil, decodeAs: Response.self)
            let (items, nextToken) = extractPage(response)
            collected.append(contentsOf: items)

            guard let nextToken, !nextToken.isEmpty, seenTokens.insert(nextToken).inserted else {
                break
            }
            pageToken = nextToken
        }

        return collected
    }

    private func performRequest<T: Decodable>(
        url: URL,
        method: String,
        body: Data?,
        decodeAs type: T.Type
    ) async throws -> T {
        let accessToken = try await accessTokenProvider()

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 30
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await urlSession.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let urlError as URLError where urlError.code == .cancelled {
            throw CancellationError()
        } catch {
            throw GoogleTasksError.networkError(error.localizedDescription)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw GoogleTasksError.networkError("Received non-HTTP response from Google Tasks API.")
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            throw Self.classifyHTTPError(statusCode: httpResponse.statusCode, data: data)
        }

        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw GoogleTasksError.decodingFailed(error.localizedDescription)
        }
    }
}
