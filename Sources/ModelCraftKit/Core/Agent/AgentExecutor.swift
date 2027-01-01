//
//  AgentExecutor.swift
//  ModelCraft
//
//  Created by Hongshen on 5/1/26.
//

import Foundation
import SwiftData

import MLXLMCommon
import Tokenizers

public final class AgentExecutor {

    private let interactionCoordinator: UserInteractionCoordinator
    /// Nobody is present to answer questions or approve actions.
    private let isUnattended: Bool

    @MainActor
    public var permissionModeOverride: ToolPermissionMode?

    @MainActor
    public var additionalWorkingDirectories: [URL] = []

    @MainActor
    public var onEvent: (@MainActor (ExecutionEvent) -> Void)?

    @MainActor var wasSteered = false
    @MainActor private(set) var isExecutingTool = false

    public init(interactionCoordinator: UserInteractionCoordinator, isUnattended: Bool = false) {
        self.interactionCoordinator = interactionCoordinator
        self.isUnattended = isUnattended
    }
    
    /// Stop offering tools after this many identical tool calls in a row (same name + arguments).
    private static let maxConsecutiveIdenticalToolCalls = 3

    private static let duplicateToolCallMessage = """
        This identical tool call was blocked because it has already been attempted repeatedly. Use the existing result, change the arguments, choose another tool, or answer with the information available.
        """
    
    @MainActor
    public func run(
        model: LocalModel,
        thread: Thread,
        ticket: Ticket,
        hasQueuedMessages: @escaping @MainActor () -> Bool,
        insertQueuedMessages: @escaping @MainActor () throws -> Void,
        prepareInput: @escaping @MainActor () async throws -> LMService.PreparedInput
    ) async throws -> Void {
        try Task.checkCancellation()
        let project = thread.project
        // Approvals are scoped to the working folder, so changing it starts over.
        if thread.toolAuthorization.map({ $0.workingDirectory != project?.workingDirectory }) ?? true {
            thread.toolAuthorization = ToolAuthorizationContext(
                workingDirectory: project?.workingDirectory,
                threadDirectory: thread.directory)
        }
        try FileManager.default.createDirectory(
            at: thread.directory, withIntermediateDirectories: true)

        try await ProjectToolContext.$projectID.withValue(project?.id) {
            try await ProjectToolContext.$workingDirectory.withValue(project?.workingDirectory) {
                try await ProjectToolContext.$additionalWorkingDirectories.withValue(additionalWorkingDirectories) {
                    try await ProjectToolContext.$threadDirectory.withValue(thread.directory) {
                        try await ProjectToolContext.$readOnlyFiles.withValue((project?.resources ?? []) + [ResourceStore.directory]) {
                            try await runLoop(
                                model: model,
                                thread: thread,
                                ticket: ticket,
                                hasQueuedMessages: hasQueuedMessages,
                                insertQueuedMessages: insertQueuedMessages,
                                prepareInput: prepareInput)
                        }
                    }
                }
            }
        }
    }

