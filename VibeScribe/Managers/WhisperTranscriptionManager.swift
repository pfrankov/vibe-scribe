//
//  WhisperTranscriptionManager.swift
//  VibeScribe
//
//  Created by Pavel Frankov on 15.04.2025.
//

import Foundation
import Combine
import AVFoundation

// Error types for transcription process
enum TranscriptionError: LocalizedError {
    case invalidAudioFile
    case networkError(Error)
    case invalidResponse
    case serverError(String)
    case unknownError
    case dataParsingError(String)
    case streamingNotSupported
    case streamingError(String)
    case permissionDenied
    case engineUnavailable
    case processingFailed(String)
    case featureUnavailable
}

extension TranscriptionError {
    static let httpErrorBodyLimit = 8 * 1024

    /// Read recognized error envelopes; do not show entire proxy pages or raw JSON.
    static func httpFailure(status: Int, body: Data) -> Self {
        let statusMessage = "HTTP \(status)"
        guard body.count <= httpErrorBodyLimit,
              let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            return .serverError(statusMessage)
        }

        guard let message = normalizedDetail(errorDetail(in: json)) else { return .serverError(statusMessage) }
        return .serverError("\(statusMessage): \(message)")
    }

    fileprivate static func sseFailure(event: String?, payload: String) -> Self? {
        let body = Data(payload.utf8)
        let json = body.count <= httpErrorBodyLimit
            ? (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] : nil
        let fallback = body.count <= httpErrorBodyLimit && !payload.hasPrefix("{") ? payload : nil
        return streamedResponseFailure(json, event: event, fallback: fallback)
    }

    fileprivate static func streamedResponseFailure(
        _ json: [String: Any]?, event: String? = nil, fallback: String? = nil
    ) -> Self? {
        let error = json?["error"]
        let isNamedError = (json?["type"] as? String ?? event) == "error"
        guard isNamedError || error is String || error is [String: Any] || error as? Bool == true else {
            return nil
        }
        let detail = json.flatMap { errorDetail(in: $0) } ?? json?["message"] as? String ?? fallback
        return .streamingError(normalizedDetail(detail) ?? "Transcription failed")
    }

    private static func errorDetail(in json: [String: Any]) -> String? {
        (json["error"] as? [String: Any])?["message"] as? String
            ?? json["error"] as? String
            ?? json["reason"] as? String
    }

    private static func normalizedDetail(_ detail: String?) -> String? {
        guard let detail else { return nil }
        let message = detail.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return message.isEmpty ? nil : String(message.prefix(512))
    }

    var errorDescription: String? {
        switch self {
        case .invalidAudioFile:
            return AppLanguage.localized("audio.file.is.invalid.or.corrupted")
        case .networkError(let error):
            return String(format: AppLanguage.localized("network.error.arg1"), error.localizedDescription)
        case .invalidResponse:
            return AppLanguage.localized("invalid.response.from.server")
        case .serverError(let message):
            return String(format: AppLanguage.localized("server.error.arg1"), message)
        case .unknownError:
            return AppLanguage.localized("an.unknown.error.occurred")
        case .dataParsingError(let message):
            return String(format: AppLanguage.localized("data.parsing.error.arg1"), message)
        case .streamingNotSupported:
            return AppLanguage.localized("server.doesnt.support.sse.streaming")
        case .streamingError(let message):
            return String(format: AppLanguage.localized("streaming.error.arg1"), message)
        case .permissionDenied:
            return AppLanguage.localized("permission.was.denied")
        case .engineUnavailable:
            return AppLanguage.localized("transcription.engine.is.unavailable")
        case .processingFailed(let message):
            return String(format: AppLanguage.localized("processing.failed.arg1"), message)
        case .featureUnavailable:
            return AppLanguage.localized("transcription.feature.unavailable.on.this.platform")
        }
    }
    
    var description: String { localizedDescription }
}

// Structure for real-time transcription updates
struct TranscriptionUpdate: Sendable {
    let isPartial: Bool
    let text: String
    let timestamp: Date
    let appendsVerbatim: Bool

