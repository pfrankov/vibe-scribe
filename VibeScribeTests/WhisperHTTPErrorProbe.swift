import Combine
import Foundation

// Compile the actual network manager, with lightweight app dependencies and a
// URLProtocol that intercepts a scheme which cannot use the network.
struct AppSettings {
    var resolvedWhisperBaseURL = "vibescribe-http-probe://provider.invalid/v1"
    var resolvedWhisperAPIKey = ""
    var whisperModel = "any-model"
}

enum AppLanguage {
    static func localized(_ key: String) -> String {
        switch key {
        case "server.error.arg1": return "Server error: %@"
        case "streaming.error.arg1": return "Streaming error: %@"
        default: return key
        }
    }
}

enum LogCategory { case transcription, security }
enum Logger {
    static func debug(_ message: String, category: LogCategory) {}
    static func info(_ message: String, category: LogCategory) {}
    static func warning(_ message: String, category: LogCategory) {}
    static func error(_ message: String, category: LogCategory) {}
}

final class FixtureProtocol: URLProtocol {
    struct Reply {
        var status: Int
        var type = "application/json"
        var body: String
        var pauseAfter: String? = nil
        var start: DispatchSemaphore? = nil
        var preview: DispatchSemaphore? = nil
    }

    private static let lock = NSLock()
    private static var pending: [Reply] = []
    private static var urls: [String] = []

    static func setReplies(_ replies: [Reply]) {
        lock.lock()
        defer { lock.unlock() }
        pending = replies
        urls = []
    }

    static func assertRequests(_ count: Int) {
        lock.lock()
        defer { lock.unlock() }
        precondition(pending.isEmpty && urls.count == count)
        precondition(urls.allSatisfy { $0 == "vibescribe-http-probe://provider.invalid/v1/audio/transcriptions" })
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.scheme == "vibescribe-http-probe"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        precondition(!Self.pending.isEmpty, "Unexpected additional audio upload")
        let fixture = Self.pending.removeFirst()
        Self.urls.append(request.url!.absoluteString)
        Self.lock.unlock()

        let response = HTTPURLResponse(url: request.url!, statusCode: fixture.status,
                                       httpVersion: "HTTP/1.1", headerFields: ["Content-Type": fixture.type])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if let start = fixture.start {
            DispatchQueue.global().async {
                precondition(start.wait(timeout: .now() + 10) == .success, "Client never subscribed")
                if let prefix = fixture.pauseAfter, let preview = fixture.preview {
                    self.client?.urlProtocol(self, didLoad: Data(prefix.utf8))
                    precondition(preview.wait(timeout: .now() + 10) == .success, "Client did not publish text before done")
                }
                self.finish(fixture.body)
            }
            return
        }

        finish(fixture.body)
    }