    @MainActor
    private func runLoop(
        model: LocalModel,
        thread: Thread,
        ticket: Ticket,
        hasQueuedMessages: @escaping @MainActor () -> Bool,
        insertQueuedMessages: @escaping @MainActor () throws -> Void,
        prepareInput: @escaping @MainActor () async throws -> LMService.PreparedInput
    ) async throws {
        var lastSignature: String?
        var consecutiveCalls = 0
        while true {
            try Task.checkCancellation()
            let input = try await prepareInput()
            try Task.checkCancellation()
            guard !wasSteered else { return }
            let assistantMessage = Message(role: .assistant, thread: thread, status: .new)
            ticket.append(assistantMessage)
            ModelContainer.shared.mainContext.persist(assistantMessage)
            var pendingCalls: [(ToolCall, RejectedToolCall?)] = []
            do {
                for try await batch in try await LMService.shared.generate(input: input) {
                    try Task.checkCancellation()
                    if let info = batch.info {
                        thread.tokenCount = info.promptTokenCount + info.generationTokenCount
                        onEvent?(.tokenCountUpdated(thread.tokenCount))
                    }
                    let rejection = batch.rejectedToolCall
                    if let toolCall = batch.toolCall ?? rejection.map(Self.recordedToolCall) {
                        pendingCalls.append((toolCall, rejection))
                    } else if let chunk = batch.chunk {
                        assistantMessage.status = .generating
                        assistantMessage.content.append(chunk)
                        onEvent?(.assistantChunk(chunk))
                    }
                }
                try Task.checkCancellation()
                assistantMessage.status = .generated
                if !assistantMessage.content.isEmpty {
                    onEvent?(.assistantFinished(assistantMessage.content))
                }
                if pendingCalls.isEmpty, !isUnattended, thread.project == nil, thread.schedule == nil,
                   ModelEvolution.shared.isEnabled,
                   model.supportsEvolution
                {
                    assistantMessage.evolutionModelID = model.id
                }
                if !pendingCalls.isEmpty && assistantMessage.content.isEmpty {
                    thread.deleteMessages([assistantMessage])
                }
                try ModelContainer.shared.mainContext.save()

                let hadToolCalls = !pendingCalls.isEmpty
                while !pendingCalls.isEmpty {
                    try Task.checkCancellation()
                    guard !wasSteered else { return }
                    let (toolCall, rejection) = pendingCalls.removeFirst()
                    let toolMessage = Message(
                        role: .tool, thread: thread, toolCall: toolCall, status: .generating)
                    ticket.append(toolMessage)
                    ModelContainer.shared.mainContext.insert(toolMessage)
                    // Commit intent before a tool can cause an external side effect.
                    try ModelContainer.shared.mainContext.save()
                    onEvent?(.toolStarted(toolCall))

                    let signature = toolCall.signature
                    consecutiveCalls = signature == lastSignature ? consecutiveCalls + 1 : 1
                    lastSignature = signature
                    let result: (CallToolResult, MLXLMCommon.Chat.Message)
                    if thread.activeTicket?.id != ticket.id {
                        let text = "This call was not executed because execution handed off to another task."
                        result = (.error(text), .tool(text))
                    } else if consecutiveCalls >= Self.maxConsecutiveIdenticalToolCalls {
                        result = (.error(Self.duplicateToolCallMessage), .tool(Self.duplicateToolCallMessage))
                    } else if let rejection {
                        let text = Self.rejectionMessage(rejection)
                        result = (.error(text), .tool(text))
                    } else {
                        isExecutingTool = true
                        defer { isExecutingTool = false }
                        result = try await ToolExecutionProgressReporter.$imageGeneration.withValue({
                            toolMessage.content = $0.storedValue
                            self.onEvent?(.toolProgress(
                                toolName: toolCall.function.name,
                                description: $0.localizedDescription))
                        }) {
                            try await ToolExecutionProgressReporter.$videoGeneration.withValue({
                                toolMessage.content = $0.storedValue
                                self.onEvent?(.toolProgress(
                                    toolName: toolCall.function.name,
                                    description: $0.localizedDescription))
                            }) {
                                try await executeToolCall(
                                    toolCall, signature: signature, thread: thread, model: model, toolMessage: toolMessage)
                            }
                        }
                    }
                    toolMessage.content = result.1.content
                    toolMessage.toolCallResult = result.0
                    toolMessage.status = result.0.isError ? .failed : .generated
                    try ModelContainer.shared.mainContext.save()
                    onEvent?(.toolFinished(toolCall, result.0))
                }
                try Task.checkCancellation()
                guard !wasSteered else { return }
                if hasQueuedMessages() {
                    try insertQueuedMessages()
                    if thread.activeTicket?.id != ticket.id { return }
                    lastSignature = nil
                    consecutiveCalls = 0
                    continue
                }
                if !hadToolCalls || thread.activeTicket?.id != ticket.id { return }
            } catch {
                // Preserve completed results and distinguish interrupted work from calls
                // that never started, including calls emitted before a cancelled stream.
                thread.settleInterruptedMessages()
                // Undispatched calls from an obsolete plan never enter the new user turn.
                if !wasSteered {
                    recordUnexecutedCalls(pendingCalls.map { $0.0 }, thread: thread, ticket: ticket)
                }
                try ModelContainer.shared.mainContext.save()
                throw error
            }
        }
    }

    @MainActor
    private func recordUnexecutedCalls(_ calls: [ToolCall], thread: Thread, ticket: Ticket) {
        let text = "This call was not executed because execution was interrupted or a new user request superseded the previous plan."
        for call in calls {
            let message = Message(
                role: .tool, thread: thread, content: text, toolCall: call,
                toolCallResult: .error(text), status: .failed)
            ticket.append(message)
            ModelContainer.shared.mainContext.insert(message)
        }
    }

