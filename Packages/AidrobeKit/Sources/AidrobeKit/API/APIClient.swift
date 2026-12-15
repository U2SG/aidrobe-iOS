import Foundation

/// Sends a request and returns the raw response. URLSession in the app, a stub in tests.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// Opens a long-lived HTTP byte stream (SSE or length-prefixed Protobuf).
public protocol HTTPStreamingTransport: Sendable {
    func stream(_ request: URLRequest) async throws -> (AsyncThrowingStream<Data, any Error>, HTTPURLResponse)
}

public struct URLSessionTransport: HTTPTransport {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }
}

/// Delivers raw network `Data` chunks as soon as `URLSession` receives them (no buffering delay),
/// and cancels the underlying `URLSessionDataTask` immediately when the stream terminates.
public final class URLSessionStreamingTransport: HTTPStreamingTransport, @unchecked Sendable {
    private let configuration: URLSessionConfiguration

    public init(configuration: URLSessionConfiguration = .default) {
        self.configuration = configuration
    }

    public func stream(_ request: URLRequest) async throws -> (AsyncThrowingStream<Data, any Error>, HTTPURLResponse) {
        let bridge = StreamTaskBridge(configuration: configuration)
        return try await bridge.start(request: request)
    }
}

private final class StreamTaskBridge: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let configuration: URLSessionConfiguration
    private var session: URLSession?
    private var task: URLSessionDataTask?
    private var responseContinuation: CheckedContinuation<(AsyncThrowingStream<Data, any Error>, HTTPURLResponse), any Error>?
    private var streamContinuation: AsyncThrowingStream<Data, any Error>.Continuation?
    private var bufferedChunks: [Data] = []
    private var finishedBeforeStreamAttached: (ended: Bool, error: (any Error)?) = (false, nil)
    private var hasResponded = false

    init(configuration: URLSessionConfiguration) {
        self.configuration = configuration
    }

    func start(request: URLRequest) async throws -> (AsyncThrowingStream<Data, any Error>, HTTPURLResponse) {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    responseContinuation = continuation
                    let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
                    self.session = session
                    let task = session.dataTask(with: request)
                    self.task = task
                    task.resume()
                }
            }
        } onCancel: {
            cancelUnderlyingTask()
        }
    }

    private func cancelUnderlyingTask() {
        let (taskToCancel, sessionToInvalidate, pendingResponse) = lock.withLock {
            let t = task
            let s = session
            let r = responseContinuation
            responseContinuation = nil
            streamContinuation = nil
            task = nil
            session = nil
            return (t, s, r)
        }
        taskToCancel?.cancel()
        sessionToInvalidate?.invalidateAndCancel()
        pendingResponse?.resume(throwing: CancellationError())
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            let pending = lock.withLock { () -> CheckedContinuation<(AsyncThrowingStream<Data, any Error>, HTTPURLResponse), any Error>? in
                let r = responseContinuation
                responseContinuation = nil
                return r
            }
            pending?.resume(throwing: URLError(.badServerResponse))
            session.invalidateAndCancel()
            return
        }

        let stream = AsyncThrowingStream<Data, any Error> { continuation in
            continuation.onTermination = { [weak self] _ in
                self?.cancelUnderlyingTask()
            }
            let replay: ([Data], (ended: Bool, error: (any Error)?)) = lock.withLock {
                streamContinuation = continuation
                let chunks = bufferedChunks
                bufferedChunks.removeAll()
                let done = finishedBeforeStreamAttached
                return (chunks, done)
            }
            for chunk in replay.0 {
                continuation.yield(chunk)
            }
            if replay.1.ended {
                continuation.finish(throwing: replay.1.error)
            }
        }

        let pending = lock.withLock { () -> CheckedContinuation<(AsyncThrowingStream<Data, any Error>, HTTPURLResponse), any Error>? in
            hasResponded = true
            let r = responseContinuation
            responseContinuation = nil
            return r
        }
        completionHandler(.allow)
        pending?.resume(returning: (stream, http))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        let cont: AsyncThrowingStream<Data, any Error>.Continuation? = lock.withLock {
            if let cont = streamContinuation {
                return cont
            }
            bufferedChunks.append(data)
            return nil
        }
        cont?.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        let mappedError: (any Error)?
        if let urlError = error as? URLError, urlError.code == .cancelled {
            mappedError = CancellationError()
        } else {
            mappedError = error
        }

        let (pendingResponse, cont) = lock.withLock { () -> (
            CheckedContinuation<(AsyncThrowingStream<Data, any Error>, HTTPURLResponse), any Error>?,
            AsyncThrowingStream<Data, any Error>.Continuation?
        ) in
            let r = responseContinuation
            let c = streamContinuation
            responseContinuation = nil
            streamContinuation = nil
            if !hasResponded {
                finishedBeforeStreamAttached = (true, mappedError)
            } else if c == nil {
                finishedBeforeStreamAttached = (true, mappedError)
            }
            self.task = nil
            self.session = nil
            return (r, c)
        }
        if let pendingResponse {
            pendingResponse.resume(throwing: mappedError ?? URLError(.unknown))
        } else if let cont {
            cont.finish(throwing: mappedError)
        }
        session.finishTasksAndInvalidate()
    }
}