    init(isPartial: Bool, text: String, appendsVerbatim: Bool = false) {
        self.isPartial = isPartial
        self.text = text
        self.timestamp = Date()
        self.appendsVerbatim = appendsVerbatim
    }

    func apply(to transcript: inout String) {
        if appendsVerbatim {
            transcript += text
        } else if !isPartial {
            transcript = text
        } else {
            let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return }
            transcript += (transcript.isEmpty ? "" : " ") + clean
        }
    }
}

// MARK: - WhisperTranscriptionManager

final class WhisperTranscriptionManager: NSObject {
    static let shared = WhisperTranscriptionManager()

    // MARK: Caches and session
    private var urlSession: URLSession!

    // Server SSE capability cache
    private struct SSECacheKey: Hashable {
        let baseURL: String
        let model: String
    }
    private var serverSSECache: [SSECacheKey: Bool] = [:]
    private let serverCacheQueue = DispatchQueue(label: "vibescribe.whisper.sse.cache", attributes: .concurrent)

    // Streaming task contexts keyed by task identifier
    private struct StreamingContext {
        var subject: PassthroughSubject<TranscriptionUpdate, TranscriptionError>?
        var completion: ((Result<String, TranscriptionError>) -> Void)?
        var buffer = Data()
        var eventLines: [String] = []
        var accumulated: String = ""
        var usesTypedEvents = false
        var sawTypedDone = false
        var httpErrorBody = Data()
        var retry: RetryInfo?
    }
    private struct RetryInfo {
        let audioURL: URL
        let serverURL: URL
        let apiKey: String
        let model: String
        let maxRetries: Int
        var currentRetry: Int
    }
    private var contexts: [Int: StreamingContext] = [:]
    private let contextsQueue = DispatchQueue(label: "vibescribe.whisper.contexts")

    override convenience init() {
        self.init(configuration: .default)
    }

    init(configuration config: URLSessionConfiguration) {
        super.init()
        config.timeoutIntervalForRequest = 0
        config.timeoutIntervalForResource = 0
        urlSession = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    // MARK: Public API
    func transcribeAudio(
        audioURL: URL,
        settings: AppSettings,
        useStreaming: Bool = true
    ) -> AnyPublisher<String, TranscriptionError> {
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            Logger.error("Audio file not found at path: \(audioURL.path)", category: .transcription)
            return Fail(error: .invalidAudioFile).eraseToAnyPublisher()
        }

        if !useStreaming {
            return transcribeRegular(audioURL: audioURL,
                                     baseURL: settings.resolvedWhisperBaseURL,
                                     apiKey: settings.resolvedWhisperAPIKey,
                                     model: settings.whisperModel.isEmpty ? "whisper-1" : settings.whisperModel,
                                     responseFormat: "srt")
        }

        let serverKey = settings.resolvedWhisperBaseURL
        let apiKey = settings.resolvedWhisperAPIKey
        let model = settings.whisperModel.isEmpty ? "whisper-1" : settings.whisperModel
        let cacheKey = SSECacheKey(baseURL: serverKey, model: model)
        if getSSESupport(for: cacheKey) == false {
            return transcribeRegular(audioURL: audioURL, baseURL: serverKey, apiKey: apiKey, model: model,
                                     responseFormat: "srt")
        }

        Logger.info("Attempting SSE streaming for \(audioURL.lastPathComponent)", category: .transcription)
        return transcribeStreaming(audioURL: audioURL, baseURL: serverKey, apiKey: apiKey, model: model)
        .catch { [weak self] error -> AnyPublisher<String, TranscriptionError> in
            guard let self else { return Fail(error: error).eraseToAnyPublisher() }
            if case .streamingNotSupported = error {
                self.setSSESupport(false, for: cacheKey)
                Logger.warning("SSE not supported; falling back to regular", category: .transcription)
                return self.transcribeRegular(audioURL: audioURL, baseURL: serverKey, apiKey: apiKey, model: model,
                                              responseFormat: "srt")
            }
            return Fail(error: error).eraseToAnyPublisher()
        }
        .eraseToAnyPublisher()
    }