    @MainActor
    private func executeToolCall(
        _ toolCall: ToolCall,
        signature: String,
        thread: Thread,
        model: LocalModel,
        toolMessage: Message
    ) async throws -> (CallToolResult, MLXLMCommon.Chat.Message) {
        try Task.checkCancellation()
        guard !wasSteered else { return Self.supersededCall }
        let permissionMode = permissionModeOverride
            ?? UserDefaults.modelCraft.string(forKey: UserDefaults.toolPermissionMode)
                .flatMap(ToolPermissionMode.init(rawValue:))
            ?? UserDefaultSettings.toolPermissionMode
        if toolCall.function.name == ToolNames.task {
            do {
                let output = try await toolCall.execute(with: TaskTool.task(threadID: thread.id))
                return (.success(content: [.text(TextContent(text: output.content))]), .tool(output.content))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return (.error(error), .tool(error.localizedDescription))
            }
        }
        if toolCall.function.name == ToolNames.requestUserInput {
            if isUnattended {
                let message = "This is a scheduled run and nobody is present to answer. Continue with reasonable assumptions and state them in the reply."
                return (.error(message), .tool(message))
            }
            return try await executeUserInput(toolCall, thread: thread)
        }

        let isFileOrCommandTool = [
            ToolNames.applyPatch, ToolNames.moveFile, ToolNames.executeCommand
        ].contains(toolCall.function.name)
        let otherProjects: [ProjectScope]
        let commandTargetProject: ProjectScope?
        let commandWorkingDirectory: URL?
        let targetOtherProjects: [ProjectScope]
        if isFileOrCommandTool {
            do {
                otherProjects = try ProjectToolContext.otherProjectScopes()
                if toolCall.function.name == ToolNames.executeCommand,
                   let projectID = toolCall.function.arguments["project_id"]?.stringValue {
                    let scope = try ProjectToolContext.projectScope(id: projectID)
                    commandTargetProject = scope.id == ProjectToolContext.projectID ? nil : scope
                    commandWorkingDirectory = scope.rawWorkingDirectory
                } else {
                    commandTargetProject = nil
                    commandWorkingDirectory = nil
                }
                targetOtherProjects = Self.targetOtherProjects(for: toolCall, otherProjects: otherProjects)
            } catch {
                return (.error(error), .tool(error.localizedDescription))
            }
        } else {
            otherProjects = []
            commandTargetProject = nil
            commandWorkingDirectory = nil
            targetOtherProjects = []
        }

        let additionalCanonical = additionalWorkingDirectories.map(ProjectToolContext.canonicalURL(for:))
        let persistedAuthorizedProjects = otherProjects.filter { scope in
            thread.toolAuthorization?.isProjectAuthorized(scope) == true
                || additionalCanonical.contains(where: {
                    ProjectToolContext.containsPath(scope.workingDirectory, inside: $0)
                })
        }
        let persistedAuthorizedIDs = Set(persistedAuthorizedProjects.map(\.id))
        let unauthorizedProjects = targetOtherProjects.filter { !persistedAuthorizedIDs.contains($0.id) }
        let hasUnauthorizedOtherProject = !unauthorizedProjects.isEmpty

        let requiresApproval = hasUnauthorizedOtherProject
            || toolCall.requiresUserApproval
            || (!isUnattended && permissionMode == .ask
                && toolCall.function.name == ToolNames.executeCommand)
        let isAuthorized: Bool
        if hasUnauthorizedOtherProject {
            isAuthorized = false
        } else if isUnattended {
            isAuthorized = thread.toolAuthorization?.allowsScheduledRun(
                toolCall,
                signature: signature,
                activeProjectScopes: persistedAuthorizedProjects,
                additionalWorkingDirectories: additionalWorkingDirectories,
                commandWorkingDirectory: commandWorkingDirectory) == true
        } else {
            switch permissionMode {
            case .ask:
                isAuthorized = false
            case .auto:
                isAuthorized = thread.toolAuthorization?.allowsAutomatically(
                    toolCall,
                    signature: signature,
                    activeProjectScopes: persistedAuthorizedProjects,
                    additionalWorkingDirectories: additionalWorkingDirectories,
                    commandWorkingDirectory: commandWorkingDirectory) == true
            case .fullAccess:
                isAuthorized = true
            }
        }

        var oneTimeAuthorizedIDs: Set<UUID> = []
        if requiresApproval, !isAuthorized {
            if isUnattended {
                let message = "This is a scheduled run and nobody is present to approve this action, so it was not performed. Describe what should be done in the reply instead."
                return (.error(message), .tool(message))
            }
            // Validate file patches, moves, and commands before prompting so invalid calls
            // return directly to the model instead of asking the user only to fail.
            if isFileOrCommandTool {
                do {
                    try validateBeforeApproval(toolCall, otherProjects: otherProjects)
                } catch {
                    return (.error(error), .tool(error.localizedDescription))
                }
            }
            let promptProjects = hasUnauthorizedOtherProject
                ? unauthorizedProjects
                : (commandTargetProject.map { [$0] } ?? [])
            var request = promptProjects.isEmpty
                ? toolCall.approvalRequest
                : Self.crossProjectApprovalRequest(base: toolCall.approvalRequest, projects: promptProjects)
            if hasUnauthorizedOtherProject {
                switch permissionMode {
                case .fullAccess:
                    request.allowsAlways = true
                case .auto:
                    request.allowsAlways = !toolCall.requiresFreshApproval
                case .ask:
                    request.allowsAlways = false
                }
            } else {
                request.allowsAlways = permissionMode == .auto && !toolCall.requiresFreshApproval
            }
            let decision: ToolApprovalDecision
            do {
                decision = try await interactionCoordinator.requestApproval(request)
            } catch is CancellationError where wasSteered && !Task.isCancelled {
                return Self.supersededCall
            }
            try Task.checkCancellation()
            guard !wasSteered else { return Self.supersededCall }
            switch decision {
            case .deny:
                let message = "The user did not allow this action."
                return (.error(message), .tool(message))
            case .allowOnce:
                oneTimeAuthorizedIDs = Set(unauthorizedProjects.map(\.id))
            case .alwaysAllow:
                if hasUnauthorizedOtherProject {
                    thread.toolAuthorization?.authorizeProjects(unauthorizedProjects)
                    let coveredRoots = [
                        ProjectToolContext.workingDirectory,
                        ProjectToolContext.threadDirectory
                    ].compactMap { $0 }.map(ProjectToolContext.canonicalURL(for:))
                        + otherProjects.map(\.workingDirectory)
                    let nonProjectPaths = Self.fileMutationPaths(for: toolCall).filter { path in
                        let candidate = ProjectToolContext.canonicalURL(for: FileTool.fileURL(for: path))
                        return !coveredRoots.contains(where: {
                            ProjectToolContext.containsPath(candidate, inside: $0)
                        })
                    }
                    if !nonProjectPaths.isEmpty {
                        thread.toolAuthorization?.authorizeFiles(nonProjectPaths)
                    }
                } else {
                    thread.toolAuthorization?.authorize(toolCall, signature: signature)
                }
            }
        }

        let effectiveAuthorizedIDs = persistedAuthorizedIDs
            .union(thread.toolAuthorization?.authorizedProjectIDs(matching: otherProjects) ?? [])
            .union(oneTimeAuthorizedIDs)

        return try await ProjectToolContext.$authorizedProjectIDs.withValue(effectiveAuthorizedIDs) {
            try await ToolExecutor.dispatch(
                toolCall,
                projectID: thread.project?.persistentModelID,
                threadID: thread.id,
                toolMessageID: toolMessage.persistentModelID,
                modelID: model.id)
        }
    }

