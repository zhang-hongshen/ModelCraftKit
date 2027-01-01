//
//  LMService.swift
//  ModelCraft
//
//  Created by Hongshen on 23/2/26.
//

import CoreImage
import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif
import UniformTypeIdentifiers

import MLX
import MLXLLM
import MLXLMCommon
import HuggingFace
import Tokenizers

/// A service class that manages machine learning models for text and vision-language tasks.
/// This class handles model loading, caching, and text generation using various LLM and VLM models.
// Mutable state (promptCache, inferenceCount) is NSLock-protected; modelCache uses thread-safe NSCache.
public final class LMService: @unchecked Sendable {
    
    public static let shared = LMService()

    private let deepSeekFlashEvaluator = DeepSeekFlashEvaluator()

    /// The KV cache the last text-only request left, with the prompt tokens it starts with.
    /// Transferred exclusively via `promptCacheLock` and only returned after generation finishes.
    private struct PromptCache: @unchecked Sendable {
        let modelID: String
        let tokenIDs: [Int]
        let cache: [KVCache]
    }

    /// Taken by the request that resumes it, so a concurrent request starts from a fresh cache.
    private var promptCache: PromptCache?
    private let promptCacheLock = NSLock()
    private let inferenceLock = NSLock()
    private var inferenceCount = 0

    var hasForegroundWork: Bool { inferenceLock.withLock { inferenceCount > 0 } }

    private func beginInference() { inferenceLock.withLock { inferenceCount += 1 } }
    private func endInference() { inferenceLock.withLock { inferenceCount -= 1 } }
    
    /// Cache to store loaded model containers to avoid reloading.
    private let modelCache: NSCache<NSString, ModelContainer> = {
        let cache = NSCache<NSString, ModelContainer>()
        cache.countLimit = 5
        return cache
    }()
    
    private func load(
        hub: HubCache = .default, model: LocalModel
    ) async throws -> (container: ModelContainer, cacheKey: String) {
        let snapshot = hub.cachedModelDirectory(id: model.id)
        let adapter = snapshot.flatMap { ModelEvolution.activeAdapter(modelID: model.id, snapshot: $0) }
        let cacheKey = cacheKey(modelID: model.id, snapshot: snapshot, adapter: adapter)
        if let container = modelCache.object(forKey: cacheKey as NSString) {
            return (container, cacheKey)
        }
        let container: ModelContainer
        if let adapter, let snapshot {
            container = try await LLMModelFactory.shared.loadContainer(
                from: snapshot, using: TransformersTokenizerLoader())
            try await container.perform { context in
                try LoRAContainer.from(directory: adapter).load(into: context.model)
            }
        } else {
            do {
                container = try await loadModelContainer(
                    from: hub.modelDirectory(id: model.id), using: TransformersTokenizerLoader())
            } catch {
                try Task.checkCancellation()
                container = try await loadModelContainer(
                    from: hub, using: TransformersTokenizerLoader(), configuration: .init(id: model.id))
            }
        }

        modelCache.setObject(container, forKey: cacheKey as NSString)
        return (container, cacheKey)
    }

    private func cacheKey(modelID: String, snapshot: URL?, adapter: URL?) -> String {
        [modelID, snapshot?.path ?? "", adapter?.lastPathComponent ?? ""].joined(separator: "\n")
    }

    func invalidateEvolutionCaches(modelID: String, snapshot: URL, previous: UUID?) {
        let previousKey = [modelID, snapshot.path, previous?.uuidString ?? ""].joined(separator: "\n")
        modelCache.removeObject(forKey: previousKey as NSString)
        promptCacheLock.withLock {
            if promptCache?.modelID == previousKey { promptCache = nil }
        }
    }

    private func takePromptCache(modelID: String) -> PromptCache? {
        promptCacheLock.withLock {
            defer { promptCache = nil }
            return promptCache?.modelID == modelID ? promptCache : nil
        }
    }

    private func returnPromptCache(_ cache: PromptCache) {
        promptCacheLock.withLock {
            promptCache = cache
        }
    }

    private func isDeepSeekFlash(_ model: LocalModel) -> Bool {
        model.id == DeepSeekFlashEvaluator.repositoryID
    }

    public func tokenCount(
        model: LocalModel,
        messages: sending [MLXLMCommon.Chat.Message],
        tools: [ToolSpec] = []
    ) async throws -> Int {
        if isDeepSeekFlash(model) {
            return try await deepSeekFlashEvaluator.tokenCount(
                messages: messages,
                tools: tools)
        }

        return try await prepare(model: model, messages: messages, tools: tools).tokenCount
    }