    func transcribeAudioRealTime(audioURL: URL, settings: AppSettings) -> AnyPublisher<TranscriptionUpdate, TranscriptionError> {
        guard FileManager.default.fileExists(atPath: audioURL.path) else {
            Logger.error("Audio file not found at path: \(audioURL.path)", category: .transcription)
            return Fail(error: .invalidAudioFile).eraseToAnyPublisher()
        }

        guard let serverURL = APIURLBuilder.buildURL(baseURL: settings.resolvedWhisperBaseURL, endpoint: "audio/transcriptions") else {
            Logger.error("Invalid Whisper API base URL: \(settings.resolvedWhisperBaseURL)", category: .transcription)
            return Fail(error: .networkError(NSError(domain: "InvalidURL", code: -1))).eraseToAnyPublisher()
        }

        let subject = PassthroughSubject<TranscriptionUpdate, TranscriptionError>()

        Task { [weak self] in
            guard let self else { return }
            await self.startStreaming(
                audioURL: audioURL,
                serverURL: serverURL,
                apiKey: settings.resolvedWhisperAPIKey,
                model: settings.whisperModel.isEmpty ? "whisper-1" : settings.whisperModel,
                subject: subject,
                completion: nil,
                retry: RetryInfo(audioURL: audioURL, serverURL: serverURL, apiKey: settings.resolvedWhisperAPIKey, model: settings.whisperModel.isEmpty ? "whisper-1" : settings.whisperModel, maxRetries: 3, currentRetry: 0)
            )
        }

        return subject.eraseToAnyPublisher()
    }

    // MARK: Regular transcription
    private func transcribeRegular(
        audioURL: URL,
        baseURL: String,
        apiKey: String,
        model: String,
        responseFormat: String
    ) -> AnyPublisher<String, TranscriptionError> {
        guard let serverURL = APIURLBuilder.buildURL(baseURL: baseURL, endpoint: "audio/transcriptions") else {
            Logger.error("Invalid Whisper API base URL: \(baseURL)", category: .transcription)
            return Fail(error: .networkError(NSError(domain: "InvalidURL", code: -1))).eraseToAnyPublisher()
        }

        do {
            var request = try buildMultipartRequest(
                url: serverURL,
                apiKey: apiKey,
                headers: [:],
                fields: ["model": model, "response_format": responseFormat],
                fileParam: "file",
                fileURL: audioURL,
                fileMime: "audio/m4a"
            )
            request.timeoutInterval = 0

            return urlSession.dataTaskPublisher(for: request)
                .tryMap { output -> Data in
                    guard let http = output.response as? HTTPURLResponse else {
                        throw TranscriptionError.invalidResponse
                    }
                    guard 200..<300 ~= http.statusCode else {
                        throw TranscriptionError.httpFailure(status: http.statusCode, body: output.data)
                    }
                    return output.data
                }
                .tryMap { data -> String in
                    guard let text = String(data: data, encoding: .utf8) else {
                        throw TranscriptionError.dataParsingError("Could not decode UTF-8 text")
                    }
                    Logger.info("Received transcription (\(text.count) chars)", category: .transcription)
                    return text
                }
                .mapError { error in
                    (error as? TranscriptionError) ?? .networkError(error)
                }
                .eraseToAnyPublisher()
        } catch {
            return Fail(error: .invalidAudioFile).eraseToAnyPublisher()
        }
    }

    // MARK: Streaming transcription
    private func transcribeStreaming(
        audioURL: URL,
        baseURL: String,
        apiKey: String,
        model: String
    ) -> AnyPublisher<String, TranscriptionError> {
        guard let serverURL = APIURLBuilder.buildURL(baseURL: baseURL, endpoint: "audio/transcriptions") else {
            Logger.error("Invalid Whisper API base URL: \(baseURL)", category: .transcription)
            return Fail(error: .networkError(NSError(domain: "InvalidURL", code: -1))).eraseToAnyPublisher()
        }

        return Future<String, TranscriptionError> { [weak self] promise in
            guard let self else { return }
            Task { [weak self] in
                guard let self else { return }
                do {
                    var request = try self.buildMultipartRequest(
                        url: serverURL,
                        apiKey: apiKey,
                        headers: [
                            "Accept": "text/event-stream",
                            "Cache-Control": "no-cache",
                            "Connection": "keep-alive"
                        ],
                        fields: [
                            "stream": "true",
                            "model": model,
                            "response_format": "json"
                        ],
                        fileParam: "file",
                        fileURL: audioURL,
                        fileMime: "audio/m4a"
                    )
                    request.timeoutInterval = 0

                    let task = self.urlSession.dataTask(with: request)
                    let id = task.taskIdentifier
                    self.contextsQueue.sync {
                        self.contexts[id] = StreamingContext(subject: nil, completion: { result in
                            promise(result)
                        }, retry: nil)
                    }
                    task.resume()
                    Logger.info("SSE streaming started (taskId=\(id))", category: .transcription)
                } catch {
                    promise(.failure(.networkError(error)))
                }
            }
        }
        .eraseToAnyPublisher()
    }

