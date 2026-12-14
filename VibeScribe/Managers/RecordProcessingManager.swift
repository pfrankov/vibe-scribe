//
//  RecordProcessingManager.swift
//  VibeScribe
//
//  Created by Pavel Frankov on 26.04.2025.
//

import Foundation
import SwiftData
import Combine

@MainActor
final class RecordProcessingManager: ObservableObject {
    // MARK: - Nested Types
    
    struct RecordProcessingState: Equatable {
        var isTranscribing: Bool = false
        var isSummarizing: Bool = false
        var transcriptionError: String? = nil
        var summaryError: String? = nil
        var isStreaming: Bool = false
        var streamingChunks: [String] = []
        var pendingTranscriptionCount: Int = 0
        var pendingSummarizationCount: Int = 0
    }
    
    struct SettingsSnapshot: Equatable {
        let whisperProviderRawValue: String
        let whisperBaseURL: String
        let whisperAPIKey: String
        let whisperModel: String
        let openAIBaseURL: String
        let openAIAPIKey: String
        let openAIModel: String
        let useChunking: Bool
        let chunkSize: Int
        let chunkPrompt: String
        let summaryPrompt: String
        let autoGenerateTitleFromSummary: Bool
        let summaryTitlePrompt: String
        let speechAnalyzerLocaleIdentifier: String
        let enableSpeakerDiarization: Bool
        
        init(settings: AppSettings) {
            self.whisperProviderRawValue = settings.whisperProviderRawValue
            self.whisperBaseURL = settings.whisperBaseURL
            self.whisperAPIKey = settings.whisperAPIKey
            self.whisperModel = settings.whisperModel
            self.openAIBaseURL = settings.openAIBaseURL
            self.openAIAPIKey = settings.openAIAPIKey
            self.openAIModel = settings.openAIModel
            self.useChunking = settings.useChunking
            self.chunkSize = settings.chunkSize
            self.chunkPrompt = settings.chunkPrompt
            self.summaryPrompt = settings.summaryPrompt
            self.autoGenerateTitleFromSummary = settings.autoGenerateTitleFromSummary
            self.summaryTitlePrompt = settings.summaryTitlePrompt
            self.speechAnalyzerLocaleIdentifier = settings.speechAnalyzerLocaleIdentifier
            self.enableSpeakerDiarization = settings.enableSpeakerDiarization
        }
        
        var resolvedWhisperModel: String {
            whisperModel.isEmpty ? "whisper-1" : whisperModel
        }
        
        var whisperProvider: WhisperProvider {
            WhisperProvider(rawValue: whisperProviderRawValue) ?? .defaultProvider
        }
        
        var resolvedWhisperBaseURL: String {
            whisperProvider.resolvedBaseURL(using: whisperBaseURL)
        }

        var resolvedWhisperAPIKey: String {
            whisperProvider.resolvedAPIKey(using: whisperAPIKey)
        }
        
        var usesSpeechAnalyzer: Bool {
            whisperProvider == .speechAnalyzer
        }
        
        var usesDefaultProvider: Bool {
            whisperProvider == .defaultProvider
        }
        
        var supportsStreaming: Bool {
            whisperProvider.supportsStreaming
        }
        
        var selectedSpeechAnalyzerLocale: Locale? {
            guard !speechAnalyzerLocaleIdentifier.isEmpty else { return nil }
            return Locale(identifier: speechAnalyzerLocaleIdentifier)
        }
        
        /// Creates minimal AppSettings for Whisper API calls
        func makeWhisperSettings() -> AppSettings {
            let baseURL = resolvedWhisperBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            let apiKey = resolvedWhisperAPIKey.trimmingCharacters(in: .whitespacesAndNewlines)
            return AppSettings(
                whisperProvider: .compatibleAPI,
                whisperBaseURL: baseURL,
                whisperAPIKey: apiKey,
                whisperModel: resolvedWhisperModel,
                useChunking: false,
                chunkSize: 0,
                openAIBaseURL: "",
                openAIAPIKey: "",
                openAIModel: "",
                chunkPrompt: "",
                summaryPrompt: ""
            )
        }
    }
    
    private enum Operation {
        case transcription(preferStreaming: Bool, automatic: Bool)
        case summarization(automatic: Bool)
    }
    