    @MainActor
    private func validateBeforeApproval(
        _ toolCall: ToolCall,
        otherProjects: [ProjectScope]
    ) throws {
        switch toolCall.function.name {
        case ToolNames.applyPatch:
            let readOnlyReferences = try ProjectToolContext.allReadOnlyReferencePaths()
            try FileTool.validatePatch(
                toolCall.function.arguments["patch"]?.stringValue ?? "",
                otherProjects: otherProjects,
                readOnlyReferences: readOnlyReferences,
                allowUnapprovedOtherProjects: true)
        case ToolNames.moveFile:
            let readOnlyReferences = try ProjectToolContext.allReadOnlyReferencePaths()
            try FileTool.validateMove(
                from: toolCall.function.arguments["source"]?.stringValue ?? "",
                to: toolCall.function.arguments["destination"]?.stringValue ?? "",
                overwrite: toolCall.function.arguments["overwrite"]?.boolValue ?? false,
                otherProjects: otherProjects,
                readOnlyReferences: readOnlyReferences,
                allowUnapprovedOtherProjects: true)
        case ToolNames.executeCommand:
            _ = try CommandTool.validateCommand(
                toolCall.function.arguments["command"]?.stringValue ?? "",
                projectID: toolCall.function.arguments["project_id"]?.stringValue,
                allowUnapprovedOtherProjects: true)
        default:
            break
        }
    }