    // MARK: Multipart builder
    private func buildMultipartRequest(
        url: URL,
        apiKey: String,
        headers: [String: String],
        fields: [String: String],
        fileParam: String,
        fileURL: URL,
        fileMime: String
    ) throws -> URLRequest {
        let audioData = try Data(contentsOf: fileURL)
        let boundary = UUID().uuidString

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        if !apiKey.isEmpty {
            let clean = SecurityUtils.sanitizeAPIKey(apiKey)
            request.setValue("Bearer \(clean)", forHTTPHeaderField: "Authorization")
            Logger.debug("Using Whisper API key \(SecurityUtils.maskAPIKey(clean))", category: .security)
        }

        var body = Data()
        for (name, value) in fields {
            body.append("--\(boundary)\r\n".data(using: .utf8)!)
            body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".data(using: .utf8)!)
            body.append("\(value)\r\n".data(using: .utf8)!)
        }

        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"\(fileParam)\"; filename=\"audio.m4a\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: \(fileMime)\r\n\r\n".data(using: .utf8)!)
        body.append(audioData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        request.httpBody = body
        return request
    }

    // MARK: SRT text extraction
    func extractTextFromSRT(_ srtContent: String) -> String {
        let blocks = srtContent.components(separatedBy: "\n\n")
        var extracted = ""
        for block in blocks {
            let lines = block.components(separatedBy: "\n")
            if lines.count > 2 {
                let text = lines.dropFirst(2).joined(separator: " ")
                extracted += text + " "
            }
        }
        return extracted.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: SSE helpers
    private func parseEvent(_ raw: String) -> TranscriptionUpdate? {
        if raw == "[DONE]" { return nil }
        if raw.hasPrefix("{") {
            if let data = raw.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let text = json["text"] as? String {
                    let isPartial = json["partial"] as? Bool ?? true
                    return TranscriptionUpdate(isPartial: isPartial, text: text)
                }
                if let choices = json["choices"] as? [[String: Any]],
                   let first = choices.first,
                   let text = first["text"] as? String {
                    let isPartial = json["partial"] as? Bool ?? true
                    return TranscriptionUpdate(isPartial: isPartial, text: text)
                }
            }
        } else {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty { return TranscriptionUpdate(isPartial: true, text: clean) }
        }
        return nil
    }

    private func consumeSSE(_ data: Data, finish: Bool = false, in ctx: inout StreamingContext) -> TranscriptionError? {
        ctx.buffer.append(data)
        let lines = ctx.buffer.split(separator: UInt8(0x0A), omittingEmptySubsequences: false)
        ctx.buffer = finish ? Data() : Data(lines.last ?? Data())
        let completeLines = finish ? lines[...] : lines.dropLast()
        for bytes in completeLines {
            if bytes.isEmpty || (bytes.count == 1 && bytes.first == 0x0D) {
                if let failure = consumeEvent(in: &ctx) { return failure }
            } else {
                let content = bytes.last == 0x0D ? bytes.dropLast() : bytes[...]
                if let line = String(data: Data(content), encoding: .utf8) { ctx.eventLines.append(line) }
            }
        }
        return finish ? consumeEvent(in: &ctx) : nil
    }