    private struct ProcessingJob {
        let id = UUID()
        let recordID: UUID
        let modelContext: ModelContext
        let settings: SettingsSnapshot
        let operation: Operation
    }
    
    private enum RecordProcessingError: LocalizedError {
        case recordNotFound
        case missingAudioFile
        case emptyCleanText
        case invalidChunkSize
        case summaryNotConfigured
        case summaryEmpty
        case invalidResponse
        case openAIHTTPError(Int)
        case chunkFailed(Int, String)
        
        var errorDescription: String? {
            switch self {
            case .recordNotFound:
                return AppLanguage.localized("record.not.found.it.may.have.been.deleted")
            case .missingAudioFile:
                return AppLanguage.localized("audio.file.not.found.on.disk")
            case .emptyCleanText:
                return AppLanguage.localized("transcription.text.is.empty.after.processing")
            case .invalidChunkSize:
                return AppLanguage.localized("chunk.size.must.be.greater.than.zero.update.it.in.settings")
            case .summaryNotConfigured:
                return AppLanguage.localized("choose.a.summary.model.and.a.valid.http.or.https.endpoint.in.settings")
            case .summaryEmpty:
                return AppLanguage.localized("summary.is.empty")
            case .invalidResponse:
                return AppLanguage.localized("unexpected.response.format.from.llm.server")
            case .openAIHTTPError(let code):
                return String(format: AppLanguage.localized("http.error.from.llm.server.arg1"), code)
            case .chunkFailed(let index, let message):
                return String(format: AppLanguage.localized("error.summarizing.chunk.arg1.arg2"), index + 1, message)
            }
        }
    }
    
    // MARK: - Singleton
    
    static let shared = RecordProcessingManager()
    
    // MARK: - Published State
    
    @Published private(set) var recordStates: [UUID: RecordProcessingState] = [:]
    
    // MARK: - Private Properties
    
    private var jobQueue: [ProcessingJob] = []
    private var activeJob: ProcessingJob?
    private var activeTask: Task<Void, Never>?
    private var activeCancellables: [UUID: AnyCancellable] = [:]
    
    private init() {}
    
    // MARK: - Public API
    
    func state(for recordID: UUID) -> RecordProcessingState {
        recordStates[recordID] ?? RecordProcessingState()
    }
    
    func enqueueTranscription(
        for record: Record,
        in context: ModelContext,
        settings: AppSettings,
        automatic: Bool,
        preferStreaming: Bool = true
    ) {
        let snapshot = SettingsSnapshot(settings: settings)
        let resolvedPreferStreaming = preferStreaming && snapshot.supportsStreaming
        let job = ProcessingJob(
            recordID: record.id,
            modelContext: context,
            settings: snapshot,
            operation: .transcription(preferStreaming: resolvedPreferStreaming, automatic: automatic)
        )
        append(job)
    }
    
    func enqueueSummarization(
        for record: Record,
        in context: ModelContext,
        settings: AppSettings,
        automatic: Bool
    ) {
        let snapshot = SettingsSnapshot(settings: settings)
        let job = ProcessingJob(
            recordID: record.id,
            modelContext: context,
            settings: snapshot,
            operation: .summarization(automatic: automatic)
        )
        append(job)
    }

    private func enqueueSummarization(
        recordID: UUID,
        context: ModelContext,
        settings: SettingsSnapshot,
        automatic: Bool
    ) {
        let job = ProcessingJob(
            recordID: recordID,
            modelContext: context,
            settings: settings,
            operation: .summarization(automatic: automatic)
        )
        append(job)
    }
    
    // MARK: - Queue Handling
    
    private func append(_ job: ProcessingJob) {
        updateState(for: job.recordID) { state in
            switch job.operation {
            case .transcription:
                state.pendingTranscriptionCount += 1
            case .summarization:
                state.pendingSummarizationCount += 1
            }
        }
        
        jobQueue.append(job)
        processNextIfNeeded()
    }
    
    private func processNextIfNeeded() {
        guard activeJob == nil, activeTask == nil, !jobQueue.isEmpty else { return }
        
        let job = jobQueue.removeFirst()
        activeJob = job
        
        updateState(for: job.recordID) { state in
            switch job.operation {
            case .transcription:
                state.pendingTranscriptionCount = max(0, state.pendingTranscriptionCount - 1)
                state.isTranscribing = true
                state.transcriptionError = nil
            case .summarization:
                state.pendingSummarizationCount = max(0, state.pendingSummarizationCount - 1)
                state.isSummarizing = true
                state.summaryError = nil
            }
        }
        
        activeTask = Task { [weak self] in
            guard let self else { return }
            await self.execute(job)
        }
    }
    
