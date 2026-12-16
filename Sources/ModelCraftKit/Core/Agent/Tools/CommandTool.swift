//
//  CommandTool.swift
//  ModelCraft
//
//  Created by Hongshen on 28/1/26.
//

import Foundation
import SwiftData

import MLXLMCommon

struct ProjectScope: Sendable, Hashable {
    let id: UUID
    let title: String
    let workingDirectory: URL
    let rawWorkingDirectory: URL
}

enum ProjectToolContext {
    @TaskLocal static var projectID: UUID?
    @TaskLocal static var workingDirectory: URL?
    /// Extra writable directories authorized for this run alongside `workingDirectory`.
    @TaskLocal static var additionalWorkingDirectories: [URL] = []
    /// `Thread.directory` of the running thread; bound by `AgentExecutor.run` for every turn.
    @TaskLocal static var threadDirectory: URL = .temporaryDirectory
    @TaskLocal static var readOnlyFiles: [URL] = []
    /// Other registered projects authorized for file writes and command execution in this call.
    @TaskLocal static var authorizedProjectIDs: Set<UUID> = []

    /// Resolves symlinks on the deepest existing ancestor while preserving any non-existent tail.
    static func canonicalURL(for url: URL) -> URL {
        let standardized = url.standardizedFileURL
        var existing = standardized
        var trailing: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
            trailing.append(existing.lastPathComponent)
            existing.deleteLastPathComponent()
        }
        var resolved = existing.resolvingSymlinksInPath().standardizedFileURL
        for component in trailing.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.standardizedFileURL
    }

    static func containsPath(_ candidate: URL, inside root: URL) -> Bool {
        let candidateComponents = candidate.pathComponents
        let rootComponents = root.pathComponents
        return candidateComponents.count >= rootComponents.count
            && candidateComponents.starts(with: rootComponents)
    }

    @MainActor
    static func otherProjectScopes() throws -> [ProjectScope] {
        let projects = try ModelContainer.shared.mainContext.fetch(Project.fetch())
        return projects.compactMap { project in
            guard project.id != projectID, let directory = project.workingDirectory else {
                return nil
            }
            let raw = directory.standardizedFileURL
            return ProjectScope(
                id: project.id,
                title: project.title,
                workingDirectory: canonicalURL(for: raw),
                rawWorkingDirectory: raw
            )
        }
    }

    @MainActor
    static func projectScope(id: String) throws -> ProjectScope {
        let project = try ModelCraftTool.project(id: id)
        guard let directory = project.workingDirectory else {
            throw CommandToolError.projectHasNoWorkingDirectory(project.title)
        }
        let raw = directory.standardizedFileURL
        return ProjectScope(
            id: project.id,
            title: project.title,
            workingDirectory: canonicalURL(for: raw),
            rawWorkingDirectory: raw
        )
    }

    @MainActor
    static func allReadOnlyReferencePaths() throws -> [URL] {
        let projects = try ModelContainer.shared.mainContext.fetch(Project.fetch())
        let projectReferences = projects.flatMap(\.resources)
        let additionalCanonical = additionalWorkingDirectories.map(canonicalURL(for:))
        let resourceStoreCanonical = canonicalURL(for: ResourceStore.directory)
        let paths = (readOnlyFiles + projectReferences)
            .map(canonicalURL(for:))
            .filter { candidate in
                !additionalCanonical.contains(where: { containsPath(candidate, inside: $0) })
            }
        return Array(Set(paths + [resourceStoreCanonical]))
    }

    @MainActor
    static func allReadOnlyReferenceMatchPaths() throws -> [URL] {
        let projects = try ModelContainer.shared.mainContext.fetch(Project.fetch())
        let projectReferences = projects.flatMap(\.resources)
        let additionalCanonical = additionalWorkingDirectories.map(canonicalURL(for:))
        let filteredReferences = (readOnlyFiles + projectReferences).filter { candidate in
            let canonical = canonicalURL(for: candidate)
            return !additionalCanonical.contains(where: { containsPath(canonical, inside: $0) })
        }
        let paths = filteredReferences + [ResourceStore.directory]
        return Array(Set(paths.flatMap { [$0.standardizedFileURL, canonicalURL(for: $0)] }))
    }

    @MainActor
    static func sandboxPaths(authorizedProjectIDs: Set<UUID>) throws -> (
        unauthorizedPaths: [URL],
        authorizedWorkingDirectories: [URL],
        readOnlyPaths: [URL]
    ) {
        let projects = try ModelContainer.shared.mainContext.fetch(Project.fetch())
        let additionalCanonical = additionalWorkingDirectories.map(canonicalURL(for:))
        var unauthorized: [URL] = []
        var authorizedWorking: [URL] = additionalWorkingDirectories
        var readOnly: [URL] = readOnlyFiles.filter { candidate in
            let canonical = canonicalURL(for: candidate)
            return !additionalCanonical.contains(where: { containsPath(canonical, inside: $0) })
        } + [ResourceStore.directory]

        for project in projects {
            let coveredByAdditional = project.workingDirectory.map { dir in
                let canonical = canonicalURL(for: dir)
                return additionalCanonical.contains(where: { containsPath(canonical, inside: $0) })
            } ?? false

            if project.id == projectID {
                readOnly.append(contentsOf: project.resources.filter { candidate in
                    let canonical = canonicalURL(for: candidate)
                    return !additionalCanonical.contains(where: { containsPath(canonical, inside: $0) })
                })
            } else if authorizedProjectIDs.contains(project.id) || coveredByAdditional {
                if let workingDirectory = project.workingDirectory {
                    authorizedWorking.append(workingDirectory)
                }
                readOnly.append(contentsOf: project.resources.filter { candidate in
                    let canonical = canonicalURL(for: candidate)
                    return !additionalCanonical.contains(where: { containsPath(canonical, inside: $0) })
                })
            } else {
                if let workingDirectory = project.workingDirectory {
                    unauthorized.append(workingDirectory)
                }
                unauthorized.append(contentsOf: project.resources)
            }
        }

        return (
            unauthorizedPaths: Array(Set(unauthorized.map(canonicalURL(for:)))),
            authorizedWorkingDirectories: Array(Set(authorizedWorking.map(canonicalURL(for:)))),
            readOnlyPaths: Array(Set(readOnly.map(canonicalURL(for:))))
        )
    }

    static func commandReferencesDirectory(_ command: String, scope: ProjectScope) -> Bool {
        let candidates = Set([scope.workingDirectory.path, scope.rawWorkingDirectory.path])
        return candidates.contains { path in
            !path.isEmpty && containsBoundedPath(path, in: command)
        }
    }

    static func containsBoundedPath(_ path: String, in command: String) -> Bool {
        var searchStart = command.startIndex
        while let range = command.range(of: path, range: searchStart..<command.endIndex) {
            let leftOK: Bool
            if range.lowerBound == command.startIndex {
                leftOK = true
            } else {
                let before = command[command.index(before: range.lowerBound)]
                leftOK = before.isWhitespace || "\"'=:(,{".contains(before)
            }

            let rightOK: Bool
            if range.upperBound == command.endIndex {
                rightOK = true
            } else {
                let after = command[range.upperBound]
                rightOK = after == "/" || after.isWhitespace || "\"');:&|},".contains(after)
            }

            if leftOK && rightOK {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }
}

enum CommandTool {

    static let allTools: [any ToolProtocol] = [
        executeCommand
    ]

    @MainActor
    static func validateCommand(
        _ command: String,
        projectID: String?,
        allowUnapprovedOtherProjects: Bool
    ) throws -> URL {
        let targetDirectory: URL
        if let projectID {
            let scope = try ProjectToolContext.projectScope(id: projectID)
            if scope.id != ProjectToolContext.projectID,
               !allowUnapprovedOtherProjects,
               !ProjectToolContext.authorizedProjectIDs.contains(scope.id) {
                throw CommandToolError.unauthorizedProject(scope.title)
            }
            targetDirectory = scope.rawWorkingDirectory
        } else {
            targetDirectory = ProjectToolContext.workingDirectory ?? ProjectToolContext.threadDirectory
        }

        let readOnlyPaths = try ProjectToolContext.allReadOnlyReferenceMatchPaths()
        if !ReadOnlyCommandPolicy.allows(command),
           readOnlyPaths.contains(where: { ProjectToolContext.containsBoundedPath($0.path, in: command) }) {
            throw CommandToolError.readOnlyReference
        }

        return targetDirectory
    }

    @discardableResult
    static func executeCommand(
        _ command: String,
        projectID: String? = nil
    ) async throws -> CommandResult {
        try Task.checkCancellation()
        let authorizedIDs = ProjectToolContext.authorizedProjectIDs
        let targetDirectory = try await MainActor.run {
            try validateCommand(command, projectID: projectID, allowUnapprovedOtherProjects: false)
        }
        let sandbox = try await ProjectToolContext.sandboxPaths(authorizedProjectIDs: authorizedIDs)

        let process = Process()
        if sandbox.unauthorizedPaths.isEmpty {
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["sh", "-c", command]
        } else {
            // Enforce boundaries on the shell and its children after path resolution.
            // In Seatbelt, the last matching rule wins, so order rules from broadest to
            // narrowest path; at equal depth, denies follow allows so shared paths stay protected.
            enum SandboxRuleKind: Int {
                case allow = 0
                case denyWrite = 1
                case denyAll = 2

                var directive: String {
                    switch self {
                    case .allow: "allow file-read* file-write*"
                    case .denyWrite: "deny file-write*"
                    case .denyAll: "deny file-read* file-write*"
                    }
                }
            }

            var rules: [(url: URL, kind: SandboxRuleKind)] = []
            rules += sandbox.authorizedWorkingDirectories.map { ($0, .allow) }
            rules += sandbox.readOnlyPaths.map { ($0, .denyWrite) }
            rules += sandbox.unauthorizedPaths.map { ($0, .denyAll) }
            rules.sort { lhs, rhs in
                let lhsDepth = lhs.url.pathComponents.count
                let rhsDepth = rhs.url.pathComponents.count
                if lhsDepth != rhsDepth { return lhsDepth < rhsDepth }
                return lhs.kind.rawValue < rhs.kind.rawValue
            }

            var profile = "(version 1)(allow default)"
            var arguments: [String] = []
            for (index, rule) in rules.enumerated() {
                let key = "PROJECT_\(index)"
                profile += "(\(rule.kind.directive) (subpath (param \"\(key)\")))"
                arguments += ["-D", "\(key)=\(rule.url.path)"]
            }
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
            process.arguments = arguments + ["-p", profile, "/usr/bin/env", "sh", "-c", command]
        }
        process.currentDirectoryURL = targetDirectory
        
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        
        try process.run()

        let outputTask = Task.detached {
            try stdoutPipe.fileHandleForReading.readToEnd()
        }
        let errorTask = Task.detached {
            try stderrPipe.fileHandleForReading.readToEnd()
        }
        let terminationTask = Task.detached {
            process.waitUntilExit()
            return Int(process.terminationStatus)
        }

        return try await withTaskCancellationHandler {
            let outputData = try await outputTask.value
            let errorData = try await errorTask.value
            let exitCode = await terminationTask.value
            try Task.checkCancellation()

            let stdout = outputData.flatMap { String(data: $0, encoding: .utf8)} ?? ""
            let stderr = errorData.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            return CommandResult(stdout: stdout, stderr: stderr, exitCode: exitCode)
        } onCancel: {
            if process.isRunning {
                process.terminate()
            }
            try? stdoutPipe.fileHandleForReading.close()
            try? stderrPipe.fileHandleForReading.close()
        }
    }
    
    static let executeCommand = Tool<ExecuteCommandInput, ExecuteCommandOutput>(
        name: "execute_command",
        description: "Run one shell command from the current project's working folder (or this thread's folder when there is no working folder), or from another registered project's working folder by specifying project_id from list_projects. Returns stdout, stderr, and the process exit code. Do not use it to write or edit file contents; use apply_patch for text file changes and move_file for moving files or directories. Running a command in or accessing another registered project requires user approval; once a project is authorized in this conversation, commands can access and run in its working folder while unauthorized projects remain blocked. Project reference files are read-only and must not be changed or deleted.",
        parameters: [
            .required("command", type: .string, description: "The complete command string passed to `sh -c`. Use paths relative to the selected working folder or explicit absolute paths, include every required argument, and never modify a project reference file."),
            .optional("project_id", type: .string, description: "Optional project_id from list_projects whose working folder should be used as the command's working directory. Omit to run in the current project's working folder (or this thread's folder).")
        ]
    ) { input in
        
        let result = try await CommandTool.executeCommand(input.command, projectID: input.projectID)
        return ExecuteCommandOutput(
            stdout: result.stdout,
            stderr: result.stderr,
            exitCode: result.exitCode)
    }
}

struct CommandResult: Sendable {
    let stdout: String
    let stderr: String
    let exitCode: Int
}


struct ExecuteCommandInput: Codable {
    let command: String
    let projectID: String?

    enum CodingKeys: String, CodingKey {
        case command
        case projectID = "project_id"
    }
}

struct ExecuteCommandOutput: Codable {
    let stdout: String
    let stderr: String
    let exitCode: Int
}

enum CommandToolError: LocalizedError {
    case readOnlyReference
    case projectHasNoWorkingDirectory(String)
    case unauthorizedProject(String)

    var errorDescription: String? {
        switch self {
        case .readOnlyReference:
            "Project reference files are read-only."
        case .projectHasNoWorkingDirectory(let title):
            "Project '\(title)' has no working folder configured."
        case .unauthorizedProject(let title):
            "Cross-project access to '\(title)' has not been approved."
        }
    }
}
