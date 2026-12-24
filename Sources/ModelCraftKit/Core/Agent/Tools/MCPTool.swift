//
//  MCPTool.swift
//  ModelCraftKit
//

import Foundation
import MCP
import MLXLMCommon
import Synchronization
import System

/// HTTP connection target for a Streamable HTTP MCP server.
public struct MCPEndpoint: Sendable {
    public let url: URL
    public let headers: [String: String]
    public let streaming: Bool

    public init(url: URL, headers: [String: String] = [:], streaming: Bool = false) {
        self.url = url
        self.headers = headers
        self.streaming = streaming
    }

    public init(url: URL, bearerToken: String, streaming: Bool = false) {
        self.init(
            url: url,
            headers: ["Authorization": "Bearer \(bearerToken)"],
            streaming: streaming)
    }
}

/// Transport configuration for connecting to an MCP server.
public enum MCPTransport: Sendable {
    /// Streamable HTTP MCP server whose endpoint is resolved per connection.
    case http(@Sendable () async throws -> MCPEndpoint)

    /// Local command-line MCP server speaking JSON-RPC over stdin/stdout.
    case stdio(command: String, arguments: [String] = [], environment: [String: String] = [:])

    public static func http(
        url: URL,
        headers: [String: String] = [:],
        streaming: Bool = false
    ) -> MCPTransport {
        .http { MCPEndpoint(url: url, headers: headers, streaming: streaming) }
    }
}

/// An MCP server registered by a host client (such as desktop Connectors or CLI-configured servers).
public struct MCPServer: Identifiable, Sendable {
    /// Stable identifier used as the model-visible tool prefix (`<id>__<tool>`).
    public let id: String

    /// Human-readable server name used in tool status lines and error messages.
    public let name: String

    /// Optional description prepended to each tool's model-visible description so the model
    /// knows what this server owns without the user naming it.
    public let modelDescription: String?

    /// Location where the server's cached `tools/list` JSON is stored.
    public let cacheFileURL: URL

    /// Optional error message shown when the server refuses connections.
    public let unavailableMessage: String?

    /// Transport used to connect for tool discovery and execution.
    public let transport: MCPTransport

    /// Model-visible tool names are `<id>__<server tool name>`.
    public var toolNamePrefix: String { "\(id)__" }

    public init(
        id: String,
        name: String,
        modelDescription: String? = nil,
        cacheFileURL: URL? = nil,
        unavailableMessage: String? = nil,
        transport: MCPTransport
    ) {
        self.id = id
        self.name = name
        self.modelDescription = modelDescription
        self.cacheFileURL = cacheFileURL
            ?? URL.storageDirectory.appending(path: "MCP/\(id).json")
        self.unavailableMessage = unavailableMessage
        self.transport = transport
    }
}

/// Generic MCP client foundation for host-registered MCP servers.
/// Installing a server caches its tool list so every request offers consistent schemas
/// whether or not the server is currently running.
public enum MCPTool {

    public struct ToolSummary: Identifiable, Hashable, Sendable {
        public let name: String
        public let title: String
        public let isReadOnly: Bool
        public let isDestructive: Bool

        public var id: String { name }
    }

    private static let servers = Mutex<[MCPServer]>([])

    // MARK: Registration

    public static func register(_ server: MCPServer) {
        servers.withLock { list in
            if let index = list.firstIndex(where: { $0.id == server.id }) {
                list[index] = server
            } else {
                list.append(server)
            }
        }
    }

    public static func register(_ newServers: [MCPServer]) {
        servers.withLock { list in
            for server in newServers {
                if let index = list.firstIndex(where: { $0.id == server.id }) {
                    list[index] = server
                } else {
                    list.append(server)
                }
            }
        }
    }

    public static func unregister(id: String) {
        servers.withLock { list in
            list.removeAll { $0.id == id }
        }
    }

    public static var registeredServers: [MCPServer] {
        servers.withLock { $0 }
    }

    public static func server(id: String) -> MCPServer? {
        servers.withLock { list in
            list.first { $0.id == id }
        }
    }

    public static func server(forToolName toolName: String) -> MCPServer? {
        guard let separator = toolName.range(of: "__") else { return nil }
        let id = String(toolName[..<separator.lowerBound])
        return server(id: id)
    }

    // MARK: Installation & Cache

    public static func isInstalled(_ server: MCPServer) -> Bool {
        FileManager.default.fileExists(atPath: server.cacheFileURL.path)
    }