    private func execute(_ job: ProcessingJob) async {
        defer {
            activeCancellables.removeValue(forKey: job.id)
            activeTask = nil
            activeJob = nil
            
            updateState(for: job.recordID) { state in
                switch job.operation {
                case .transcription:
                    state.isTranscribing = false
                    state.isStreaming = false
                    state.streamingChunks.removeAll()
                case .summarization:
                    state.isSummarizing = false
                }
            }
            
            processNextIfNeeded()
        }
        
        switch job.operation {
        case .transcription(let preferStreaming, let automatic):
            await executeTranscription(job, preferStreaming: preferStreaming, automatic: automatic)
        case .summarization(let automatic):
            await executeSummarization(job, automatic: automatic)
        }
    }
    
    // MARK: - Transcription
    
    private func executeTranscription(
        _ job: ProcessingJob,
        preferStreaming: Bool,
        automatic: Bool
    ) async {
        guard let record = fetchRecord(id: job.recordID, in: job.modelContext) else {
            updateState(for: job.recordID) { state in
                state.transcriptionError = RecordProcessingError.recordNotFound.localizedDescription
            }
            return
        }
        
        guard
            let fileURL = record.fileURL,
            FileManager.default.fileExists(atPath: fileURL.path)
        else {
            updateState(for: job.recordID) { state in
                state.transcriptionError = RecordProcessingError.missingAudioFile.localizedDescription
            }
            return
        }

        if UITestMockPipeline.isEnabled {
            await executeMockTranscription(job, record: record, automatic: automatic)
            return
        }

        do {
            let transcriptionText: String
            if job.settings.usesDefaultProvider {
                transcriptionText = try await performDefaultTranscription(fileURL: fileURL)
            } else if job.settings.usesSpeechAnalyzer {
                let localeOverride = job.settings.selectedSpeechAnalyzerLocale
                transcriptionText = try await performSpeechAnalyzerTranscription(fileURL: fileURL, locale: localeOverride)
            } else if preferStreaming {
                do {
                    transcriptionText = try await attemptStreamingTranscription(job: job, fileURL: fileURL)
                } catch let error as TranscriptionError {
                    if case .streamingNotSupported = error {
                        Logger.warning("SSE not supported, falling back to regular transcription.", category: .transcription)
                        transcriptionText = try await performRegularTranscription(job: job, fileURL: fileURL)
                    } else {
                        throw error
                    }
                }
            } else {
                transcriptionText = try await performRegularTranscription(job: job, fileURL: fileURL)
            }
            
            let trimmed = transcriptionText.trimmingCharacters(in: .whitespacesAndNewlines)
            
            if trimmed.isEmpty {
                record.hasTranscription = true
                record.transcriptionText = ""
                updateState(for: job.recordID) { state in
                    state.transcriptionError = AppLanguage.localized("error.empty.transcription.received.please.try.again.with.a.different.model.or.check.your.audio.quality")
                }
            } else {
                record.hasTranscription = true
                record.transcriptionText = trimmed
                updateState(for: job.recordID) { state in
                    state.transcriptionError = nil
                }
            }
            
            try job.modelContext.save()

            if job.settings.enableSpeakerDiarization && job.settings.usesDefaultProvider {
                // Kick off diarization immediately after transcription so it stays in the same pipeline step.
                SpeakerDiarizationManager.shared.diarize(
                    record: record,
                    in: job.modelContext,
                    force: true
                )
            } else {
                SpeakerDiarizationManager.shared.clearDiarization(for: record, in: job.modelContext)
            }
            
            if automatic, !trimmed.isEmpty {
                enqueueSummarization(recordID: job.recordID, context: job.modelContext, settings: job.settings, automatic: true)
            }
        } catch let error as TranscriptionError {
            updateState(for: job.recordID) { state in
                state.transcriptionError = String(format: AppLanguage.localized("error.arg1"), error.localizedDescription)
            }
        } catch {
            updateState(for: job.recordID) { state in
                state.transcriptionError = String(format: AppLanguage.localized("error.arg1"), error.localizedDescription)
            }
        }
    }