    private static func fileMutationPaths(for toolCall: ToolCall) -> [String] {
        switch toolCall.function.name {
        case ToolNames.applyPatch:
            return toolCall.patchFileChanges.flatMap(\.affectedPaths)
        case ToolNames.moveFile:
            return [
                toolCall.function.arguments["source"]?.stringValue,
                toolCall.function.arguments["destination"]?.stringValue
            ].compactMap { $0 }.filter { !$0.isEmpty }
        default:
            return []
        }
    }

    private static func targetOtherProjects(
        for toolCall: ToolCall,
        otherProjects: [ProjectScope]
    ) -> [ProjectScope] {
        guard !otherProjects.isEmpty else { return [] }
        var matched: [ProjectScope] = []
        func appendUnique(_ scope: ProjectScope) {
            if !matched.contains(where: { $0.id == scope.id }) {
                matched.append(scope)
            }
        }

        switch toolCall.function.name {
        case ToolNames.applyPatch, ToolNames.moveFile:
            let candidates = fileMutationPaths(for: toolCall).map {
                ProjectToolContext.canonicalURL(for: FileTool.fileURL(for: $0))
            }
            for scope in otherProjects {
                if candidates.contains(where: { ProjectToolContext.containsPath($0, inside: scope.workingDirectory) }) {
                    appendUnique(scope)
                }
            }
        case ToolNames.executeCommand:
            if let projectID = toolCall.function.arguments["project_id"]?.stringValue,
               let uuid = UUID(uuidString: projectID),
               let scope = otherProjects.first(where: { $0.id == uuid }) {
                appendUnique(scope)
            }
            if let command = toolCall.function.arguments["command"]?.stringValue {
                for scope in otherProjects where ProjectToolContext.commandReferencesDirectory(command, scope: scope) {
                    appendUnique(scope)
                }
            }
        default:
            break
        }
        return matched
    }

    private static func crossProjectApprovalRequest(
        base: ToolApprovalRequest,
        projects: [ProjectScope]
    ) -> ToolApprovalRequest {
        let projectTitles = projects.map(\.title).formatted()
        let title: String
        if projects.count == 1, let project = projects.first {
            title = String(localized: "\(base.title) (Project: \(project.title))")
        } else {
            title = String(localized: "\(base.title) (Projects: \(projectTitles))")
        }
        let header = projects.map { project in
            String(localized: "Project: \(project.title) (\(project.rawWorkingDirectory.path))")
        }.joined(separator: "\n")
        let detail = [header, base.detail]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        return ToolApprovalRequest(
            toolName: base.toolName,
            title: title,
            detail: detail,
            allowsAlways: base.allowsAlways)
    }

    private static func recordedToolCall(_ rejection: RejectedToolCall) -> ToolCall {
        ToolCall(
            function: ToolCall.Function(
                name: rejection.toolName ?? "",
                arguments: [String: JSONValue]()),
            id: rejection.callID)
    }

    private static func rejectionMessage(_ rejection: RejectedToolCall) -> String {
        let name = rejection.toolName ?? ""
        switch rejection.reason {
        case .undeclaredTool:
            if ToolDefinition.deferredTools.contains(where: { ToolDefinition.toolName(of: $0) == name }) {
                return "\(name) is not loaded. Call \(ToolNames.searchTools) with \(name) as the query, then call \(name) again."
            }
            return "There is no tool named \(name). Call only tools that are available."
        case .invalidArguments:
            return "The arguments of the \(name) call were not a valid JSON object. Call it again with arguments that match its parameters."
        case .missingToolName:
            return "The tool call did not name a function. Call it again with the tool's name."
        case .malformedSyntax, .incompleteOutput, .resourceLimitExceeded:
            return "The tool call could not be parsed. Call it again as one complete, well-formed tool call."
        }
    }

    private func toolName(from schema: ToolSpec) -> String? {
        let function = schema["function"] as? [String: any Sendable]
        return function?["name"] as? String
    }

