//
//  ToolDefinitions.swift
//  ModelCraft
//
//  Created by Hongshen on 25/2/26.
//

import Foundation
import SwiftData
import Synchronization
import MLXLMCommon
import Tokenizers

public struct HostToolContext: Sendable {
    public let projectID: PersistentIdentifier?
    public let threadID: UUID
    public let toolMessageID: PersistentIdentifier
    public let modelID: String
}

public struct HostTool: Sendable {
    public let name: String
    let schema: @Sendable () -> ToolSpec?
    let execute: @Sendable (ToolCall, HostToolContext) async throws -> (text: String, isError: Bool)
    let isReadOnly: Bool
    let requiresUserApproval: Bool
    let requiresFreshApproval: Bool
    let approvalDetail: (@Sendable (ToolCall) -> String?)?
    let activity: ToolCallActivity
    let activityKey: (@Sendable (ToolCall, String) -> String)?
    let icon: String
    let running: LocalizedStringResource
    let completed: LocalizedStringResource
    let failed: LocalizedStringResource

    public init<Input, Output>(
        _ tool: Tool<Input, Output>,
        isReadOnly: Bool,
        requiresUserApproval: Bool = false,
        requiresFreshApproval: Bool = false,
        approvalDetail: (@Sendable (ToolCall) -> String?)? = nil,
        activity: ToolCallActivity,
        activityKey: (@Sendable (ToolCall, String) -> String)? = nil,
        icon: String,
        running: LocalizedStringResource,
        completed: LocalizedStringResource,
        failed: LocalizedStringResource
    ) {
        let schema = tool.schema
        self.name = tool.name
        self.schema = { schema }
        self.execute = { call, _ in
            (try await call.execute(with: tool).toolResult, false)
        }
        self.isReadOnly = isReadOnly
        self.requiresUserApproval = requiresUserApproval
        self.requiresFreshApproval = requiresFreshApproval
        self.approvalDetail = approvalDetail
        self.activity = activity
        self.activityKey = activityKey
        self.icon = icon
        self.running = running
        self.completed = completed
        self.failed = failed
    }

    public init(
        name: String,
        schema: @escaping @Sendable () -> ToolSpec?,
        isReadOnly: Bool,
        requiresUserApproval: Bool = false,
        requiresFreshApproval: Bool = false,
        approvalDetail: (@Sendable (ToolCall) -> String?)? = nil,
        activity: ToolCallActivity,
        activityKey: (@Sendable (ToolCall, String) -> String)? = nil,
        icon: String,
        running: LocalizedStringResource,
        completed: LocalizedStringResource,
        failed: LocalizedStringResource,
        execute: @escaping @Sendable (ToolCall, HostToolContext) async throws -> (text: String, isError: Bool)
    ) {
        self.name = name
        self.schema = schema
        self.execute = execute
        self.isReadOnly = isReadOnly
        self.requiresUserApproval = requiresUserApproval
        self.requiresFreshApproval = requiresFreshApproval
        self.approvalDetail = approvalDetail
        self.activity = activity
        self.activityKey = activityKey
        self.icon = icon
        self.running = running
        self.completed = completed
        self.failed = failed
    }
}

public enum ToolDefinition {

    private static let hostTools = Mutex<[String: HostTool]>([:])

    public static func register(_ tool: HostTool) {
        hostTools.withLock { $0[tool.name] = tool }
    }

    public static func register(_ toolGroups: [HostTool]...) {
        hostTools.withLock { tools in
            for group in toolGroups {
                for tool in group {
                    tools[tool.name] = tool
                }
            }
        }
    }

    public static func register<Input, Output>(
        _ tool: Tool<Input, Output>,
        isReadOnly: Bool,
        requiresUserApproval: Bool = false,
        requiresFreshApproval: Bool = false,
        approvalDetail: (@Sendable (ToolCall) -> String?)? = nil,
        activity: ToolCallActivity,
        activityKey: (@Sendable (ToolCall, String) -> String)? = nil,
        icon: String,
        running: LocalizedStringResource,
        completed: LocalizedStringResource,
        failed: LocalizedStringResource
    ) {
        register(HostTool(
            tool,
            isReadOnly: isReadOnly,
            requiresUserApproval: requiresUserApproval,
            requiresFreshApproval: requiresFreshApproval,
            approvalDetail: approvalDetail,
            activity: activity,
            activityKey: activityKey,
            icon: icon,
            running: running,
            completed: completed,
            failed: failed
        ))
    }