    private func executeMockTranscription(
        _ job: ProcessingJob,
        record: Record,
        automatic: Bool
    ) async {
        do {
            try await UITestMockPipeline.sleepForProcessingStep()
            let transcriptionText: String
            #if DEBUG
            if let gate = ProcessInfo.processInfo.environment["VIBESCRIBE_UI_TYPED_PREVIEW_GATE"] {
                transcriptionText = try await mockTypedPreview(recordID: job.recordID, gate: URL(fileURLWithPath: gate))
            } else {
                transcriptionText = try mockTranscriptionText(job: job)
            }
            #else
            transcriptionText = try mockTranscriptionText(job: job)
            #endif
            let trimmed = transcriptionText.trimmingCharacters(in: .whitespacesAndNewlines)

            if trimmed.isEmpty {
                record.hasTranscription = true
                record.transcriptionText = ""
                updateState(for: job.recordID) { state in
                    state.transcriptionError = AppLanguage.localized(
                        "error.empty.transcription.received.please.try.again.with.a.different.model.or.check.your.audio.quality"
                    )
                }
            } else {
                record.hasTranscription = true
                record.transcriptionText = trimmed
                updateState(for: job.recordID) { state in
                    state.transcriptionError = nil
                }
            }

            try job.modelContext.save()

            if job.settings.enableSpeakerDiarization && job.settings.usesDefaultProvider {
                SpeakerDiarizationManager.shared.diarize(
                    record: record,
                    in: job.modelContext,
                    force: true
                )
            } else {
                SpeakerDiarizationManager.shared.clearDiarization(for: record, in: job.modelContext)
            }

            if automatic, !trimmed.isEmpty {
                enqueueSummarization(recordID: job.recordID, context: job.modelContext, settings: job.settings, automatic: true)
            }
        } catch {
            updateState(for: job.recordID) { state in
                state.transcriptionError = String(format: AppLanguage.localized("error.arg1"), error.localizedDescription)
            }
        }
    }

    private func performDefaultTranscription(fileURL: URL) async throws -> String {
        do {
            return try await DefaultTranscriptionManager.shared.transcribeAudio(at: fileURL)
        } catch let error as TranscriptionError {
            throw error
        } catch {
            throw TranscriptionError.processingFailed(error.localizedDescription)
        }
    }

    private func mockTranscriptionText(job: ProcessingJob) throws -> String {
        try UITestMockPipeline.transcriptionText(
            providerRawValue: job.settings.whisperProviderRawValue,
            model: job.settings.whisperModel
        )
    }

    #if DEBUG
    private func mockTypedPreview(recordID: UUID, gate: URL) async throws -> String {
        func waitForStage(_ stage: String) async throws {
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(20)
            while clock.now < deadline {
                if (try? String(contentsOf: gate, encoding: .utf8)) == stage { return }
                try await Task.sleep(for: .milliseconds(50))
            }
            throw UITestMockPipeline.MockPipelineError.transcriptionFailed("[MOCK_PREVIEW_GATE_TIMEOUT]")
        }

        var transcript = ""
        applyStreamingUpdate(.init(isPartial: true, text: "Walk", appendsVerbatim: true),
                             recordID: recordID, transcript: &transcript)
        try await waitForStage("second")
        applyStreamingUpdate(.init(isPartial: true, text: "er, hi", appendsVerbatim: true),
                             recordID: recordID, transcript: &transcript)
        try await waitForStage("final")
        applyStreamingUpdate(.init(isPartial: false, text: "Walker, hello."),
                             recordID: recordID, transcript: &transcript)
        return transcript
    }
    #endif

    private func attemptStreamingTranscription(job: ProcessingJob, fileURL: URL) async throws -> String {
        var accumulatedText = ""
        let settingsModel = job.settings.makeWhisperSettings()
        
        return try await withCheckedThrowingContinuation { continuation in
            let cancellable = WhisperTranscriptionManager.shared
                .transcribeAudioRealTime(audioURL: fileURL, settings: settingsModel)
                .receive(on: DispatchQueue.main)
                .sink(
                    receiveCompletion: { [weak self] completion in
                        guard let self else { return }
                        self.activeCancellables.removeValue(forKey: job.id)
                        self.updateState(for: job.recordID) { state in
                            state.isStreaming = false
                        }
                        
                        switch completion {
                        case .finished:
                            continuation.resume(returning: accumulatedText)
                        case .failure(let error):
                            continuation.resume(throwing: error)
                        }
                    },
                    receiveValue: { [weak self] update in
                        guard let self else { return }
                        self.applyStreamingUpdate(update, recordID: job.recordID, transcript: &accumulatedText)
                    }
                )
            
            activeCancellables[job.id] = cancellable
        }
    }
    
