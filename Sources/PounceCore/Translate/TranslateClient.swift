import Foundation

/// 调 OpenAI 兼容接口：流式翻译、测试连接。
public struct TranslateClient: Sendable {
    let session: URLSession
    let timeout: TimeInterval

    public init(session: URLSession = .shared, timeout: TimeInterval = TranslateAPI.timeout) {
        self.session = session
        self.timeout = timeout
    }

    /// 流式翻译：一段一段吐出增量文字
    public func translate(text: String, source: TranslateLanguage, target: TranslateLanguage,
                          settings: TranslateSettings, apiKey: String?) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { cont in
            let task = Task {
                do {
                    let req = try TranslateAPI.translationRequest(settings: settings, apiKey: apiKey, text: text,
                                                                  source: source, target: target, stream: true, timeout: timeout)
                    let (bytes, resp) = try await session.bytes(for: req)
                    try await Self.validate(resp, bytes)
                    var got = false
                    for try await line in bytes.lines {
                        switch try TranslateAPI.parseStreamLine(line) {
                        case .delta(let s): got = true; cont.yield(s)
                        case .done: cont.finish(throwing: got ? nil : TranslateError.emptyResult); return
                        case .ignored: continue
                        }
                    }
                    cont.finish(throwing: got ? nil : TranslateError.emptyResult)
                } catch {
                    cont.finish(throwing: Self.map(error))
                }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    /// 测试连接。成功返回耗时（秒）。
    public func testConnection(settings: TranslateSettings, apiKey: String?) async throws -> TimeInterval {
        let start = Date()
        do {
            let req = try TranslateAPI.connectionTestRequest(settings: settings, apiKey: apiKey, timeout: timeout)
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse else { throw TranslateError.invalidResponse }
            guard (200..<300).contains(http.statusCode) else {
                throw TranslateError.http(status: http.statusCode, message: TranslateAPI.errorMessage(from: data))
            }
            _ = try TranslateAPI.parseCompletion(data)
            return Date().timeIntervalSince(start)
        } catch {
            throw Self.map(error)
        }
    }

    static func validate(_ resp: URLResponse, _ bytes: URLSession.AsyncBytes) async throws {
        guard let http = resp as? HTTPURLResponse else { throw TranslateError.invalidResponse }
        guard (200..<300).contains(http.statusCode) else {
            var body = Data()
            for try await b in bytes {
                body.append(b)
                if body.count >= 4096 { break }
            }
            throw TranslateError.http(status: http.statusCode, message: TranslateAPI.errorMessage(from: body))
        }
    }

    static func map(_ error: Error) -> Error {
        if error is TranslateError || error is CancellationError { return error }
        if let u = error as? URLError {
            if u.code == .cancelled { return CancellationError() }
            if u.code == .timedOut { return TranslateError.timeout }
            return TranslateError.network(u.localizedDescription)
        }
        return TranslateError.network(error.localizedDescription)
    }
}