    private static var supersededCall: (CallToolResult, MLXLMCommon.Chat.Message) {
        let text = "The user updated the request. This call was skipped without submitting answers or granting permission."
        return (.error(text), .tool(text))
    }

    @MainActor
    private func executeUserInput(
        _ toolCall: ToolCall,
        thread: Thread
    ) async throws -> (CallToolResult, MLXLMCommon.Chat.Message) {
        let request = try await toolCall.execute(with: UserInputTool.requestUserInput)
        guard !wasSteered else { return Self.supersededCall }
        let output: RequestUserInputOutput
        do {
            output = try await interactionCoordinator.requestUserInput(request)
        } catch is CancellationError where wasSteered && !Task.isCancelled {
            return Self.supersededCall
        }
        try Task.checkCancellation()
        guard !wasSteered else { return Self.supersededCall }
        thread.toolAuthorization?.authorize(request: request, output: output)
        let data = try JSONEncoder().encode(output)
        let content = String(decoding: data, as: UTF8.self)
        var result = CallToolResult()
        result.content.append(.text(TextContent(text: content)))
        return (result, .tool(content))
    }
}

/// Stored on `Thread`, so approvals last as long as the conversation.
public struct ToolAuthorizationContext: Codable {

    private struct FileScope: Codable {
        let url: URL
        let includesDescendants: Bool

        func contains(_ candidate: URL) -> Bool {
            guard includesDescendants else { return candidate == url }
            return ProjectToolContext.containsPath(candidate, inside: url)
        }
    }

    private struct AuthorizedProject: Codable, Hashable {
        let id: UUID
        let workingDirectory: URL
    }

    /// Files and folders the user granted.
    private var fileScopes: [FileScope] = []
    private var authorizedProjects: [AuthorizedProject] = []
    private var applicationIDs: Set<String> = []
    private var allowsScreenInteraction = false
    private var approvedToolSignatures: Set<String> = []
    public let workingDirectory: URL?
    private let threadDirectory: URL

    private enum CodingKeys: String, CodingKey {
        case fileScopes
        case authorizedProjects
        case applicationIDs
        case allowsScreenInteraction
        case approvedToolSignatures
        case workingDirectory
        case threadDirectory
    }

    public init(workingDirectory: URL?, threadDirectory: URL) {
        self.workingDirectory = workingDirectory
        self.threadDirectory = threadDirectory
    }

    public init(from decoder: any Swift.Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        fileScopes = try container.decodeIfPresent([FileScope].self, forKey: .fileScopes) ?? []
        authorizedProjects = try container.decodeIfPresent([AuthorizedProject].self, forKey: .authorizedProjects) ?? []
        applicationIDs = try container.decodeIfPresent(Set<String>.self, forKey: .applicationIDs) ?? []
        allowsScreenInteraction = try container.decodeIfPresent(Bool.self, forKey: .allowsScreenInteraction) ?? false
        approvedToolSignatures = try container.decodeIfPresent(Set<String>.self, forKey: .approvedToolSignatures) ?? []
        workingDirectory = try container.decodeIfPresent(URL.self, forKey: .workingDirectory)
        threadDirectory = try container.decode(URL.self, forKey: .threadDirectory)
    }

    /// The working folder and the thread's folder, where automatic edits are allowed.
    private var workingScopes: [FileScope] {
        [workingDirectory, threadDirectory].compactMap { $0 }.map {
            FileScope(
                url: ProjectToolContext.canonicalURL(for: $0),
                includesDescendants: true)
        }
    }

    private func projectFileScopes(from activeProjectScopes: [ProjectScope]?) -> [FileScope] {
        if let activeProjectScopes {
            return activeProjectScopes.map {
                FileScope(url: $0.workingDirectory, includesDescendants: true)
            }
        }
        return authorizedProjects.map {
            FileScope(url: ProjectToolContext.canonicalURL(for: $0.workingDirectory), includesDescendants: true)
        }
    }

    func isProjectAuthorized(_ scope: ProjectScope) -> Bool {
        authorizedProjects.contains {
            $0.id == scope.id
                && ProjectToolContext.canonicalURL(for: $0.workingDirectory) == scope.workingDirectory
        }
    }

    func authorizedProjectIDs(matching scopes: [ProjectScope]) -> Set<UUID> {
        Set(scopes.filter(isProjectAuthorized).map(\.id))
    }