/// Session-level outcomes the UI must react to (both return the user to Welcome).
public enum SessionEvent: Sendable, Equatable {
    case expired
    case deactivated
}

/// The single entry point to the Aidrobe backend.
///
/// - Unwraps the `{code, message, data}` envelope; passes plain bodies through.
/// - Sends `Authorization: Bearer` when signed in; otherwise, outside production,
///   `X-User-Id` with the dev user id.
/// - On 401 (non-auth endpoints, token sessions only) runs one shared refresh and
///   replays the request once.
public actor APIClient {
    private struct RefreshFlight {
        let id = UUID()
        let session: TokenStore.Snapshot
        let task: Task<TokenPair, any Error>
    }

    private let environment: AppEnvironment
    private let tokens: TokenStore
    private let transport: any HTTPTransport
    private let onSessionEvent: @Sendable (SessionEvent) -> Void
    private var refreshTask: RefreshFlight?

    /// `X-Correlation-Id` for the active V3 decision flow, if any.
    public var correlationID: String?

    public init(
        environment: AppEnvironment,
        tokens: TokenStore,
        transport: any HTTPTransport = URLSessionTransport(),
        onSessionEvent: @escaping @Sendable (SessionEvent) -> Void = { _ in }
    ) {
        self.environment = environment
        self.tokens = tokens
        self.transport = transport
        self.onSessionEvent = onSessionEvent
    }

    public func setCorrelationID(_ id: String?) {
        correlationID = id
    }

    public nonisolated var apiBaseURL: URL { environment.apiBaseURL }
    public nonisolated var appEnvironment: AppEnvironment { environment }

    /// Sends a pre-built request with Bearer / dev auth and single-flight 401 refresh,
    /// returning the raw `(Data, HTTPURLResponse)` without unwrapping legacy envelopes.
    public func sendRaw(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let session = tokens.snapshot
        let authorized = authorize(request, accessToken: session.tokens?.accessToken)
        let (data, response) = try await executeRaw(authorized)
        try requireSession(session)

        if response.statusCode == 401 {
            let refreshed = try await handleUnauthorized(data: data, session: session, isAuthEndpoint: false)
            guard let accessToken = refreshed.tokens?.accessToken else { throw CancellationError() }
            let retryRequest = authorize(request, accessToken: accessToken)
            let (retryData, retryResponse) = try await executeRaw(retryRequest)
            try requireSession(refreshed)
            if retryResponse.statusCode == 401 {
                try expireSession(.expired, ifCurrent: refreshed)
                throw APIError.unauthorized(deactivated: false)
            }
            return (retryData, retryResponse)
        }
        return (data, response)
    }

    /// Opens an authorized streaming HTTP request with single-flight 401 refresh.
    public func openStream(
        _ request: URLRequest,
        via streamingTransport: any HTTPStreamingTransport
    ) async throws -> (AsyncThrowingStream<Data, any Error>, HTTPURLResponse) {
        let session = tokens.snapshot
        let authorized = authorize(request, accessToken: session.tokens?.accessToken)
        let (stream, response) = try await executeStream(authorized, via: streamingTransport)
        try requireSession(session)

        if response.statusCode == 401 {
            let errorData = try await collectStreamBody(stream)
            let refreshed = try await handleUnauthorized(data: errorData, session: session, isAuthEndpoint: false)
            guard let accessToken = refreshed.tokens?.accessToken else { throw CancellationError() }
            let retryRequest = authorize(request, accessToken: accessToken)
            let (retryStream, retryResponse) = try await executeStream(retryRequest, via: streamingTransport)
            try requireSession(refreshed)
            if retryResponse.statusCode == 401 {
                try expireSession(.expired, ifCurrent: refreshed)
                throw APIError.unauthorized(deactivated: false)
            }
            return (retryStream, retryResponse)
        }
        return (stream, response)
    }

    private func authorize(_ base: URLRequest, accessToken: String?) -> URLRequest {
        var request = base
        request.setValue(nil, forHTTPHeaderField: "Authorization")
        request.setValue(nil, forHTTPHeaderField: "X-User-Id")
        if let accessToken {
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        } else if environment.allowsDevLogin, let devUserID = environment.devUserID {
            request.setValue(devUserID, forHTTPHeaderField: "X-User-Id")
        }
        if let correlationID, request.value(forHTTPHeaderField: "X-Correlation-Id") == nil {
            request.setValue(correlationID, forHTTPHeaderField: "X-Correlation-Id")
        }
        return request
    }

    private func executeRaw(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            return try await transport.send(request)
        } catch let error as URLError {
            throw APIError.network(error.code)
        }
    }

    private func executeStream(
        _ request: URLRequest,
        via streamingTransport: any HTTPStreamingTransport
    ) async throws -> (AsyncThrowingStream<Data, any Error>, HTTPURLResponse) {
        do {
            return try await streamingTransport.stream(request)
        } catch let error as URLError {
            throw APIError.network(error.code)
        }
    }

    private func collectStreamBody(_ stream: AsyncThrowingStream<Data, any Error>) async throws -> Data {
        var data = Data()
        for try await chunk in stream {
            data.append(chunk)
            if data.count > 64 * 1024 { break }
        }
        return data
    }

    private func handleUnauthorized(
        data: Data,
        session: TokenStore.Snapshot,
        isAuthEndpoint: Bool
    ) async throws -> TokenStore.Snapshot {
        let message = Self.errorFields(in: data).message ?? ""
        if message.localizedCaseInsensitiveContains("deactivated") {
            try expireSession(.deactivated, ifCurrent: session)
            throw APIError.unauthorized(deactivated: true)
        }
        guard !isAuthEndpoint, session.tokens != nil else {
            if session.tokens != nil { try expireSession(.expired, ifCurrent: session) }
            throw APIError.unauthorized(deactivated: false)
        }
        let refreshed: TokenStore.Snapshot
        do {
            refreshed = try await refreshTokens(from: session)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try requireSession(session)
            try expireSession(.expired, ifCurrent: session)
            throw APIError.unauthorized(deactivated: false)
        }
        try requireSession(refreshed)
        return refreshed
    }

    public func send<Response>(_ endpoint: Endpoint<Response>) async throws -> Response {
        let session = tokens.snapshot
        let (data, response) = try await perform(endpoint, accessToken: session.tokens?.accessToken)
        try requireSession(session)

        if response.statusCode == 401 {
            let message = Self.errorFields(in: data).message ?? ""
            if message.localizedCaseInsensitiveContains("deactivated") {
                try expireSession(.deactivated, ifCurrent: session)
                throw APIError.unauthorized(deactivated: true)
            }
            guard !endpoint.isAuthEndpoint, session.tokens != nil else {
                if session.tokens != nil { try expireSession(.expired, ifCurrent: session) }
                throw APIError.unauthorized(deactivated: false)
            }
            let refreshed: TokenStore.Snapshot
            do {
                refreshed = try await refreshTokens(from: session)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try requireSession(session)
                try expireSession(.expired, ifCurrent: session)
                throw APIError.unauthorized(deactivated: false)
            }
            try requireSession(refreshed)
            guard let accessToken = refreshed.tokens?.accessToken else { throw CancellationError() }
            let (retryData, retryResponse) = try await perform(endpoint, accessToken: accessToken)
            try requireSession(refreshed)
            if retryResponse.statusCode == 401 {
                try expireSession(.expired, ifCurrent: refreshed)
                throw APIError.unauthorized(deactivated: false)
            }
            return try Self.decode(Response.self, data: retryData, response: retryResponse)
        }
        return try Self.decode(Response.self, data: data, response: response)
    }

    // MARK: - Request

    private func perform<Response>(
        _ endpoint: Endpoint<Response>,
        accessToken: String?
    ) async throws -> (Data, HTTPURLResponse) {
        var components = URLComponents(
            url: environment.apiBaseURL.appending(path: endpoint.path),
            resolvingAgainstBaseURL: false
        )
        if !endpoint.query.isEmpty {
            components?.queryItems = endpoint.query
            // FastAPI's query decoder treats an unescaped plus as a space.
            if let query = components?.percentEncodedQuery {
                components?.percentEncodedQuery = query.replacingOccurrences(of: "+", with: "%2B")
            }
        }
        guard let url = components?.url else { throw APIError.decoding("invalid URL for \(endpoint.path)") }

        var request = URLRequest(url: url, timeoutInterval: endpoint.timeout)
        request.httpMethod = endpoint.method.rawValue
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body = endpoint.body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let accessToken {
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        } else if environment.allowsDevLogin, let devUserID = environment.devUserID {
            request.setValue(devUserID, forHTTPHeaderField: "X-User-Id")
        }
        if let correlationID {
            request.setValue(correlationID, forHTTPHeaderField: "X-Correlation-Id")
        }
        for (name, value) in endpoint.headers {
            request.setValue(value, forHTTPHeaderField: name)
        }

        do {
            return try await transport.send(request)
        } catch let error as URLError {
            throw APIError.network(error.code)
        }
    }

    // MARK: - Refresh

    private func refreshTokens(from session: TokenStore.Snapshot) async throws -> TokenStore.Snapshot {
        try requireSession(session)
        let current = tokens.snapshot
        guard current.generation == session.generation else { throw CancellationError() }
        // Another request may already have refreshed this account while its
        // old 401 was in flight. Reuse those tokens without rotating again.
        if current.tokens != session.tokens { return current }

        let flight: RefreshFlight
        if let refreshTask, refreshTask.session == session {
            flight = refreshTask
        } else {
            guard let refreshToken = session.tokens?.refreshToken else { throw APIError.unauthorized(deactivated: false) }
            let task = Task<TokenPair, any Error> {
                let endpoint = try Endpoint<AuthTokens>(.post, "/v1/auth/refresh", json: Wire.RefreshTokenRequest(refreshToken: refreshToken))
                let (data, response) = try await perform(endpoint, accessToken: nil)
                let tokens = try Self.decode(AuthTokens.self, data: data, response: response)
                return TokenPair(accessToken: tokens.accessToken, refreshToken: tokens.refreshToken)
            }
            flight = RefreshFlight(session: session, task: task)
            refreshTask = flight
        }
        defer { if refreshTask?.id == flight.id { refreshTask = nil } }
        let pair = try await flight.task.value
        // The refresh outlives any individual waiter. Persist its rotated
        // credentials even if that caller was cancelled while waiting.
        // Account changes still invalidate the old generation.
        guard tokens.generation == session.generation else { throw CancellationError() }
        if let updated = tokens.rotate(pair, ifCurrent: session) { return updated }
        // A waiter on this same refresh may have stored the pair already.
        let updated = tokens.snapshot
        guard updated.generation == session.generation else { throw CancellationError() }
        return updated
    }

    private func requireSession(_ expected: TokenStore.Snapshot) throws {
        guard !Task.isCancelled, tokens.generation == expected.generation else { throw CancellationError() }
    }

    private func expireSession(_ event: SessionEvent, ifCurrent expected: TokenStore.Snapshot) throws {
        guard tokens.clear(ifCurrent: expected) else { throw CancellationError() }
        onSessionEvent(event)
    }

    // MARK: - Decoding

    static func decode<Response: Decodable>(
        _ type: Response.Type,
        data: Data,
        response: HTTPURLResponse
    ) throws -> Response {
        guard (200..<300).contains(response.statusCode) else {
            let fields = errorFields(in: data)
            throw APIError.http(
                status: response.statusCode,
                code: fields.code,
                message: fields.message,
                reason: fields.reason
            )
        }

        var payload = data
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let code = object["code"] as? Int, object.keys.contains("data") {
            guard code == 0 || code == 200 else {
                throw APIError.business(code: code, message: object["message"] as? String ?? "")
            }
            let inner = object["data"] ?? NSNull()
            payload = (inner is NSNull)
                ? Data("null".utf8)
                : try JSONSerialization.data(withJSONObject: inner, options: [.fragmentsAllowed])
        }

        if Response.self == EmptyResponse.self, let empty = EmptyResponse() as? Response {
            return empty
        }
        do {
            return try JSONCoding.decoder.decode(Response.self, from: payload)
        } catch {
            throw APIError.decoding(String(describing: error))
        }
    }

    static func errorFields(in data: Data) -> (code: Int?, message: String?, reason: String?) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, nil, nil)
        }
        let message = (object["message"] as? String) ?? (object["detail"] as? String)
        let reason = (object["data"] as? [String: Any])?["reason"] as? String
        return (object["code"] as? Int, message, reason)
    }
}

/// `AuthTokenResponse` from `/v1/auth/*`.
public typealias AuthTokens = Wire.AuthTokenResponse