    private func finish(_ body: String) {
        let bytes = Data(body.utf8)
        // Deliberately split a multi-byte code point when present.
        let split = bytes.firstIndex(where: { $0 >= 0xC0 }).map { $0 + 1 } ?? 4
        client?.urlProtocol(self, didLoad: Data(bytes.prefix(split)))
        client?.urlProtocol(self, didLoad: Data(bytes.dropFirst(split)))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@main struct WhisperHTTPErrorProbe {
    static func main() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FixtureProtocol.self]
        let manager = WhisperTranscriptionManager(configuration: config)
        let settings = AppSettings()
        let audioURL = URL(fileURLWithPath: CommandLine.arguments[1])
        try Data("synthetic audio".utf8).write(to: audioURL)

        let failures: [(FixtureProtocol.Reply, String)] = [
                (.init(status: 400, body: #"{"error":true,"reason":"Select a supported language"}"#),
                 "Server error: HTTP 400: Select a supported language"),
                (.init(status: 400, body: #"{"error":"Unknown model"}"#),
                 "Server error: HTTP 400: Unknown model"),
                (.init(status: 401, body: #"{"error":{"message":"Check the API key","code":"invalid_api_key"}}"#),
                 "Server error: HTTP 401: Check the API key"),
                (.init(status: 503, type: "text/html", body: "<html>private proxy response</html>"),
                 "Server error: HTTP 503"),
                (.init(status: 429, body: #"{"error":"oversized detail"}"# + String(repeating: " ", count: 8192)),
                 "Server error: HTTP 429"),
        ]
        for useStreaming in [true, false] {
            for (reply, message) in failures {
                FixtureProtocol.setReplies([reply])
                do {
                    _ = try await manager.transcribeAudio(audioURL: audioURL, settings: settings,
                                                          useStreaming: useStreaming).values.first(where: { _ in true })
                    preconditionFailure("An HTTP rejection must fail instead of returning a transcript")
                } catch {
                    precondition(error.localizedDescription == message, "Unexpected error: \\(error)")
                }
                FixtureProtocol.assertRequests(1)
            }
        }

        let sseFailures: [(String, String)] = [
            ("event: error\r\ndata: {\"error\":\"Выберите другой язык\"}\r\n\r\nevent: end\r\ndata: \r\n\r\n",
             "Выберите другой язык"),
            ("data: {\"text\":\"partial so far\"}\n\ndata: {\"error\":\"Model not ready\",\"text\":\"\"}\n\n",
             "Model not ready"),
        ]
        for (body, reason) in sseFailures {
            FixtureProtocol.setReplies([.init(status: 200, type: "text/event-stream", body: body)])
            do {
                _ = try await manager.transcribeAudio(audioURL: audioURL, settings: settings).values.first(where: { _ in true })
                preconditionFailure("An explicit SSE failure must not return a transcript")
            } catch {
                precondition(error.localizedDescription == "Streaming error: \(reason)")
            }
            FixtureProtocol.assertRequests(1)
        }

        FixtureProtocol.setReplies([.init(status: 200, type: "text/event-stream; charset=utf-8",
                                          body: "data: [DONE]\n\n")])
        let empty = try await manager.transcribeAudio(audioURL: audioURL, settings: settings).values.first(where: { _ in true })
        precondition(empty == "", "An empty SSE reply must not send another upload")
        FixtureProtocol.assertRequests(1)

        FixtureProtocol.setReplies([.init(status: 200, type: "text/event-stream",
                                          body: "data: {\"text\":\"accepted\"}\n\n")])
        let streamed = try await manager.transcribeAudio(audioURL: audioURL, settings: settings).values.first(where: { _ in true })
        precondition(streamed == "accepted")
        FixtureProtocol.assertRequests(1)

        let namedDelta = "event: transcript.text.delta\ndata: {\"delta\":\"Walk\"}\n\n"
        let tail = "event: message\ndata: {\"type\":\"transcript.text.delta\",\"delta\":\"er, hi\",\"text\":\"ignore\"}\n\n"
            + "data: {\"type\":\"transcript.text.segment\",\"text\":\"DO NOT APPEND\"}\n\n"
        let done = "data: {\"type\":\"transcript.text.done\",\"text\":\"Walker, hi!\"}\n\n"
        let emptyDone = "data: {\"type\":\"transcript.text.done\",\"text\":\"\"}\n\n"
        for (body, expected) in [(namedDelta + tail + done, "Walker, hi!"), (namedDelta + emptyDone, "")] {
            FixtureProtocol.setReplies([.init(status: 200, type: "text/event-stream", body: body)])
            let actual = try await manager.transcribeAudio(audioURL: audioURL, settings: settings).values.first(where: { _ in true })
            precondition(actual == expected)
            FixtureProtocol.assertRequests(1)
        }

        let typedError = "data: {\"type\":\"error\",\"message\":\"Engine stopped\"}\n\n"
        for (body, reason) in [(namedDelta, "Stream ended before transcript.text.done"),
                               (namedDelta + typedError, "Engine stopped")] {
            FixtureProtocol.setReplies([.init(status: 200, type: "text/event-stream", body: body)])
            do {
                _ = try await manager.transcribeAudio(audioURL: audioURL, settings: settings).values.first(where: { _ in true })
                preconditionFailure("An incomplete or failed typed stream must not return a transcript")
            } catch {
                precondition(error.localizedDescription == "Streaming error: \(reason)")
            }
            FixtureProtocol.assertRequests(1)
        }

        for (lastFrame, expected) in [(done, "Walker, hi!"), (emptyDone, "")] {
            let start = DispatchSemaphore(value: 0)
            let preview = DispatchSemaphore(value: 0)
            FixtureProtocol.setReplies([.init(status: 200, type: "text/event-stream", body: lastFrame,
                                              pauseAfter: namedDelta + tail, start: start, preview: preview)])
            let updates: [String] = try await withCheckedThrowingContinuation { continuation in
                var received: [String] = []
                var transcript = ""
                var subscription: AnyCancellable?
                subscription = manager.transcribeAudioRealTime(audioURL: audioURL, settings: settings)
                    .sink(receiveCompletion: { result in
                        switch result {
                        case .finished: continuation.resume(returning: received)
                        case .failure(let error): continuation.resume(throwing: error)
                        }
                        subscription?.cancel()
                        subscription = nil
                    }, receiveValue: { update in
                        update.apply(to: &transcript)
                        received.append(transcript)
                        if transcript == "Walker, hi" { preview.signal() }
                    })
                start.signal()
            }
            precondition(updates == ["Walk", "Walker, hi", expected])
            FixtureProtocol.assertRequests(1)
        }

        var jsonSettings = settings
        jsonSettings.whisperModel = "" // Official whisper-1 ignores stream=true.
        for (body, expected) in [(#"{"text":"Добрый день"}"#, "Добрый день"), (#"{"text":""}"#, "")] {
            FixtureProtocol.setReplies([.init(status: 200, type: "application/json; charset=utf-8", body: body)])
            let value = try await manager.transcribeAudio(audioURL: audioURL, settings: jsonSettings)
                .values.first(where: { _ in true })
            precondition(value == expected, "Use the first JSON transcript, even if it is empty")
            FixtureProtocol.assertRequests(1)

            let start = DispatchSemaphore(value: 0)
            FixtureProtocol.setReplies([.init(status: 200, body: body, start: start)])
            let updates: [String] = try await withCheckedThrowingContinuation { continuation in
                var observed: [String] = []
                var subscription: AnyCancellable?
                subscription = manager.transcribeAudioRealTime(audioURL: audioURL, settings: jsonSettings)
                    .sink(receiveCompletion: { result in
                        switch result {
                        case .finished: continuation.resume(returning: observed)
                        case .failure(let error): continuation.resume(throwing: error)
                        }
                        subscription?.cancel()
                        subscription = nil
                    }, receiveValue: { update in
                        precondition(!update.isPartial, "A JSON transcript is a final update")
                        observed.append(update.text)
                    })
                start.signal()
            }
            precondition(updates == [expected])
            FixtureProtocol.assertRequests(1)
        }

        for body in [#"{"text":42}"#, #"{"error":{"message":"Engine stopped"},"text":""}"#] {
            FixtureProtocol.setReplies([.init(status: 200, body: body)])
            do {
                _ = try await manager.transcribeAudio(audioURL: audioURL, settings: jsonSettings)
                    .values.first(where: { _ in true })
                preconditionFailure("An invalid JSON response must not trigger a retry")
            } catch {
                if body.contains("error") {
                    precondition(error.localizedDescription == "Streaming error: Engine stopped")
                } else {
                    guard case .invalidResponse? = error as? TranscriptionError else {
                        preconditionFailure("An unexpected error was returned for invalid JSON")
                    }
                }
            }
            FixtureProtocol.assertRequests(1)
        }

        FixtureProtocol.setReplies([.init(status: 200, type: "text/plain", body: "SSE unsupported"),
                                    .init(status: 200, type: "text/plain", body: "same endpoint")])
        let regular = try await manager.transcribeAudio(audioURL: audioURL, settings: settings).values.first(where: { _ in true })
        precondition(regular == "same endpoint")
        FixtureProtocol.assertRequests(2)
        var otherSettings = settings
        otherSettings.whisperModel = "another-model"
        FixtureProtocol.setReplies([.init(status: 200, type: "text/event-stream",
                                          body: "data: {\"text\":\"new model\"}\n\n")])
        let otherModel = try await manager.transcribeAudio(audioURL: audioURL, settings: otherSettings).values.first(where: { _ in true })
        precondition(otherModel == "new model", "One model's lack of SSE cannot affect another model")
        FixtureProtocol.assertRequests(1)

        print("PASS: legacy and OpenAI SSE, incremental deltas, structured errors, one-upload JSON, and same-endpoint fallback")
    }
}
