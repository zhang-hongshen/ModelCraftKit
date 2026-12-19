//
//  STTService.swift
//  ModelCraft
//
//  Created by Hongshen on 6/4/26.
//

import Observation
import Foundation

import MLXAudioSTT
import MLXAudioCore
import MLX
import HuggingFace

public enum STTError: Error, LocalizedError, Equatable, Sendable {
    case microphonePermissionDenied
    case unavailableInputDevice
    case alreadyRecording

    public var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied:
            "Microphone access is required for recording. Please grant access in System Settings > Privacy & Security > Microphone."
        case .unavailableInputDevice:
            "No audio input device is available for recording."
        case .alreadyRecording:
            "Recording is already in progress."
        }
    }
}

@MainActor
@Observable
public final class STTService {

    public enum State: Equatable, Sendable {
        case idle
        case loading
        case recording
        /// Recording stopped and the remaining audio is being transcribed.
        case transcribing
    }

    private enum SessionSignal {
        case stop
        case cancel
    }

    public private(set) var state: State = .idle
    /// Read by the waveform at its display cadence; metering never gates capture.
    public var level: Float { recorder.level }

    /// Optional callback for observing state transitions in non-SwiftUI hosts such as a CLI.
    @ObservationIgnored
    public var onStateChange: (@MainActor (State) -> Void)?

    private let recognizer = VoiceRecognizer()
    private let recorder = AudioRecorder()
    @ObservationIgnored private var activeSessionID: UInt64 = 0
    @ObservationIgnored private var signal: SessionSignal?
    @ObservationIgnored private var waitContinuation: CheckedContinuation<SessionSignal, Never>?
    @ObservationIgnored private var activeTranscription: Task<String, Error>?

    public init() {}

    /// Loads a Qwen3-ASR model from the system cache, downloading it there when absent.
    public nonisolated static func loadModel(id: String) async throws -> Qwen3ASRModel {
        try await HubCache.system.loadModel(
            id: id,
            matching: ["*.safetensors", "*.json", "*.txt"],
            using: Qwen3ASRModel.fromModelDirectory)
    }

    /// Preloads the speech recognition model into memory, downloading it into the system cache when absent.
    public func prepare() async throws {
        try await recognizer.prepare()
    }

    /// Releases the cached speech recognition model from memory.
    public func unload() async {
        await recognizer.unload()
    }

    // MARK: - Recording

    /// Records until `stop()` is called, then transcribes the captured audio locally.
    ///
    /// Verifies microphone authorization before starting capture and throws
    /// ``STTError/microphonePermissionDenied`` if access is denied.
    public func record() async throws -> String {
        guard state == .idle else {
            throw STTError.alreadyRecording
        }
        activeSessionID &+= 1
        let sessionID = activeSessionID
        signal = nil
        setState(.loading)
        defer {
            if let continuation = waitContinuation {
                waitContinuation = nil
                continuation.resume(returning: .cancel)
            }
            activeTranscription = nil
            signal = nil
            recorder.stop()
            setState(.idle)
        }

        try checkNotCancelled()
        if signal == .stop { return "" }

        try await AudioRecorder.requestMicrophoneAccess()
        try checkNotCancelled()
        if signal == .stop { return "" }

        try await recorder.start()
        try checkNotCancelled()

        if signal != .stop {
            setState(.recording)
            let outcome = await waitForStopOrCancel(sessionID: sessionID)
            if outcome == .cancel {
                throw CancellationError()
            }
            try checkNotCancelled()
        }

        // Freeze capture before inference so transcription never includes later speech.
        let samples = await recorder.finish()
        try checkNotCancelled()
        guard !samples.isEmpty else { return "" }

        setState(.transcribing)
        let transcriptionTask = Task { [recognizer] in
            try await recognizer.transcribe(samples)
        }
        activeTranscription = transcriptionTask
        let text = try await withTaskCancellationHandler {
            try await transcriptionTask.value
        } onCancel: {
            transcriptionTask.cancel()
        }
        try checkNotCancelled()
        return text
    }

    public func stop() {
        guard state == .loading || state == .recording else { return }
        deliver(.stop, for: activeSessionID)
    }

    /// Releases the microphone immediately and cancels any active recording or transcription.
    public func cancel() {
        recorder.stop()
        activeTranscription?.cancel()
        guard state != .idle else { return }
        deliver(.cancel, for: activeSessionID)
    }

    private func setState(_ newState: State) {
        guard state != newState else { return }
        state = newState
        onStateChange?(newState)
    }

    private func checkNotCancelled() throws {
        if signal == .cancel {
            throw CancellationError()
        }
        try Task.checkCancellation()
    }