    public static func installedToolSummaries(of server: MCPServer) -> [ToolSummary] {
        installedTools(of: server).map { tool in
            let isReadOnly = tool.annotations.readOnlyHint == true
            return ToolSummary(
                name: tool.name,
                title: displayTitle(of: tool),
                isReadOnly: isReadOnly,
                isDestructive: !isReadOnly && tool.annotations.destructiveHint == true)
        }
    }

    /// Connects to the MCP server, fetches all tools across pagination, and caches them on disk.
    public static func install(_ server: MCPServer) async throws {
        let tools = try await withClient(for: server) { client in
            var tools: [MCP.Tool] = []
            var cursor: String?
            repeat {
                let page = try await client.listTools(cursor: cursor)
                tools += page.tools
                cursor = page.nextCursor
            } while cursor != nil
            return tools
        }
        let url = server.cacheFileURL
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(tools).write(to: url, options: .atomic)
    }

    public static func uninstall(_ server: MCPServer) throws {
        try FileManager.default.removeItem(at: server.cacheFileURL)
    }

    // MARK: Schemas & Metadata

    public static func allSchemas() -> [ToolSpec] {
        registeredServers.flatMap(schemas(of:))
    }

    public static func schemas(of server: MCPServer) -> [ToolSpec] {
        installedTools(of: server).map { tool -> ToolSpec in
            let rawDescription = tool.description ?? tool.annotations.title ?? tool.name
            let description: String
            if let prefix = server.modelDescription, !prefix.isEmpty {
                description = "\(prefix)\n\(rawDescription)"
            } else {
                description = rawDescription
            }
            return [
                "type": "function",
                "function": [
                    "name": server.toolNamePrefix + tool.name,
                    "description": description,
                    "parameters": sendable(tool.inputSchema) ?? [String: any Sendable](),
                ] as [String: any Sendable],
            ]
        }
    }

    public static func toolTitle(for toolName: String) -> String? {
        guard let server = server(forToolName: toolName) else { return nil }
        let name = String(toolName.dropFirst(server.toolNamePrefix.count))
        if let tool = installedTools(of: server).first(where: { $0.name == name }) {
            return displayTitle(of: tool)
        }
        guard !name.isEmpty else { return nil }
        return humanizedName(name)
    }

    /// Only tools the server marks read-only run without the user's approval.
    public static func isReadOnly(toolName: String) -> Bool {
        guard let server = server(forToolName: toolName) else { return false }
        let name = String(toolName.dropFirst(server.toolNamePrefix.count))
        return installedTools(of: server)
            .first { $0.name == name }?
            .annotations.readOnlyHint == true
    }

    /// Tools the server marks destructive require a fresh approval each time.
    public static func isDestructive(toolName: String) -> Bool {
        guard let server = server(forToolName: toolName) else { return false }
        let name = String(toolName.dropFirst(server.toolNamePrefix.count))
        guard let tool = installedTools(of: server).first(where: { $0.name == name }) else {
            return false
        }
        return tool.annotations.readOnlyHint != true && tool.annotations.destructiveHint == true
    }

    // MARK: Execution

    public static func call(
        _ toolCall: ToolCall,
        server: MCPServer
    ) async throws -> (CallToolResult, MLXLMCommon.Chat.Message) {
        let name = String(toolCall.function.name.dropFirst(server.toolNamePrefix.count))
        let arguments = try JSONDecoder().decode(
            [String: MCP.Value].self,
            from: JSONEncoder().encode(toolCall.function.arguments))
        let response = try await withClient(for: server) { client in
            let response: (content: [MCP.Tool.Content], isError: Bool?) =
                try await client.callTool(name: name, arguments: arguments)
            return response
        }

        var result = CallToolResult()
        result.isError = response.isError ?? false
        var texts: [String] = []
        for content in response.content {
            switch content {
            case .text(let text, _, _):
                result.content.append(.text(TextContent(text: text)))
                texts.append(text)
            case .image(let data, let mimeType, _, _):
                result.content.append(.image(ImageContent(data: data, mimeType: mimeType)))
                texts.append("[\(mimeType) image]")
            case .audio(let data, let mimeType, _, _):
                result.content.append(.audio(AudioContent(data: data, mimeType: mimeType)))
                texts.append("[\(mimeType) audio]")
            case .resource(let resource, _, _):
                let text = resource.text ?? "[\(resource.mimeType ?? "binary") resource]"
                result.content.append(.text(TextContent(text: text)))
                texts.append("\(resource.uri)\n\(text)")
            case .resourceLink(let uri, let name, let title, let description, let mimeType, _):
                if let url = URL(string: uri) {
                    result.content.append(.resourceLink(ResourceLink(
                        name: name, title: title ?? name, url: url,
                        description: description, mimeType: mimeType)))
                }
                texts.append("\(title ?? name): \(uri)")
            }
        }
        return (result, .tool(texts.joined(separator: "\n")))
    }