    mutating func authorizeProjects(_ scopes: [ProjectScope]) {
        for scope in scopes {
            let entry = AuthorizedProject(id: scope.id, workingDirectory: scope.workingDirectory)
            authorizedProjects.removeAll { $0.id == scope.id }
            authorizedProjects.append(entry)
        }
    }

    mutating func authorizeFiles(_ paths: [String]) {
        for path in paths {
            appendFileScope(path: path, includesDescendants: false)
        }
    }

    public func allowsAutomatically(_ toolCall: ToolCall, signature: String) -> Bool {
        allowsAutomatically(
            toolCall,
            signature: signature,
            activeProjectScopes: nil,
            commandWorkingDirectory: nil)
    }

    func allowsAutomatically(
        _ toolCall: ToolCall,
        signature: String,
        activeProjectScopes: [ProjectScope]?,
        additionalWorkingDirectories: [URL] = [],
        commandWorkingDirectory: URL?
    ) -> Bool {
        guard !toolCall.requiresFreshApproval || toolCall.function.name == ToolNames.executeCommand else {
            return false
        }
        let additionalScopes = additionalWorkingDirectories.map {
            FileScope(url: ProjectToolContext.canonicalURL(for: $0), includesDescendants: true)
        }
        let scopes = fileScopes + workingScopes + additionalScopes + projectFileScopes(from: activeProjectScopes)
        switch toolCall.function.name {
        case ToolNames.applyPatch:
            let paths = toolCall.patchFileChanges.flatMap(\.affectedPaths)
            return !paths.isEmpty && contains(paths, in: scopes)
        case ToolNames.moveFile:
            guard toolCall.function.arguments["overwrite"]?.boolValue != true,
                  let source = toolCall.function.arguments["source"]?.stringValue,
                  let destination = toolCall.function.arguments["destination"]?.stringValue,
                  !source.isEmpty, !destination.isEmpty
            else { return false }
            return contains([source, destination], in: scopes)
        case ToolNames.executeCommand:
            guard let command = toolCall.function.arguments["command"]?.stringValue,
                  let targets = scopedFileCommandTargets(command, allowsRemoval: false)
            else { return false }
            return contains(targets, in: scopes, relativeTo: commandWorkingDirectory)
        case ToolNames.appClick, ToolNames.appDrag, ToolNames.appType, ToolNames.appKey, ToolNames.appMenu:
            return allowsScheduledRun(
                toolCall,
                signature: signature,
                activeProjectScopes: activeProjectScopes,
                commandWorkingDirectory: commandWorkingDirectory)
        default:
            if MCPTool.server(forToolName: toolCall.function.name) != nil {
                return approvedToolSignatures.contains(signature)
            }
            return true
        }
    }

    /// Scheduled runs retain their bounded file-edit authority independently of the composer.
    public func allowsScheduledRun(_ toolCall: ToolCall, signature: String) -> Bool {
        allowsScheduledRun(
            toolCall,
            signature: signature,
            activeProjectScopes: nil,
            commandWorkingDirectory: nil)
    }

    func allowsScheduledRun(
        _ toolCall: ToolCall,
        signature: String,
        activeProjectScopes: [ProjectScope]?,
        additionalWorkingDirectories: [URL] = [],
        commandWorkingDirectory: URL?
    ) -> Bool {
        let additionalScopes = additionalWorkingDirectories.map {
            FileScope(url: ProjectToolContext.canonicalURL(for: $0), includesDescendants: true)
        }
        let scopes = fileScopes + workingScopes + additionalScopes + projectFileScopes(from: activeProjectScopes)
        switch toolCall.function.name {
        case ToolNames.applyPatch:
            let paths = toolCall.patchFileChanges.flatMap(\.affectedPaths)
            guard !paths.isEmpty else { return false }
            return contains(paths, in: scopes)
        case ToolNames.moveFile:
            guard toolCall.function.arguments["overwrite"]?.boolValue != true,
                  let source = toolCall.function.arguments["source"]?.stringValue,
                  let destination = toolCall.function.arguments["destination"]?.stringValue,
                  !source.isEmpty, !destination.isEmpty
            else { return false }
            return contains([source, destination], in: scopes)
        case ToolNames.executeCommand:
            if approvedToolSignatures.contains(signature) {
                return true
            }
            guard let command = toolCall.function.arguments["command"]?.stringValue,
                  let targets = scopedFileCommandTargets(command)
            else {
                return false
            }
            return contains(targets, in: scopes, relativeTo: commandWorkingDirectory)
        case ToolNames.runAppleScript:
            // Every script needs a fresh decision.
            return false
        case ToolNames.appClick, ToolNames.appDrag, ToolNames.appType, ToolNames.appKey, ToolNames.appMenu:
            // Approval covers one application, or any window on screen for coordinates
            // taken from a screenshot of all displays.
            guard let app = toolCall.function.arguments["app"]?.stringValue else {
                return allowsScreenInteraction
            }
            return applicationIDs.contains(app.lowercased())
        default:
            if toolCall.requiresFreshApproval {
                return false
            }
            return approvedToolSignatures.contains(signature)
        }
    }