    private func performSpeechAnalyzerTranscription(fileURL: URL, locale: Locale?) async throws -> String {
        guard SpeechAnalyzerTranscriptionManager.shared.isSupported() else {
            throw TranscriptionError.featureUnavailable
        }
        return try await SpeechAnalyzerTranscriptionManager.shared.transcribeAudio(at: fileURL, locale: locale)
    }
    
    private func performRegularTranscription(job: ProcessingJob, fileURL: URL) async throws -> String {
        let fallbackBaseURL = job.settings.resolvedWhisperBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fallbackBaseURL.isEmpty else {
            throw TranscriptionError.processingFailed(
                AppLanguage.localized("remote.transcription.fallback.requires.a.configured.whisper.endpoint")
            )
        }

        guard APIURLBuilder.isValidBaseURL(fallbackBaseURL) else {
            throw TranscriptionError.processingFailed(
                String(format: AppLanguage.localized("whisper.endpoint.arg1.is.not.a.valid.base.url"), fallbackBaseURL)
            )
        }

        let settingsModel = job.settings.makeWhisperSettings()
        var didResume = false
        
        return try await withCheckedThrowingContinuation { continuation in
            let cancellable = WhisperTranscriptionManager.shared
                .transcribeAudio(audioURL: fileURL, settings: settingsModel, useStreaming: false)
                .receive(on: DispatchQueue.main)
                .sink(
                    receiveCompletion: { [weak self] completion in
                        guard let self else { return }
                        self.activeCancellables.removeValue(forKey: job.id)
                        
                        if didResume {
                            return
                        }
                        
                        switch completion {
                        case .finished:
                            // Nothing to do; value already delivered.
                            break
                        case .failure(let error):
                            didResume = true
                            continuation.resume(throwing: error)
                        }
                    },
                    receiveValue: { transcription in
                        guard !didResume else { return }
                        didResume = true
                        continuation.resume(returning: transcription)
                    }
                )
            
            activeCancellables[job.id] = cancellable
        }
    }
    