    public static func register(
        name: String,
        schema: @escaping @Sendable () -> ToolSpec?,
        isReadOnly: Bool,
        requiresUserApproval: Bool = false,
        requiresFreshApproval: Bool = false,
        approvalDetail: (@Sendable (ToolCall) -> String?)? = nil,
        activity: ToolCallActivity,
        activityKey: (@Sendable (ToolCall, String) -> String)? = nil,
        icon: String,
        running: LocalizedStringResource,
        completed: LocalizedStringResource,
        failed: LocalizedStringResource,
        execute: @escaping @Sendable (ToolCall, HostToolContext) async throws -> (text: String, isError: Bool)
    ) {
        register(HostTool(
            name: name,
            schema: schema,
            isReadOnly: isReadOnly,
            requiresUserApproval: requiresUserApproval,
            requiresFreshApproval: requiresFreshApproval,
            approvalDetail: approvalDetail,
            activity: activity,
            activityKey: activityKey,
            icon: icon,
            running: running,
            completed: completed,
            failed: failed,
            execute: execute
        ))
    }

    static func hostTool(named name: String) -> HostTool? {
        hostTools.withLock { $0[name] }
    }

    /// Repositories downloaded for media tools, which live in `HubCache.default`.
    public static let modelIDs: Set<String> = [
        StableDiffusionConfiguration.presetSDXLTurbo.id,
        LTXVideoConfiguration.ltxv2BDistilled.id,
        LTXVideoConfiguration.tokenizerRepositoryID,
        H3Configuration.presetH3BaseFL2VA.id,
        MusicGenConfiguration.small.id,
        MusicGenConfiguration.small.audioEncoderParameters.id,
        MusicGenConfiguration.small.textEncoderParameters.id,
    ]

    /// Tools offered on every request.
    public static var coreTools: [any ToolProtocol] {
        [
            UserInputTool.allTools,
            FileTool.allTools,
            CommandTool.allTools,
            SkillTool.allTools,
            [WebTool.webFetch],
        ].flatMap { $0 }
    }

    /// Tools that, when tools load on demand, are offered only after `search_tools` finds them.
    public static var deferredTools: [ToolSpec] {
        [
            AppTool.allTools,
            ComputerUseTool.allTools,
            ScreenControlTool.allTools,
            ImageTool.allTools,
            VideoTool.allTools,
            AudioTool.allTools,
            SearchTool.allTools,
            ModelCraftTool.allTools,
        ].flatMap { $0 }.map(\.schema)
            + hostTools.withLock { tools in tools.sorted { $0.key < $1.key }.compactMap { $0.value.schema() } }
    }

    /// When tools load on demand, a thread starts with the core tools, the installed connectors'
    /// tools and `search_tools`, and every tool a search finds is appended in the order it was
    /// found, so the list only grows and earlier requests stay a prefix. Otherwise every tool is
    /// offered on every request. Project search is added in project threads, which is fixed for the
    /// life of a thread; connector tools change only when the user installs or uninstalls a
    /// connector, and are never deferred because the user installed them to be used.
    public static func allToolSchema(for thread: Thread?) -> [ToolSpec] {
        var tools = coreTools.map(\.schema)
        if let thread {
            tools.append(TaskTool.task(threadID: thread.id).schema)
            tools.append(ModelCraftTool.updateMemory(threadID: thread.id).schema)
        }
        if let thread, let projectID = thread.project?.persistentModelID {
            tools.append(ModelCraftTool.updateMemory(threadID: thread.id, projectID: projectID).schema)
            tools.append(ModelCraftTool.searchProjectHistory(projectID: projectID, excluding: thread.id).schema)
            tools.append(SearchTool.searchProject(projectID: projectID).schema)
        }
        tools += Connector.allCases.flatMap(ConnectorTool.schemas(of:))
        if UserDefaults.modelCraft.value(
            forKey: UserDefaults.loadToolsWhenNeeded,
            default: UserDefaultSettings.loadToolsWhenNeeded) {
            tools.append(searchTools.schema)
            let deferredTools = deferredTools
            tools += foundToolNames(in: thread).compactMap { name in
                deferredTools.first { toolName(of: $0) == name }
            }
        } else {
            tools += deferredTools
        }
        return tools
    }