    private func consumeEvent(in ctx: inout StreamingContext) -> TranscriptionError? {
        defer { ctx.eventLines.removeAll(keepingCapacity: true) }
        let event = ctx.eventLines.last(where: { $0.hasPrefix("event:") })
            .map { $0.dropFirst(6).trimmingCharacters(in: .whitespaces) }
        let payloads = ctx.eventLines.filter { $0.hasPrefix("data:") }
            .map { $0.dropFirst(5).trimmingCharacters(in: .whitespaces) }
        let payload = payloads.joined(separator: "\n")
        if let failure = TranscriptionError.sseFailure(event: event, payload: payload) { return failure }

        let json = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any]
        let type = json?["type"] as? String ?? event
        if let type, type.hasPrefix("transcript.") {
            if !ctx.usesTypedEvents {
                ctx.usesTypedEvents = true
                if !ctx.accumulated.isEmpty {
                    ctx.accumulated = ""
                    ctx.subject?.send(TranscriptionUpdate(isPartial: false, text: ""))
                }
            }
            guard !ctx.sawTypedDone else { return nil }

            switch type {
            case "transcript.text.delta":
                guard let delta = json?["delta"] as? String else {
                    return .streamingError("Invalid transcript.text.delta event")
                }
                let update = TranscriptionUpdate(isPartial: true, text: delta, appendsVerbatim: true)
                update.apply(to: &ctx.accumulated)
                ctx.subject?.send(update)
            case "transcript.text.done":
                guard let text = json?["text"] as? String else {
                    return .streamingError("Invalid transcript.text.done event")
                }
                ctx.sawTypedDone = true
                ctx.accumulated = text
            default:
                // Speaker segments describe already-emitted text, not additional transcript.
                break
            }
            return nil
        }

        // Do not mix untyped legacy chunks into an OpenAI transcript.
        guard !ctx.usesTypedEvents else { return nil }
        for payload in payloads {
            if payloads.count > 1, let failure = TranscriptionError.sseFailure(event: nil, payload: payload) {
                return failure
            }
            if let update = parseEvent(payload) {
                ctx.subject?.send(update)
                if !update.text.isEmpty {
                    ctx.accumulated += (ctx.accumulated.isEmpty ? "" : " ") + update.text
                }
            }
        }
        return nil
    }

    private func getSSESupport(for server: SSECacheKey) -> Bool? {
        serverCacheQueue.sync { serverSSECache[server] }
    }
    private func setSSESupport(_ supports: Bool, for server: SSECacheKey) {
        serverCacheQueue.async(flags: .barrier) { self.serverSSECache[server] = supports }
    }

    private func startStreaming(
        audioURL: URL,
        serverURL: URL,
        apiKey: String,
        model: String,
        subject: PassthroughSubject<TranscriptionUpdate, TranscriptionError>?,
        completion: ((Result<String, TranscriptionError>) -> Void)?,
        retry: RetryInfo?
    ) async {
        do {
            var request = try buildMultipartRequest(
                url: serverURL,
                apiKey: apiKey,
                headers: [
                    "Accept": "text/event-stream",
                    "Cache-Control": "no-cache",
                    "Connection": "keep-alive"
                ],
                fields: [
                    "stream": "true",
                    "model": model,
                    "response_format": "json"
                ],
                fileParam: "file",
                fileURL: audioURL,
                fileMime: "audio/m4a"
            )
            request.timeoutInterval = 0

            let task = urlSession.dataTask(with: request)
            let id = task.taskIdentifier
            contextsQueue.sync {
                contexts[id] = StreamingContext(subject: subject, completion: completion, retry: retry)
            }
            task.resume()
            Logger.info("SSE streaming started (taskId=\(id))", category: .transcription)
        } catch {
            if let subject { subject.send(completion: .failure(.networkError(error))) }
            if let completion { completion(.failure(.networkError(error))) }
        }
    }
}

