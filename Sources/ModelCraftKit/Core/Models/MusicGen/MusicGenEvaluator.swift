//
//  MusicGenEvaluator.swift
//  ModelCraft
//
//  Created by Hongshen on 28/5/26.
//

import Foundation
import MLX


actor MusicGenEvaluator {
    private enum LoadState {
        case idle
        case loading(Task<Void, Error>)
        case loaded(MusicGen)
    }

    nonisolated let configuration: MusicGenConfiguration
    private let conserveMemory: Bool
    private var loadState = LoadState.idle

    init(configuration: MusicGenConfiguration = .small) {
        self.configuration = configuration
        self.conserveMemory = Memory.memoryLimit < 8 * 1024 * 1024 * 1024
    }

    func generate(prompt: String, outputURL: URL) async throws {
        try Task.checkCancellation()
        let model = try await load()
        try Task.checkCancellation()
        var parameters = configuration.defaultParameters()
        parameters.prompt = prompt
        let audio = try model.generate(parameters)
        try Task.checkCancellation()
        try MusicGenIO.saveAudio(
            to: outputURL,
            audio: audio,
            samplingRate: configuration.audioEncoderParameters.samplingRate)
        try Task.checkCancellation()
    }

    private func load() async throws -> MusicGen {
        try Task.checkCancellation()
        switch loadState {
        case .idle:
            let configuration = self.configuration
            let task = Task<Void, Error> {
                try await configuration.download()
                try Task.checkCancellation()
            }

            loadState = .loading(task)
            do {
                try await waitForDownload(task)
                let model = try MusicGen(configuration: configuration)
                if !conserveMemory {
                    try model.ensureLoaded()
                }
                try Task.checkCancellation()
                loadState = conserveMemory ? .idle : .loaded(model)
                return model
            } catch {
                loadState = .idle
                throw error
            }
        case .loading(let task):
            do {
                try await waitForDownload(task)
                if case .loaded(let model) = loadState {
                    return model
                }
                let model = try MusicGen(configuration: configuration)
                if !conserveMemory {
                    try model.ensureLoaded()
                }
                try Task.checkCancellation()
                loadState = conserveMemory ? .idle : .loaded(model)
                return model
            } catch {
                loadState = .idle
                throw error
            }
        case .loaded(let model):
            return model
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
}