    // MARK: Internals

    private static func installedTools(of server: MCPServer) -> [MCP.Tool] {
        guard let data = try? Data(contentsOf: server.cacheFileURL) else { return [] }
        return (try? JSONDecoder().decode([MCP.Tool].self, from: data)) ?? []
    }

    private static func displayTitle(of tool: MCP.Tool) -> String {
        if let title = tool.title, !title.isEmpty { return title }
        if let title = tool.annotations.title, !title.isEmpty { return title }
        return humanizedName(tool.name)
    }

    private static func humanizedName(_ name: String) -> String {
        let words = name.replacingOccurrences(of: "_", with: " ")
        guard let first = words.first else { return name }
        return first.uppercased() + words.dropFirst()
    }

    private static func unavailableError(for server: MCPServer) -> MCPToolError {
        .serverUnavailable(
            server.unavailableMessage
                ?? String(localized: "\(server.name) is not accepting connections."))
    }

    /// One connection per operation.
    private static func withClient<T>(
        for server: MCPServer,
        _ body: (MCP.Client) async throws -> T
    ) async throws -> T {
        let clientName = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "ModelCraft"
        let clientVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let client = MCP.Client(name: clientName, version: clientVersion)

        switch server.transport {
        case .http(let resolveEndpoint):
            let endpoint = try await resolveEndpoint()
            let headers = endpoint.headers
            let transport = HTTPClientTransport(
                endpoint: endpoint.url,
                streaming: endpoint.streaming,
                requestModifier: { request in
                    var request = request
                    for (field, value) in headers {
                        request.setValue(value, forHTTPHeaderField: field)
                    }
                    return request
                })
            return try await runSession(client: client, transport: transport, server: server, body)

        case .stdio(let command, let arguments, let environment):
            let process = Process()
            if command.contains("/") {
                process.executableURL = URL(fileURLWithPath: (command as NSString).expandingTildeInPath)
                process.arguments = arguments
            } else {
                process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                process.arguments = [command] + arguments
            }
            var mergedEnvironment = ProcessInfo.processInfo.environment
            for (key, value) in environment {
                mergedEnvironment[key] = value
            }
            process.environment = mergedEnvironment

            let stdinPipe = Pipe()
            let stdoutPipe = Pipe()
            process.standardInput = stdinPipe
            process.standardOutput = stdoutPipe
            process.standardError = FileHandle.nullDevice

            do {
                try process.run()
            } catch {
                throw unavailableError(for: server)
            }
            // Close child-owned ends in parent so EOF propagates cleanly if the child exits.
            try? stdinPipe.fileHandleForReading.close()
            try? stdoutPipe.fileHandleForWriting.close()

            let transport = StdioTransport(
                input: FileDescriptor(rawValue: stdoutPipe.fileHandleForReading.fileDescriptor),
                output: FileDescriptor(rawValue: stdinPipe.fileHandleForWriting.fileDescriptor))

            defer {
                try? stdinPipe.fileHandleForWriting.close()
                try? stdoutPipe.fileHandleForReading.close()
                if process.isRunning {
                    process.terminate()
                }
            }
            return try await runSession(client: client, transport: transport, server: server, body)
        }
    }

    private static func runSession<T>(
        client: MCP.Client,
        transport: any MCP.Transport,
        server: MCPServer,
        _ body: (MCP.Client) async throws -> T
    ) async throws -> T {
        do {
            do {
                try await client.connect(transport: transport)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw unavailableError(for: server)
            }
            let result = try await body(client)
            await client.disconnect()
            return result
        } catch {
            await client.disconnect()
            throw error
        }
    }

    /// Model templates take JSON Schema as nested Swift values.
    private static func sendable(_ value: MCP.Value) -> (any Sendable)? {
        switch value {
        case .null: nil
        case .bool(let value): value
        case .int(let value): value
        case .double(let value): value
        case .string(let value): value
        case .data(_, let value): value.base64EncodedString()
        case .array(let values): values.compactMap(sendable)
        case .object(let object): object.compactMapValues(sendable)
        }
    }
}

public enum MCPToolError: LocalizedError, Sendable {
    case serverUnavailable(String)

    public var errorDescription: String? {
        switch self {
        case .serverUnavailable(let message):
            message
        }
    }
}