// MARK: - URLSessionDataDelegate
extension WhisperTranscriptionManager: URLSessionDataDelegate {
    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let id = dataTask.taskIdentifier
        contextsQueue.sync {
            guard var ctx = contexts[id] else { return }
            if let http = dataTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                let remaining = TranscriptionError.httpErrorBodyLimit + 1 - ctx.httpErrorBody.count
                if remaining > 0 { ctx.httpErrorBody.append(contentsOf: data.prefix(remaining)) }
                contexts[id] = ctx
                return
            }
            if (dataTask.response as? HTTPURLResponse)?.mimeType?.lowercased() == "application/json" {
                ctx.buffer.append(data)
                contexts[id] = ctx
                return
            }
            if let failure = consumeSSE(data, in: &ctx) {
                contexts[id] = nil
                ctx.subject?.send(completion: .failure(failure))
                ctx.completion?(.failure(failure))
                dataTask.cancel()
                return
            }

            contexts[id] = ctx
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let id = task.taskIdentifier

        contextsQueue.sync {
            guard var ctx = contexts[id] else { return }

            let http = task.response as? HTTPURLResponse
            if let http, !(200..<300).contains(http.statusCode) {
                contexts[id] = nil
                let failure = TranscriptionError.httpFailure(status: http.statusCode, body: ctx.httpErrorBody)
                ctx.subject?.send(completion: .failure(failure))
                ctx.completion?(.failure(failure))
                return
            }

            if let error = error {
                Logger.warning("SSE task \(id) error: \(error.localizedDescription)", category: .transcription)

                if !ctx.usesTypedEvents, var retry = ctx.retry, retry.currentRetry < retry.maxRetries {
                    retry.currentRetry += 1
                    contexts[id] = nil // Cleanup this attempt
                    Task { [retry, ctx] in
                        let delay = Double(retry.currentRetry) * 2.0
                        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        await self.startStreaming(audioURL: retry.audioURL,
                                                  serverURL: retry.serverURL,
                                                  apiKey: retry.apiKey,
                                                  model: retry.model,
                                                  subject: ctx.subject,
                                                  completion: ctx.completion,
                                                  retry: retry)
                    }
                    return
                }

                if let subject = ctx.subject {
                    subject.send(completion: .failure(.streamingError(error.localizedDescription)))
                }
                if let completion = ctx.completion {
                    completion(.failure(.streamingError(error.localizedDescription)))
                }
            } else {
                // Some models (including whisper-1) ignore stream=true and return the final JSON.
                if http?.mimeType?.lowercased() == "application/json" {
                    contexts[id] = nil
                    let json = (try? JSONSerialization.jsonObject(with: ctx.buffer)) as? [String: Any]
                    if let failure = TranscriptionError.streamedResponseFailure(json) {
                        ctx.subject?.send(completion: .failure(failure))
                        ctx.completion?(.failure(failure))
                    } else if let text = json?["text"] as? String {
                        ctx.subject?.send(TranscriptionUpdate(isPartial: false, text: text))
                        ctx.subject?.send(completion: .finished)
                        ctx.completion?(.success(text))
                    } else {
                        ctx.subject?.send(completion: .failure(.invalidResponse))
                        ctx.completion?(.failure(.invalidResponse))
                    }
                    return
                }
                if let failure = consumeSSE(Data(), finish: true, in: &ctx) {
                    contexts[id] = nil
                    ctx.subject?.send(completion: .failure(failure))
                    ctx.completion?(.failure(failure))
                    return
                }

                if ctx.usesTypedEvents && !ctx.sawTypedDone {
                    let failure = TranscriptionError.streamingError("Stream ended before transcript.text.done")
                    ctx.subject?.send(completion: .failure(failure))
                    ctx.completion?(.failure(failure))
                } else if http == nil || (!ctx.usesTypedEvents && ctx.accumulated.isEmpty &&
                                           http?.mimeType?.lowercased() != "text/event-stream") {
                    let failure: TranscriptionError = http == nil ? .invalidResponse : .streamingNotSupported
                    ctx.subject?.send(completion: .failure(failure))
                    ctx.completion?(.failure(failure))
                } else {
                    if ctx.sawTypedDone || !ctx.accumulated.isEmpty {
                        ctx.subject?.send(TranscriptionUpdate(isPartial: false, text: ctx.accumulated))
                    }
                    ctx.subject?.send(completion: .finished)
                    ctx.completion?(.success(ctx.accumulated))
                }
            }

            contexts[id] = nil
        }
    }
}