    private func waitForStopOrCancel(sessionID: UInt64) async -> SessionSignal {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if let signal {
                    continuation.resume(returning: signal)
                } else if Task.isCancelled {
                    self.signal = .cancel
                    continuation.resume(returning: .cancel)
                } else {
                    waitContinuation = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.deliver(.cancel, for: sessionID)
            }
        }
    }

    private func deliver(_ incoming: SessionSignal, for sessionID: UInt64) {
        guard activeSessionID == sessionID else { return }
        if signal == nil || incoming == .cancel {
            signal = incoming
        }
        if let continuation = waitContinuation {
            waitContinuation = nil
            continuation.resume(returning: signal ?? incoming)
        }
    }
}

/// Owns the cached ASR runtime and keeps synchronous MLX inference off the main actor.
private actor VoiceRecognizer {
    private var model: WhisperModel?
    private var loadingTask: Task<Void, Error>?
    private var loadingID: UUID?
    private var loadingWaiters: Set<UUID> = []

    func prepare() async throws {
        _ = try await loadModel()
    }

    func unload() {
        loadingTask?.cancel()
        loadingTask = nil
        loadingID = nil
        loadingWaiters.removeAll()
        model = nil
        Memory.clearCache()
    }

    func transcribe(_ samples: [Float]) async throws -> String {
        try Task.checkCancellation()
        let recognizer = try await loadModel()
        try Task.checkCancellation()
        var parts: [String] = []
        let windowSize = Int(AudioRecorder.sampleRate * 30)
        for start in stride(from: 0, to: samples.count, by: windowSize) {
            try Task.checkCancellation()
            let audio = MLXArray(Array(samples[start..<min(start + windowSize, samples.count)]))
            let output = recognizer.generate(
                audio: audio,
                generationParameters: STTGenerateParameters(
                    maxTokens: recognizer.defaultGenerationParameters.maxTokens,
                    temperature: 0, topP: 1,
                    chunkDuration: 30))
            try Task.checkCancellation()
            let text = output.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { parts.append(text) }
        }
        return parts.joined(separator: " ")
    }

    private func loadModel() async throws -> WhisperModel {
        if let model { return model }
        let task: Task<Void, Error>
        let loadID: UUID
        if let existing = loadingTask, let existingID = loadingID {
            task = existing
            loadID = existingID
        } else {
            let newID = UUID()
            let created = Task {
                let loaded = try await HubCache.system.loadModel(
                    id: "mlx-community/whisper-large-v3-turbo-4bit",
                    matching: ["*.safetensors", "*.json", "*.txt", "*.model"],
                    using: Self.loadWhisper)
                self.storeLoadedModel(loaded, for: newID)
            }
            loadingTask = created
            loadingID = newID
            task = created
            loadID = newID
        }

        let waiterID = UUID()
        loadingWaiters.insert(waiterID)
        do {
            try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                Task { await self.cancelWaiter(waiterID, for: loadID) }
            }
            finishWaiter(waiterID, for: loadID)
            guard let model else { throw CancellationError() }
            return model
        } catch {
            finishWaiter(waiterID, for: loadID)
            throw error
        }
    }

    private func storeLoadedModel(_ loaded: WhisperModel, for loadID: UUID) {
        guard loadingID == loadID else { return }
        model = loaded
    }

    private func finishWaiter(_ waiterID: UUID, for loadID: UUID) {
        guard loadingID == loadID else { return }
        loadingWaiters.remove(waiterID)
        if loadingWaiters.isEmpty {
            loadingTask = nil
            loadingID = nil
        }
    }

    private func cancelWaiter(_ waiterID: UUID, for loadID: UUID) {
        guard loadingID == loadID else { return }
        loadingWaiters.remove(waiterID)
        if loadingWaiters.isEmpty {
            let task = loadingTask
            loadingTask = nil
            loadingID = nil
            task?.cancel()
        }
    }

    private static func loadWhisper(from directory: URL) async throws -> WhisperModel {
        let files = FileManager.default
        if files.fileExists(atPath: directory.appendingPathComponent("tokenizer.json").path) {
            return try await WhisperModel.fromDirectory(directory)
        }

        // Install tokenizer.json last: its presence marks a complete asset merge.
        let tokenizerFiles = [
            "tokenizer_config.json", "special_tokens_map.json", "added_tokens.json",
            "vocab.json", "merges.txt", "normalizer.json", "generation_config.json",
            "tokenizer.json",
        ]
        let tokenizerID = "openai/whisper-large-v3"
        let cached = HubCache.system.cachedModelDirectory(id: tokenizerID)
        let client = HubClient(cache: nil)
        for name in tokenizerFiles {
            try Task.checkCancellation()
            let target = directory.appendingPathComponent(name)
            guard !files.fileExists(atPath: target.path) else { continue }
            if let source = cached?.appendingPathComponent(name),
               files.fileExists(atPath: source.path) {
                try files.copyItem(at: source, to: target)
            } else {
                _ = try await client.downloadFile(
                    at: name, from: "openai/whisper-large-v3", to: target)
            }
        }
        try Task.checkCancellation()
        return try await WhisperModel.fromDirectory(directory)
    }
}