    /// Counts the tokens of each text on its own, without model-template formatting. Uses the
    /// loaded model's tokenizer when there is one; otherwise loads only the tokenizer.
    public func tokenCounts(model: LocalModel, texts: [String], hub: HubCache = .default) async throws -> [Int] {
        if isDeepSeekFlash(model) {
            return try await deepSeekFlashEvaluator.tokenCounts(texts: texts)
        }

        let snapshot = try hub.modelDirectory(id: model.id)
        let adapter = ModelEvolution.activeAdapter(modelID: model.id, snapshot: snapshot)
        let key = cacheKey(modelID: model.id, snapshot: snapshot, adapter: adapter)
        if let container = modelCache.object(forKey: key as NSString) {
            return await container.perform { context in
                texts.map { context.tokenizer.encode(text: $0, addSpecialTokens: false).count }
            }
        }
        let tokenizer = try await TransformersTokenizerLoader().load(from: snapshot)
        return texts.map { tokenizer.encode(text: $0, addSpecialTokens: false).count }
    }

    public struct PreparedInput {
        fileprivate enum Storage {
            case mlx(modelID: String, container: ModelContainer, input: LMInput)
            case deepSeekFlash(DeepSeekFlash, DeepSeekFlashPreparedInput)
        }

        fileprivate let storage: Storage

        public var tokenCount: Int {
            switch storage {
            case .mlx(_, _, let input): input.text.tokens.size
            case .deepSeekFlash(_, let input): input.tokenIDs.count
            }
        }
    }

    public func prepare(
        model: LocalModel,
        messages: sending [MLXLMCommon.Chat.Message],
        tools: [ToolSpec]
    ) async throws -> PreparedInput {
        beginInference()
        defer { endInference() }
        await ModelEvolution.shared.yieldToForeground()
        try Task.checkCancellation()
        if isDeepSeekFlash(model) {
            let (runtime, input) = try await deepSeekFlashEvaluator.prepare(
                messages: messages, tools: tools,
                maximumSequenceLength: min(model.contextWindow, 65_536))
            return PreparedInput(storage: .deepSeekFlash(runtime, input))
        }
        let (container, cacheKey) = try await load(model: model)
        let input = try await container.prepare(input: UserInput(
            chat: messages,
            processing: .init(resize: .init(width: 1024, height: 1024)),
            tools: tools))
        return PreparedInput(storage: .mlx(modelID: cacheKey, container: container, input: input))
    }

    public func generate(
        input: PreparedInput,
        maxTokens: Int? = nil,
        reusesPromptCache: Bool = true
    ) async throws -> AsyncThrowingStream<Generation, Error> {
        beginInference()
        do {
            await ModelEvolution.shared.yieldToForeground()
            try Task.checkCancellation()
            switch input.storage {
            case .deepSeekFlash(let model, let prepared):
                return trackInference(deepSeekFlashEvaluator.generate(
                    model: model, input: prepared, maximumNewTokens: maxTokens,
                    temperature: 0.7, reusesPromptCache: reusesPromptCache))
            case .mlx(let modelID, let container, let prepared):
                return trackInference(try await generate(
                    modelID: modelID, container: container, input: prepared,
                    reusesPromptCache: reusesPromptCache))
            }
        } catch {
            endInference()
            throw error
        }
    }

    private func generate(
        modelID: String, container: ModelContainer, input: LMInput, reusesPromptCache: Bool
    ) async throws -> AsyncStream<Generation> {
        try await container.perform(nonSendable: input) { context, lmInput in
            let parameters = GenerateParameters(temperature: 0.7)
            // Media and explicit masks are anchored to a pass from the first token, and vision
            // models carry per-call state, so only text-only language models resume a cache.
            guard reusesPromptCache, context.model is LLMModel,
                  lmInput.image == nil, lmInput.video == nil, lmInput.audio == nil,
                  lmInput.text.mask == nil
            else {
                return try MLXLMCommon.generate(
                    input: lmInput, parameters: parameters, context: context)
            }

            let tokens = lmInput.text.tokens.flattened().asType(.int32)
            let tokenIDs = tokens.asArray(Int32.self).map(Int.init)
            var cache = try context.model.newCache(parameters: parameters)
            var input = lmInput
            if let reused = takePromptCache(modelID: modelID),
               let offset = reused.cache.first?.offset
            {
                let sharedCount = min(
                    zip(reused.tokenIDs, tokenIDs).prefix { $0 == $1 }.count,
                    offset,
                    tokenIDs.count - 1)
                let trimCount = offset - sharedCount
                if sharedCount > 0,
                   trimPromptCache(reused.cache, numTokens: trimCount) == trimCount
                {
                    cache = reused.cache
                    input = LMInput(tokens: tokens[sharedCount...])
                }
            }

            let iterator = try TokenIterator(
                input: input, model: context.model, cache: cache, parameters: parameters)
            let (stream, task) = generateTask(
                promptTokenCount: tokenIDs.count,
                modelConfiguration: context.configuration,
                tokenizer: context.tokenizer,
                iterator: iterator,
                toolCallPolicy: parameters.toolCallPolicy)
            // The cache holds the prompt followed by the reply; the reply is not kept as reusable
            // because the next prompt renders it again from the persisted message.
            let reusableCache = PromptCache(
                modelID: modelID, tokenIDs: tokenIDs, cache: cache)
            Task {
                await task.value
                self.returnPromptCache(reusableCache)
            }
            return stream
        }
    }