    /// Names of the tools found by successful `search_tools` calls in the thread, in the order
    /// they were found.
    public static func foundToolNames(in thread: Thread?) -> [String] {
        guard let thread else { return [] }
        var names: [String] = []
        for message in thread.activeTicket?.history ?? thread.conversation
        where message.role == .tool && message.status == .generated
            && message.toolCall?.function.name == ToolNames.searchTools {
            guard let output = try? JSONDecoder().decode(
                SearchToolsOutput.self, from: Data(message.content.utf8)) else { continue }
            for name in output.tools where !names.contains(name) {
                names.append(name)
            }
        }
        return names
    }

    public static var searchTools: Tool<SearchToolsInput, SearchToolsOutput> {
        let names = deferredTools.compactMap(toolName(of:)).joined(separator: ", ")
        return Tool<SearchToolsInput, SearchToolsOutput>(
            name: ToolNames.searchTools,
            description:
            """
                Search for tools that are not loaded yet by keyword, and load the matches. A tool listed below can be called only after a search has returned it; a returned tool stays available for the rest of the conversation. Returns the names of the matching tools, best match first; the full schemas of the returned tools are available from the next step.
                Tools not loaded yet: \(names)
            """,
            parameters: [
                .required("query", type: .string, description: "Keywords describing the capability needed, such as `calendar event` or `click button`, or one or more exact tool names separated by spaces."),
                .optional("max_results", type: .int, description: "The maximum number of tools to return. Defaults to 5."),
            ]
        ) { input in
            let terms = input.query.lowercased()
                .split { !$0.isLetter && !$0.isNumber && $0 != "_" }
                .map(String.init)
                .filter { $0.count > 1 }
            let ranked = deferredTools.compactMap { schema -> (ToolSpec, Int)? in
                let score = searchScore(of: schema, terms: terms)
                return score > 0 ? (schema, score) : nil
            }
            .sorted { $0.1 > $1.1 }
            .prefix(max(input.maxResults ?? 5, 1))
            return SearchToolsOutput(tools: ranked.compactMap { toolName(of: $0.0) })
        }
    }

    public static func toolName(of schema: ToolSpec) -> String? {
        (schema["function"] as? [String: any Sendable])?["name"] as? String
    }

    /// An exact tool name outranks a match within a name, which outranks a description match.
    private static func searchScore(of schema: ToolSpec, terms: [String]) -> Int {
        guard let name = toolName(of: schema)?.lowercased() else { return 0 }
        let function = schema["function"] as? [String: any Sendable]
        let description = (function?["description"] as? String)?.lowercased() ?? ""
        let nameWords = Set(name.split(separator: "_").map(String.init))
        return terms.reduce(0) { score, term in
            if term == name { return score + 100 }
            if nameWords.contains(term) { return score + 3 }
            if name.contains(term) { return score + 2 }
            return description.contains(term) ? score + 1 : score
        }
    }
}

public struct SearchToolsInput: Codable {
    public let query: String
    public let maxResults: Int?

    enum CodingKeys: String, CodingKey {
        case query
        case maxResults = "max_results"
    }

    public init(query: String, maxResults: Int? = nil) {
        self.query = query
        self.maxResults = maxResults
    }
}

public struct SearchToolsOutput: Codable {
    /// Names of the matching tools; the executor offers their full schemas in the tool list.
    public let tools: [String]

    public init(tools: [String]) {
        self.tools = tools
    }
}
