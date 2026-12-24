//
//  LTXVideoEvaluator.swift
//  ModelCraft
//
//  Created by Hongshen on 28/8/26.
//

//
//  LTXVideoEvaluator.swift
//  ModelCraft
//

import Foundation

import MLX

actor LTXVideoEvaluator {
    private enum State {
        case unloaded
        case loading(Task<Void, Error>)
        case loaded(LTXVideo)
    }

    nonisolated let configuration: LTXVideoConfiguration
    nonisolated let runtimeProfile: LTXVideoRuntimeProfile
    private var state: State = .unloaded

    init(
        configuration: LTXVideoConfiguration = .ltxv2BDistilled,
        runtimeProfile: LTXVideoRuntimeProfile = .deviceDefault
    ) {
        self.configuration = configuration
        self.runtimeProfile = runtimeProfile
    }

    func evict() {
        cleanup()
    }

    func generate(
        prompt: String,
        ratio: LTXVideoAspectRatio,
        resolution: LTXVideoResolution,
        duration: Int,
        seed: UInt64? = nil,
        outputPath: URL,
        progress: LTXVideoProgressHandler = { _ in }
    ) async throws -> Double {
        try Task.checkCancellation()
        await progress(.preparing)
        try Task.checkCancellation()
        do {
            let model = try await load()
            try Task.checkCancellation()
            var parameters = model.configuration.makeParameters(
                prompt, ratio, resolution, duration)
            parameters.seed = seed
            let frames = try await model.generate(parameters, progress: progress)
            try Task.checkCancellation()
            await progress(.writing)
            try Task.checkCancellation()
            return try await LTXVideoIO.saveVideo(
                frames: frames,
                fps: LTXVideoEvaluateParameters.frameRate,
                outputPath: outputPath)
        } catch {
            cleanup()
            throw error
        }
    }

    private func load() async throws -> LTXVideo {
        try Task.checkCancellation()
        switch state {
        case .loaded(let model):
            return model
        case .loading(let task):
            do {
                try await waitForDownload(task)
                if case .loaded(let model) = state {
                    return model
                }
                let model = LTXVideo(configuration: configuration, runtimeProfile: runtimeProfile)
                state = .loaded(model)
                return model
            } catch {
                state = .unloaded
                throw error
            }
        case .unloaded:
            let configuration = self.configuration
            let task = Task<Void, Error> {
                try await configuration.download()
                try Task.checkCancellation()
            }
            state = .loading(task)
            do {
                try await waitForDownload(task)
                let model = LTXVideo(configuration: configuration, runtimeProfile: runtimeProfile)
                state = .loaded(model)
                return model
            } catch {
                state = .unloaded
                throw error
            }
        }
    }

    private func waitForDownload(_ task: Task<Void, Error>) async throws {
        try await withTaskCancellationHandler {
            try await task.value
            try Task.checkCancellation()
        } onCancel: {
            task.cancel()
        }
    }

    private func cleanup() {
        if case .loaded(let model) = state {
            model.cleanup()
        }
        state = .unloaded
        Memory.clearCache()
    }
}