    private func trackInference<S: AsyncSequence & Sendable>(_ stream: S) -> AsyncThrowingStream<Generation, Error>
    where S.Element == Generation, S.AsyncIterator: SendableMetatype {
        AsyncThrowingStream { continuation in
            let task = Task {
                defer { endInference() }
                do {
                    for try await value in stream {
                        try Task.checkCancellation()
                        continuation.yield(value)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Generates text based on the provided messages using the specified model.
    /// - Parameters:
    ///   - model: The language model to use for generation
    ///   - messages: Array of thread messages including user, assistant, and system messages
    ///   - tools: Array of available tools
    /// - Returns: A String of generated text tokens
    /// - Throws: Errors that might occur during generation
    public func generate(
        model: LocalModel,
        messages: sending [MLXLMCommon.Chat.Message],
        tools: [ToolSpec] = [],
        maxTokens: Int? = nil
    ) async throws -> String {
        var output = ""
        // One-off requests such as titles and summaries would only evict the conversation's cache.
        let input = try await prepare(model: model, messages: messages, tools: tools)
        for try await segment in try await generate(
            input: input,
            maxTokens: maxTokens,
            reusesPromptCache: false) {
            try Task.checkCancellation()
            if let chunk = segment.chunk {
                output.append(chunk)
            }
        }
        try Task.checkCancellation()
        // Callers use the answer only, so leading model reasoning is dropped.
        let answer = output.drop { $0.isWhitespace }
        if answer.hasPrefix("<think>"), let end = answer.range(of: "</think>") {
            return answer[end.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return output
    }
    
    /// Generates a short auxiliary text, such as a thread title or compaction summary.
    /// Apple's on-device model answers when the system offers it; otherwise, or when it
    /// rejects the prompt (context size, language, guardrails), `model` generates it.
    public func generateAuxiliary(
        model: LocalModel,
        messages: [Message],
        isolation: isolated (any Actor)? = #isolation
    ) async throws -> String {
#if canImport(FoundationModels)
        let instructions = messages
            .filter { $0.role == .system }
            .map(\.content)
            .joined(separator: "\n\n")
        let prompt = messages
            .filter { $0.role != .system }
            .map(\.content)
            .joined(separator: "\n\n")
#endif
        let chatMessages = protocolMessages(messages)
#if canImport(FoundationModels)
        if #available(macOS 26.0, *), SystemLanguageModel.default.isAvailable {
            do {
                return try await generateOnDevice(instructions: instructions, prompt: prompt)
            } catch {
                try Task.checkCancellation()
            }
        }
#endif
        return try await generate(
            model: model,
            messages: chatMessages)
    }

#if canImport(FoundationModels)
    @available(macOS 26.0, *)
    private func generateOnDevice(instructions: String, prompt: String) async throws -> String {
        let session = LanguageModelSession(instructions: instructions)
        let response = try await session.respond(
            to: prompt,
            options: GenerationOptions(temperature: 0.7))
        return response.content.trimmingCharacters(in: .whitespacesAndNewlines)
    }
#endif

    public init() {
    }
    
}

extension LMService {

    public func protocolMessages(_ messages: [Message]) -> sending [MLXLMCommon.Chat.Message] {
        var protocolMessages: [MLXLMCommon.Chat.Message] = []
        for message in messages {
            guard !message.isStandaloneGenerationGroup else { continue }
            let role = chatRole(for: message.role)
            let content = message.content
            let files = message.files
            let toolCall = message.toolCall
            var imageDatas: [Data] = []
            var resourceLinks: [(url: URL, mimeType: String?)] = []
            for block in message.toolCallResult?.content ?? [] {
                switch block {
                case .image(let image):
                    if let data = Data(base64Encoded: image.data) {
                        imageDatas.append(data)
                    }
                case .resourceLink(let link):
                    resourceLinks.append((link.url, link.mimeType))
                default:
                    break
                }
            }
            append(
                role: role,
                content: content,
                files: files,
                toolCall: toolCall,
                imageDatas: imageDatas,
                resourceLinks: resourceLinks,
                to: &protocolMessages)
        }
        return protocolMessages
    }

    /// Appends the protocol form of a persisted message. A tool message is preceded by the
    /// assistant tool call that produced it, attached to the preceding assistant text when
    /// there is one, so model templates can pair the result with its call. Images and videos
    /// in the tool result are attached to the tool message so the model can see them.
    public func append(_ message: Message, to messages: inout [MLXLMCommon.Chat.Message]) {
        guard !message.isStandaloneGenerationGroup else { return }
        let role = chatRole(for: message.role)
        var imageDatas: [Data] = []
        var resourceLinks: [(url: URL, mimeType: String?)] = []
        for block in message.toolCallResult?.content ?? [] {
            switch block {
            case .image(let image):
                if let data = Data(base64Encoded: image.data) {
                    imageDatas.append(data)
                }
            case .resourceLink(let link):
                resourceLinks.append((link.url, link.mimeType))
            default:
                break
            }
        }
        append(
            role: role,
            content: message.content,
            files: message.files,
            toolCall: message.toolCall,
            imageDatas: imageDatas,
            resourceLinks: resourceLinks,
            to: &messages)
    }

    private func append(
        role: MLXLMCommon.Chat.Message.Role,
        content: String,
        files: [URL],
        toolCall: ToolCall?,
        imageDatas: [Data],
        resourceLinks: [(url: URL, mimeType: String?)],
        to messages: inout [MLXLMCommon.Chat.Message]
    ) {
        guard role == .tool, let toolCall else {
            let message = makeChatMessage(role: role, content: content, files: files)
            // Steering before the first token can leave consecutive user messages.
            // Keep the original events separate in storage, but satisfy alternating templates.
            if role == .user, messages.last?.role == .user {
                let index = messages.count - 1
                messages[index].content += "\n\n" + message.content
                messages[index].images.append(contentsOf: message.images)
                messages[index].videos.append(contentsOf: message.videos)
            } else {
                messages.append(message)
            }
            return
        }
        if let last = messages.last, last.role == .assistant, last.tool == nil {
            messages[messages.count - 1].tool = .calls([toolCall])
        } else {
            messages.append(.assistant("", toolCalls: [toolCall]))
        }
        var toolMessage = MLXLMCommon.Chat.Message.tool(
            content, id: toolCall.id, name: toolCall.function.name)
        for data in imageDatas {
            if let ciImage = CIImage(data: data) {
                toolMessage.images.append(.ciImage(ciImage))
            }
        }
        for link in resourceLinks {
            guard let type = link.mimeType.flatMap({ UTType(mimeType: $0) }) else { continue }
            if type.conforms(to: .image) {
                toolMessage.images.append(.url(link.url))
            } else if type.conforms(to: .movie) {
                toolMessage.videos.append(.url(link.url))
            }
        }
        messages.append(toolMessage)
    }

    public func toMessage(_ message: Message) -> sending MLXLMCommon.Chat.Message {
        makeChatMessage(
            role: chatRole(for: message.role),
            content: message.content,
            files: message.files)
    }

    private func chatRole(for role: MessageRole) -> MLXLMCommon.Chat.Message.Role {
        switch role {
        case .assistant: .assistant
        case .user: .user
        case .system: .system
        case .tool: .tool
        }
    }

    private func makeChatMessage(
        role: MLXLMCommon.Chat.Message.Role,
        content: String,
        files: [URL]
    ) -> sending MLXLMCommon.Chat.Message {
        // Process any attached media for VLM models
        var images: [UserInput.Image] = []
        var videos: [UserInput.Video] = []
        for url in files {
            if let type = UTType(filenameExtension: url.pathExtension),
                type.conforms(to: .image) {
                images.append(.url(url))
            } else if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .movie) {
                videos.append(.url(url))
            }
        }

        return MLXLMCommon.Chat.Message(role: role, content: content, images: images, videos: videos)
    }
}

/// Loads model tokenizers with swift-transformers for MLX model containers.
struct TransformersTokenizerLoader: MLXLMCommon.TokenizerLoader {

    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        TransformersTokenizer(try await AutoTokenizer.from(modelFolder: directory))
    }
}

/// Presents a swift-transformers tokenizer as an MLXLMCommon tokenizer.
struct TransformersTokenizer: MLXLMCommon.Tokenizer {

    let upstream: any Tokenizers.Tokenizer

    init(_ upstream: any Tokenizers.Tokenizer) {
        self.upstream = upstream
    }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }

    func convertTokenToId(_ token: String) -> Int? {
        upstream.convertTokenToId(token)
    }

    func convertIdToToken(_ id: Int) -> String? {
        upstream.convertIdToToken(id)
    }

    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        do {
            return try upstream.applyChatTemplate(
                messages: messages, tools: tools, additionalContext: additionalContext)
        } catch Tokenizers.TokenizerError.missingChatTemplate {
            throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
    }
}