    public mutating func authorize(_ toolCall: ToolCall, signature: String) {
        switch toolCall.function.name {
        case ToolNames.applyPatch:
            authorizeFiles(toolCall.patchFileChanges.flatMap(\.affectedPaths))
        case ToolNames.moveFile:
            let paths = [
                toolCall.function.arguments["source"]?.stringValue,
                toolCall.function.arguments["destination"]?.stringValue
            ].compactMap { $0 }.filter { !$0.isEmpty }
            authorizeFiles(paths)
        case ToolNames.appClick, ToolNames.appDrag, ToolNames.appType, ToolNames.appKey, ToolNames.appMenu:
            if let app = toolCall.function.arguments["app"]?.stringValue {
                applicationIDs.insert(app.lowercased())
            } else {
                allowsScreenInteraction = true
            }
        default:
            approvedToolSignatures.insert(signature)
        }
    }

    public mutating func authorize(request: RequestUserInput, output: RequestUserInputOutput) {
        for field in request.fields where field.type == .file || field.type == .directory {
            guard let answer = output.answers.first(where: { $0.fieldID == field.id }) else {
                continue
            }
            for path in answer.values {
                appendFileScope(
                    path: path,
                    includesDescendants: field.type == .directory)
            }
        }
    }

    private mutating func appendFileScope(path: String, includesDescendants: Bool) {
        let scope = FileScope(
            url: normalizedURL(for: path),
            includesDescendants: includesDescendants)
        guard !fileScopes.contains(where: {
            $0.url == scope.url && $0.includesDescendants == scope.includesDescendants
        }) else {
            return
        }
        fileScopes.append(scope)
    }

    private func normalizedURL(for path: String, relativeTo base: URL? = nil) -> URL {
        let url = URL(
            fileURLWithPath: (path as NSString).expandingTildeInPath,
            relativeTo: base ?? workingDirectory ?? threadDirectory
        )
        return ProjectToolContext.canonicalURL(for: url)
    }

    private func contains(_ paths: [String], in scopes: [FileScope], relativeTo base: URL? = nil) -> Bool {
        paths.allSatisfy { path in
            let candidate = normalizedURL(for: path, relativeTo: base)
            return scopes.contains { $0.contains(candidate) }
        }
    }

    private func scopedFileCommandTargets(_ command: String, allowsRemoval: Bool = true) -> [String]? {
        let forbiddenCharacters = CharacterSet(charactersIn: "\n\r;|&><`*?[]$~\\\"'(){}")
        guard command.rangeOfCharacter(from: forbiddenCharacters) == nil else {
            return nil
        }

        let arguments = command.split(whereSeparator: \.isWhitespace).map(String.init)
        guard let first = arguments.first else { return nil }
        let executable = (first as NSString).lastPathComponent
        guard first == executable || first == "/bin/\(executable)" || first == "/usr/bin/\(executable)",
              (allowsRemoval ? ["mkdir", "rm", "touch"] : ["mkdir", "touch"]).contains(executable)
        else { return nil }

        let targets = arguments.dropFirst().filter { !$0.hasPrefix("-") }
        return targets.isEmpty ? nil : targets
    }
}

/// How much the agent may do without asking, chosen in the composer.
public enum ToolPermissionMode: String, CaseIterable, Identifiable, Sendable {
    case ask
    case auto
    case fullAccess

    public var id: Self { self }

    public var title: LocalizedStringResource {
        switch self {
        case .ask: "Ask Every Time"
        case .auto: "Auto"
        case .fullAccess: "Full Access"
        }
    }

    public var systemImage: String {
        switch self {
        case .ask: "hand.raised"
        case .auto: "bolt"
        case .fullAccess: "lock.open"
        }
    }
}