    private func applyStreamingUpdate(_ update: TranscriptionUpdate, recordID: UUID, transcript: inout String) {
        update.apply(to: &transcript)
        if update.appendsVerbatim {
            // Typed deltas are transport fragments, not complete words or display rows.
            let preview = String(transcript.suffix(180)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !preview.isEmpty else { return }
            updateState(for: recordID) { state in
                state.isStreaming = true
                state.streamingChunks = [preview]
            }
        } else {
            let cleanText = update.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanText.isEmpty {
                updateStreamingState(for: recordID, with: cleanText)
            }
        }
    }

    private func updateStreamingState(for recordID: UUID, with cleanText: String) {
        updateState(for: recordID) { state in
            state.isStreaming = true
            
            let words = cleanText.split(whereSeparator: \.isWhitespace)
            let chunk = words.suffix(12).joined(separator: " ")
            
            if !chunk.isEmpty, state.streamingChunks.last != chunk {
                state.streamingChunks.append(chunk)
                if state.streamingChunks.count > 10 {
                    state.streamingChunks.removeFirst()
                }
            }
        }
    }
    
    // MARK: - Summarization
    
    private func executeSummarization(_ job: ProcessingJob, automatic: Bool) async {
        guard let record = fetchRecord(id: job.recordID, in: job.modelContext) else {
            updateState(for: job.recordID) { state in
                state.summaryError = RecordProcessingError.recordNotFound.localizedDescription
            }
            return
        }

        if automatic {
            Logger.debug("Automatic summarization triggered for record \(record.name)", category: .llm)
        }
        
        guard
            let transcriptionText = record.transcriptionText,
            !transcriptionText.isEmpty
        else {
            updateState(for: job.recordID) { state in
                state.summaryError = AppLanguage.localized("transcription.text.is.required.before.summarizing")
            }
            return
        }
        
        let cleanText = extractCleanText(from: transcriptionText)
        
        guard !cleanText.isEmpty else {
            updateState(for: job.recordID) { state in
                state.summaryError = RecordProcessingError.emptyCleanText.localizedDescription
            }
            return
        }
        
        do {
            let summary = try await generateSummary(for: cleanText, job: job)
            let trimmedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
            
            guard !trimmedSummary.isEmpty else {
                throw RecordProcessingError.summaryEmpty
            }
            
            record.summaryText = trimmedSummary
            try job.modelContext.save()
            
            updateState(for: job.recordID) { state in
                state.summaryError = nil
            }
            
            if job.settings.autoGenerateTitleFromSummary {
                await maybeGenerateTitle(for: record, summary: trimmedSummary, job: job)
            }
        } catch {
            updateState(for: job.recordID) { state in
                let message = (error as? RecordProcessingError)?.localizedDescription ?? error.localizedDescription
                state.summaryError = String(format: AppLanguage.localized("error.arg1"), message)
            }
        }
    }
    
    private func generateSummary(for text: String, job: ProcessingJob) async throws -> String {
        if job.settings.useChunking && job.settings.chunkSize <= 0 {
            throw RecordProcessingError.invalidChunkSize
        }
        _ = try validatedSummaryURL(settings: job.settings)

        if UITestMockPipeline.isEnabled {
            try await UITestMockPipeline.sleepForProcessingStep()
            return try UITestMockPipeline.summaryText(model: job.settings.openAIModel, transcription: text)
        }

        guard job.settings.useChunking else {
            let prompt = job.settings.chunkPrompt.replacingOccurrences(of: "{transcription}", with: text)
            return try await callOpenAIAPI(prompt: prompt, settings: job.settings)
        }
        
        let chunks = TextChunker.chunkText(text, maxChunkSize: job.settings.chunkSize, forceChunking: false)
        var chunkSummaries: [String] = []
        
        for (index, chunk) in chunks.enumerated() {
            let prompt = job.settings.chunkPrompt.replacingOccurrences(of: "{transcription}", with: chunk)
            do {
                let summary = try await callOpenAIAPI(prompt: prompt, settings: job.settings)
                chunkSummaries.append(summary)
            } catch {
                throw RecordProcessingError.chunkFailed(index, error.localizedDescription)
            }
        }
        
        guard !chunkSummaries.isEmpty else {
            throw RecordProcessingError.summaryEmpty
        }
        
        if chunkSummaries.count == 1 {
            return chunkSummaries[0]
        }
        
        let combined = chunkSummaries.joined(separator: "\n\n")
        let prompt = job.settings.summaryPrompt.replacingOccurrences(of: "{transcription}", with: combined)
        return try await callOpenAIAPI(prompt: prompt, settings: job.settings)
    }
    
    private func maybeGenerateTitle(for record: Record, summary: String, job: ProcessingJob) async {
        // Mock pipeline tests preserve fixture names and must never dispatch real title requests.
        guard !UITestMockPipeline.isEnabled else { return }
        let prompt = job.settings.summaryTitlePrompt.replacingOccurrences(of: "{summary}", with: summary)
        
        do {
            let rawTitle = try await callOpenAIAPI(prompt: prompt, settings: job.settings)
            let sanitizedTitle = sanitizeGeneratedTitle(rawTitle)
            
            guard !sanitizedTitle.isEmpty else {
                Logger.error("Generated title is empty after sanitization; keeping existing name.", category: .llm)
                return
            }
            
            if record.name == sanitizedTitle {
                Logger.info("Generated title matches existing name; no update needed.", category: .llm)
                return
            }
            
            record.name = sanitizedTitle
            try job.modelContext.save()
            Logger.info("Auto-generated title saved.", category: .llm)
        } catch {
            Logger.error("Failed to generate title from summary: \(error.localizedDescription)", category: .llm)
        }
    }
    
    // MARK: - OpenAI Compatible Calls
    
    private func validatedSummaryURL(settings: SettingsSnapshot) throws -> URL {
        let baseURL = settings.openAIBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !settings.openAIModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let base = URL(string: baseURL),
              let scheme = base.scheme?.lowercased(),
              ["http", "https"].contains(scheme),
              let host = base.host, !host.isEmpty,
              let url = APIURLBuilder.buildURL(baseURL: baseURL, endpoint: "chat/completions") else {
            throw RecordProcessingError.summaryNotConfigured
        }
        return url
    }

    private func callOpenAIAPI(prompt: String, settings: SettingsSnapshot) async throws -> String {
        let url = try validatedSummaryURL(settings: settings)
        
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 0
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        
        if !settings.openAIAPIKey.isEmpty {
            let cleanAPIKey = SecurityUtils.sanitizeAPIKey(settings.openAIAPIKey)
            request.setValue("Bearer \(cleanAPIKey)", forHTTPHeaderField: "Authorization")
            Logger.debug("Using LLM API key \(SecurityUtils.maskAPIKey(cleanAPIKey))", category: .llm)
        } else {
            Logger.debug("No API key provided for LLM request.", category: .llm)
        }
        
        let body: [String: Any] = [
            "model": settings.openAIModel,
            "messages": [
                ["role": "user", "content": prompt]
            ]
        ]
        
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        
        Logger.info("🤖 Sending LLM request to \(url.absoluteString)", category: .llm)
        Logger.info("📜 Prompt length: \(prompt.count) characters", category: .llm)
        
        let (data, response) = try await URLSession.shared.data(for: request)
        
        guard let httpResponse = response as? HTTPURLResponse else {
            throw RecordProcessingError.invalidResponse
        }
        
        guard 200...299 ~= httpResponse.statusCode else {
            throw RecordProcessingError.openAIHTTPError(httpResponse.statusCode)
        }
        
        let jsonObject = try JSONSerialization.jsonObject(with: data)
        
        guard
            let json = jsonObject as? [String: Any],
            let choices = json["choices"] as? [[String: Any]],
            let firstChoice = choices.first,
            let message = firstChoice["message"] as? [String: Any],
            let content = message["content"] as? String
        else {
            Logger.error("Unexpected LLM response format.", category: .llm)
            throw RecordProcessingError.invalidResponse
        }
        
        Logger.info("✅ LLM response received (\(content.count) characters)", category: .llm)
        
        if let usage = json["usage"] as? [String: Any] {
            let promptTokens = usage["prompt_tokens"] as? Int ?? 0
            let completionTokens = usage["completion_tokens"] as? Int ?? 0
            let totalTokens = usage["total_tokens"] as? Int ?? 0
            Logger.info("📈 Token usage — Prompt: \(promptTokens), Completion: \(completionTokens), Total: \(totalTokens)", category: .llm)
        }
        
        return content
    }
    
    private func sanitizeGeneratedTitle(_ rawTitle: String) -> String {
        let quotesCharacterSet = CharacterSet(charactersIn: "\"'“”‘’`")
        let punctuationAndWhitespace = CharacterSet.punctuationCharacters.union(.whitespacesAndNewlines)
        
        var cleaned = rawTitle
            .components(separatedBy: quotesCharacterSet)
            .joined()
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
        
        cleaned = cleaned.trimmingCharacters(in: punctuationAndWhitespace)
        
        if cleaned.lowercased().hasPrefix("title:") {
            let index = cleaned.index(cleaned.startIndex, offsetBy: 6)
            cleaned = String(cleaned[index...]).trimmingCharacters(in: punctuationAndWhitespace)
        } else if cleaned.lowercased().hasPrefix("heading:") {
            let index = cleaned.index(cleaned.startIndex, offsetBy: 8)
            cleaned = String(cleaned[index...]).trimmingCharacters(in: punctuationAndWhitespace)
        }
        
        let words = cleaned
            .split(whereSeparator: { $0.isWhitespace })
            .prefix(5)
        
        return words.joined(separator: " ").trimmingCharacters(in: punctuationAndWhitespace)
    }
    
    // MARK: - Helpers
    
    private func updateState(for recordID: UUID, mutate: (inout RecordProcessingState) -> Void) {
        var state = recordStates[recordID] ?? RecordProcessingState()
        mutate(&state)
        recordStates[recordID] = state
    }
    
    private func fetchRecord(id: UUID, in context: ModelContext) -> Record? {
        let descriptor = FetchDescriptor<Record>(predicate: #Predicate { $0.id == id })
        return try? context.fetch(descriptor).first
    }
    
    /// Extracts clean text from transcription, handling SRT format if present
    private func extractCleanText(from transcriptionText: String) -> String {
        if transcriptionText.contains("-->"), transcriptionText.contains("\n\n") {
            return WhisperTranscriptionManager.shared.extractTextFromSRT(transcriptionText)
        }
        return transcriptionText.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
