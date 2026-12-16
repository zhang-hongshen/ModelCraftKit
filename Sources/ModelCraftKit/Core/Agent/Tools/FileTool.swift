//
//  FileTool.swift
//  ModelCraft
//
//  Created by Hongshen on 26/1/26.
//

import Foundation
import MLXLMCommon

enum FileTool {

    static let allTools: [any ToolProtocol] = [
        readFile,
        applyPatch,
        moveFile,
        listDirectory
    ]

    static func readFile(_ path: String) throws -> String {
        try Task.checkCancellation()

        let url = fileURL(for: path)
        let data = try Data(contentsOf: url)

        try Task.checkCancellation()
        return String(decoding: data, as: UTF8.self)
    }

    static func listDirectory(_ path: String) throws -> [DirectoryEntry] {
        try Task.checkCancellation()

        let url = fileURL(for: path)
        return try FileManager.default.contentsOfDirectory(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey]
        ).map { itemURL in
            try Task.checkCancellation()
            return DirectoryEntry(
                name: itemURL.lastPathComponent,
                path: itemURL.path,
                isDirectory: try itemURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            )
        }.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    static func applyPatch(
        _ patch: String,
        otherProjects: [ProjectScope],
        readOnlyReferences: [URL]
    ) throws -> [String] {
        let (staged, changedPaths) = try stagePatch(
            patch,
            otherProjects: otherProjects,
            readOnlyReferences: readOnlyReferences,
            allowUnapprovedOtherProjects: false)

        // Validate every operation first, then mutate the filesystem.
        // Write new/updated files before deleting old ones so moves do not lose data on failure,
        // while handling case-only renames on case-insensitive filesystems after removing the old name.
        var writes: [(URL, String)] = []
        var removals: [URL] = []
        for (url, content) in staged {
            if let content {
                writes.append((url, content))
            } else {
                removals.append(url)
            }
        }

        let removalPathsLower = Set(removals.map { $0.standardizedFileURL.path.lowercased() })
        let normalWrites = writes.filter { !removalPathsLower.contains($0.0.standardizedFileURL.path.lowercased()) }
        let caseRenamedWrites = writes.filter { removalPathsLower.contains($0.0.standardizedFileURL.path.lowercased()) }

        func writeFile(_ url: URL, content: String) throws {
            try Task.checkCancellation()
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(content.utf8).write(to: url, options: .atomic)
        }

        for (url, content) in normalWrites {
            try writeFile(url, content: content)
        }
        for url in removals {
            try Task.checkCancellation()
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
        for (url, content) in caseRenamedWrites {
            try writeFile(url, content: content)
        }

        try Task.checkCancellation()
        return changedPaths
    }

    /// Runs every check `applyPatch` performs without changing any file, so a patch that
    /// cannot apply fails before the user is asked to approve it.
    static func validatePatch(
        _ patch: String,
        otherProjects: [ProjectScope],
        readOnlyReferences: [URL],
        allowUnapprovedOtherProjects: Bool = false
    ) throws {
        _ = try stagePatch(
            patch,
            otherProjects: otherProjects,
            readOnlyReferences: readOnlyReferences,
            allowUnapprovedOtherProjects: allowUnapprovedOtherProjects)
    }

    @discardableResult
    static func validateMove(
        from source: String,
        to destination: String,
        overwrite: Bool,
        otherProjects: [ProjectScope],
        readOnlyReferences: [URL],
        allowUnapprovedOtherProjects: Bool = false
    ) throws -> (sourceURL: URL, destinationURL: URL, isCaseOnlyRename: Bool) {
        try Task.checkCancellation()
        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw FileToolError.invalidMove("Source and destination paths must not be empty.")
        }

        let sourceURL = fileURL(for: source)
        let destinationURL = fileURL(for: destination)

        var sourceIsDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: sourceURL.path, isDirectory: &sourceIsDirectory) else {
            throw FileToolError.fileNotFound(source)
        }

        let canonicalSource = ProjectToolContext.canonicalURL(for: sourceURL)
        let canonicalDestination = ProjectToolContext.canonicalURL(for: destinationURL)
        let isCaseOnlyRename =
            sourceURL.standardizedFileURL.path.caseInsensitiveCompare(destinationURL.standardizedFileURL.path) == .orderedSame
            && sourceURL.standardizedFileURL.path != destinationURL.standardizedFileURL.path

        if !isCaseOnlyRename && canonicalSource == canonicalDestination {
            throw FileToolError.invalidMove("Source and destination are the same path.")
        }

        if sourceIsDirectory.boolValue,
           !isCaseOnlyRename,
           ProjectToolContext.containsPath(canonicalDestination, inside: canonicalSource) {
            throw FileToolError.invalidMove("Cannot move a directory into itself.")
        }

        try ensureWritable(
            sourceURL,
            isDirectoryMutation: true,
            otherProjects: otherProjects,
            readOnlyReferences: readOnlyReferences,
            allowUnapprovedOtherProjects: allowUnapprovedOtherProjects)
        try ensureWritable(
            destinationURL,
            isDirectoryMutation: false,
            otherProjects: otherProjects,
            readOnlyReferences: readOnlyReferences,
            allowUnapprovedOtherProjects: allowUnapprovedOtherProjects)

        if !isCaseOnlyRename {
            var destinationIsDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: destinationURL.path, isDirectory: &destinationIsDirectory) {
                guard overwrite else {
                    throw FileToolError.fileAlreadyExists(destination)
                }
                guard !destinationIsDirectory.boolValue && !sourceIsDirectory.boolValue else {
                    throw FileToolError.invalidMove("Cannot overwrite a directory or replace a file with a directory.")
                }
            }
        }

        return (sourceURL, destinationURL, isCaseOnlyRename)
    }

    static func moveFile(
        from source: String,
        to destination: String,
        overwrite: Bool,
        otherProjects: [ProjectScope],
        readOnlyReferences: [URL]
    ) throws -> MoveFileOutput {
        let (sourceURL, destinationURL, isCaseOnlyRename) = try validateMove(
            from: source,
            to: destination,
            overwrite: overwrite,
            otherProjects: otherProjects,
            readOnlyReferences: readOnlyReferences,
            allowUnapprovedOtherProjects: false)

        try Task.checkCancellation()
        try FileManager.default.createDirectory(
            at: destinationURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        if isCaseOnlyRename {
            let temporaryURL = sourceURL
                .deletingLastPathComponent()
                .appendingPathComponent(".modelcraft-move-\(UUID().uuidString)")
            try FileManager.default.moveItem(at: sourceURL, to: temporaryURL)
            do {
                try FileManager.default.moveItem(at: temporaryURL, to: destinationURL)
            } catch {
                try? FileManager.default.moveItem(at: temporaryURL, to: sourceURL)
                throw error
            }
        } else {
            if overwrite, FileManager.default.fileExists(atPath: destinationURL.path) {
                try FileManager.default.removeItem(at: destinationURL)
            }
            try FileManager.default.moveItem(at: sourceURL, to: destinationURL)
        }

        try Task.checkCancellation()
        return MoveFileOutput(
            success: true,
            source: sourceURL.path,
            destination: destinationURL.path)
    }

    private static func stagePatch(
        _ patch: String,
        otherProjects: [ProjectScope],
        readOnlyReferences: [URL],
        allowUnapprovedOtherProjects: Bool
    ) throws -> (staged: [URL: String?], changedPaths: [String]) {
        try Task.checkCancellation()

        let operations = try PatchParser.parse(patch)
        var staged: [URL: String?] = [:]
        var changedPaths: [String] = []

        for operation in operations {
            try Task.checkCancellation()

            switch operation {
            case .add(let path, let content):
                let url = fileURL(for: path)
                try ensureWritable(
                    url,
                    isDirectoryMutation: false,
                    otherProjects: otherProjects,
                    readOnlyReferences: readOnlyReferences,
                    allowUnapprovedOtherProjects: allowUnapprovedOtherProjects)

                if let existing = staged[url] {
                    guard existing == nil else {
                        throw FileToolError.fileAlreadyExists(path)
                    }
                } else {
                    guard !FileManager.default.fileExists(atPath: url.path) else {
                        throw FileToolError.fileAlreadyExists(path)
                    }
                }

                staged[url] = content
                if !changedPaths.contains(path) {
                    changedPaths.append(path)
                }

            case .update(let path, let destinationPath, let chunks):
                let url = fileURL(for: path)
                try ensureWritable(
                    url,
                    isDirectoryMutation: destinationPath != nil,
                    otherProjects: otherProjects,
                    readOnlyReferences: readOnlyReferences,
                    allowUnapprovedOtherProjects: allowUnapprovedOtherProjects)

                let current: String
                if let stagedValue = staged[url] {
                    guard let stagedValue else {
                        throw FileToolError.fileNotFound(path)
                    }
                    current = stagedValue
                } else {
                    guard FileManager.default.fileExists(atPath: url.path) else {
                        throw FileToolError.fileNotFound(path)
                    }
                    current = try readFile(path)
                }

                let updated = chunks.isEmpty
                    ? current
                    : try PatchApplier.apply(chunks, to: current, path: path)

                if let destinationPath {
                    let destinationURL = fileURL(for: destinationPath)
                    if destinationURL == url {
                        staged[url] = updated
                        if !changedPaths.contains(path) {
                            changedPaths.append(path)
                        }
                    } else {
                        try ensureWritable(
                            destinationURL,
                            isDirectoryMutation: false,
                            otherProjects: otherProjects,
                            readOnlyReferences: readOnlyReferences,
                            allowUnapprovedOtherProjects: allowUnapprovedOtherProjects)

                        let isCaseOnlyRename =
                            url.standardizedFileURL.path.caseInsensitiveCompare(destinationURL.standardizedFileURL.path) == .orderedSame
                            && url.standardizedFileURL.path != destinationURL.standardizedFileURL.path

                        if let stagedDest = staged[destinationURL] {
                            guard stagedDest == nil else {
                                throw FileToolError.fileAlreadyExists(destinationPath)
                            }
                        } else if !isCaseOnlyRename, FileManager.default.fileExists(atPath: destinationURL.path) {
                            throw FileToolError.fileAlreadyExists(destinationPath)
                        }

                        staged[url] = .some(nil)
                        staged[destinationURL] = updated
                        if !changedPaths.contains(destinationPath) {
                            changedPaths.append(destinationPath)
                        }
                    }
                } else {
                    staged[url] = updated
                    if !changedPaths.contains(path) {
                        changedPaths.append(path)
                    }
                }

            case .delete(let path):
                let url = fileURL(for: path)
                try ensureWritable(
                    url,
                    isDirectoryMutation: true,
                    otherProjects: otherProjects,
                    readOnlyReferences: readOnlyReferences,
                    allowUnapprovedOtherProjects: allowUnapprovedOtherProjects)

                if let stagedValue = staged[url] {
                    guard stagedValue != nil else {
                        throw FileToolError.fileNotFound(path)
                    }
                } else {
                    guard FileManager.default.fileExists(atPath: url.path) else {
                        throw FileToolError.fileNotFound(path)
                    }
                }

                staged[url] = .some(nil)
                if !changedPaths.contains(path) {
                    changedPaths.append(path)
                }
            }
        }

        return (staged, changedPaths)
    }

    static func fileURL(for path: String) -> URL {
        URL(
            fileURLWithPath: (path as NSString).expandingTildeInPath,
            relativeTo: ProjectToolContext.workingDirectory ?? ProjectToolContext.threadDirectory
        ).standardizedFileURL
    }

    private static func ensureWritable(
        _ url: URL,
        isDirectoryMutation: Bool,
        otherProjects: [ProjectScope],
        readOnlyReferences: [URL],
        allowUnapprovedOtherProjects: Bool
    ) throws {
        let candidate = ProjectToolContext.canonicalURL(for: url)
        let workingDirectory = ProjectToolContext.workingDirectory.map(ProjectToolContext.canonicalURL(for:))
        let additionalDirectories = ProjectToolContext.additionalWorkingDirectories.map(ProjectToolContext.canonicalURL(for:))

        for reference in readOnlyReferences {
            if ProjectToolContext.containsPath(candidate, inside: reference)
                || (isDirectoryMutation && ProjectToolContext.containsPath(reference, inside: candidate)) {
                throw FileToolError.readOnlyReference
            }
        }

        if isDirectoryMutation {
            if let workingDirectory, ProjectToolContext.containsPath(workingDirectory, inside: candidate) {
                throw FileToolError.cannotModifyProjectRoot
            }
            for additional in additionalDirectories where ProjectToolContext.containsPath(additional, inside: candidate) {
                throw FileToolError.cannotModifyProjectRoot
            }
            for scope in otherProjects where ProjectToolContext.containsPath(scope.workingDirectory, inside: candidate) {
                throw FileToolError.cannotModifyProjectRoot
            }
        }

        if additionalDirectories.contains(where: { ProjectToolContext.containsPath(candidate, inside: $0) }) {
            return
        }

        let matchedOtherProjects = otherProjects.filter {
            ProjectToolContext.containsPath(candidate, inside: $0.workingDirectory)
        }
        if !matchedOtherProjects.isEmpty {
            if !allowUnapprovedOtherProjects {
                let unauthorized = matchedOtherProjects.filter {
                    !ProjectToolContext.authorizedProjectIDs.contains($0.id)
                }
                if !unauthorized.isEmpty {
                    throw FileToolError.unauthorizedOtherProject(unauthorized.map(\.title))
                }
            }
            return
        }

        if let workingDirectory {
            guard ProjectToolContext.containsPath(candidate, inside: workingDirectory) else {
                throw FileToolError.outsideWorkingDirectory
            }
            return
        }
    }

    static let readFile = Tool<ReadFileInput, ReadFileOutput>(
        name: ToolNames.readFile,
        description: "Reads text from a file. Relative paths resolve from the current project's working folder, or this thread's folder when no working folder is configured. Returns the complete file unless a line range is specified.",
        parameters: [
            .required("path", type: .string, description: "The absolute path, or a path relative to the current project's working folder (this thread's folder when no working folder is configured)."),
            .optional("start_line", type: .int, description: "The first line to return, starting from 1."),
            .optional("line_count", type: .int, description: "The maximum number of lines to return.")
        ]
    ) { input in
        let content = try FileTool.readFile(input.path)

        guard input.startLine != nil || input.lineCount != nil else {
            return ReadFileOutput(content: content)
        }

        let startLine = input.startLine ?? 1
        guard startLine > 0, input.lineCount.map({ $0 > 0 }) ?? true else {
            throw FileToolError.invalidLineRange
        }

        let lines = content.components(separatedBy: "\n")
        guard startLine <= lines.count else {
            throw FileToolError.lineOutOfRange
        }

        let startIndex = startLine - 1
        let endIndex = input.lineCount.map {
            startIndex + min($0, lines.count - startIndex)
        } ?? lines.count

        return ReadFileOutput(
            content: lines[startIndex..<endIndex].joined(separator: "\n")
        )
    }

    static let applyPatch = Tool<ApplyPatchInput, ApplyPatchOutput>(
        name: ToolNames.applyPatch,
        description: """
        Applies a patch to text files in the current project's working folder, or in another registered project's working folder using absolute paths from list_projects or search_projects. Use this for text file creation, modification, deletion, and moving text files with optional edits. For moving whole files, binary assets, or directories without editing text, use move_file.

        Patch format:
        *** Begin Patch
        *** Add File: path
        +new file content
        *** Update File: path
        *** Move to: optional_new_path
        @@ optional context
         unchanged line
        -old line
        +new line
        *** Delete File: path
        *** End Patch

        Multiple files and multiple update chunks may be included in one patch. Update chunks must match exactly once; chunks may be omitted when `*** Move to:` is present to move a text file unchanged. Missing parent directories are created automatically. Changes affecting another registered project require user approval. Project reference files are always read-only. The patch is fully validated before any file is changed.
        """,
        parameters: [
            .required("patch", type: .string, description: "The complete apply_patch document.")
        ]
    ) { input in
        let (otherProjects, readOnlyReferences) = try await MainActor.run {
            (try ProjectToolContext.otherProjectScopes(),
             try ProjectToolContext.allReadOnlyReferencePaths())
        }
        let paths = try FileTool.applyPatch(
            input.patch,
            otherProjects: otherProjects,
            readOnlyReferences: readOnlyReferences)
        return ApplyPatchOutput(success: true, paths: paths)
    }

    static let moveFile = Tool<MoveFileInput, MoveFileOutput>(
        name: ToolNames.moveFile,
        description: "Move or rename a file or directory within the current project's working folder or across registered projects' working folders. Use this to relocate whole files, binary assets, or directories without rewriting their contents; use apply_patch with `*** Move to:` when moving a text file while also editing it. Relative paths resolve from the current project's working folder (or this thread's folder when no working folder is configured). Use absolute paths from list_projects or search_projects for other projects. Missing destination parent directories are created automatically. Moving from or to another registered project requires user approval. Project reference files are read-only and cannot be moved or overwritten, and a project's root working folder cannot be moved. Returns the standardized source and destination paths.",
        parameters: [
            .required("source", type: .string, description: "The existing file or directory path to move, either absolute or relative to the current working folder."),
            .required("destination", type: .string, description: "The full destination path including the target file or directory name, either absolute or relative to the current working folder."),
            .optional("overwrite", type: .bool, description: "Whether to replace an existing regular file at destination. Defaults to false. Never overwrites a directory or a read-only reference file.")
        ]
    ) { input in
        let (otherProjects, readOnlyReferences) = try await MainActor.run {
            (try ProjectToolContext.otherProjectScopes(),
             try ProjectToolContext.allReadOnlyReferencePaths())
        }
        return try FileTool.moveFile(
            from: input.source,
            to: input.destination,
            overwrite: input.overwrite ?? false,
            otherProjects: otherProjects,
            readOnlyReferences: readOnlyReferences)
    }

    static let listDirectory = Tool<ListDirectoryInput, ListDirectoryOutput>(
        name: ToolNames.listDirectory,
        description: "List the direct children of one local directory without recursively reading descendants. Relative paths resolve from the current project's working folder, or this thread's folder when no working folder is configured. Returns each child's name, path, and whether it is a directory.",
        parameters: [
            .optional("path", type: .string, description: "The absolute path, or a path relative to the current project's working folder (this thread's folder when no working folder is configured). Omit it to list that default directory.")
        ]
    ) { input in
        let entries = try FileTool.listDirectory(input.path ?? "")
        return ListDirectoryOutput(entries: entries)
    }
}

private enum PatchOperation {
    case add(path: String, content: String)
    case update(path: String, destinationPath: String?, chunks: [PatchChunk])
    case delete(path: String)
}

private struct PatchChunk {
    let context: String?
    let lines: [PatchLine]
}

private enum PatchLine {
    case context(String)
    case remove(String)
    case add(String)
}

private enum PatchParser {

    static func parse(_ patch: String) throws -> [PatchOperation] {
        var lines = patch
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
        // Models often end the document with a newline after `*** End Patch`.
        while lines.last == "" {
            lines.removeLast()
        }

        guard lines.first == "*** Begin Patch",
              lines.last == "*** End Patch" else {
            throw FileToolError.invalidPatch("Patch must start with '*** Begin Patch' and end with '*** End Patch'.")
        }

        var index = 1
        var operations: [PatchOperation] = []

        while index < lines.count - 1 {
            let line = lines[index]

            if line.hasPrefix("*** Add File: ") {
                let path = String(line.dropFirst("*** Add File: ".count))
                guard !path.isEmpty else {
                    throw FileToolError.invalidPatch("Add File path is empty.")
                }

                index += 1
                var contentLines: [String] = []

                while index < lines.count - 1, !lines[index].hasPrefix("*** ") {
                    // Models often drop the '+' on blank lines; an empty line can only
                    // mean an empty content line.
                    if lines[index].isEmpty {
                        contentLines.append("")
                        index += 1
                        continue
                    }
                    guard lines[index].hasPrefix("+") else {
                        throw FileToolError.invalidPatch("Every Add File content line must start with '+'.")
                    }
                    contentLines.append(String(lines[index].dropFirst()))
                    index += 1
                }

                operations.append(.add(path: path, content: contentLines.joined(separator: "\n")))
                continue
            }

            if line.hasPrefix("*** Delete File: ") {
                let path = String(line.dropFirst("*** Delete File: ".count))
                guard !path.isEmpty else {
                    throw FileToolError.invalidPatch("Delete File path is empty.")
                }

                operations.append(.delete(path: path))
                index += 1
                continue
            }

            if line.hasPrefix("*** Update File: ") {
                let path = String(line.dropFirst("*** Update File: ".count))
                guard !path.isEmpty else {
                    throw FileToolError.invalidPatch("Update File path is empty.")
                }

                index += 1
                var destinationPath: String?
                if index < lines.count - 1, lines[index].hasPrefix("*** Move to: ") {
                    let target = String(lines[index].dropFirst("*** Move to: ".count))
                    guard !target.isEmpty else {
                        throw FileToolError.invalidPatch("Move to path is empty.")
                    }
                    destinationPath = target
                    index += 1
                }

                var chunks: [PatchChunk] = []

                while index < lines.count - 1, !lines[index].hasPrefix("*** ") {
                    guard lines[index].hasPrefix("@@") else {
                        throw FileToolError.invalidPatch("Update File chunks must start with '@@'.")
                    }

                    let header = String(lines[index].dropFirst(2)).trimmingCharacters(in: .whitespaces)
                    let context = header.isEmpty ? nil : header
                    index += 1

                    var patchLines: [PatchLine] = []
                    while index < lines.count - 1,
                          !lines[index].hasPrefix("@@"),
                          !lines[index].hasPrefix("*** ") {
                        let patchLine = lines[index]

                        // A blank line is an unchanged empty line whose leading space
                        // was dropped.
                        guard let marker = patchLine.first else {
                            patchLines.append(.context(""))
                            index += 1
                            continue
                        }

                        let text = String(patchLine.dropFirst())
                        switch marker {
                        case " ":
                            patchLines.append(.context(text))
                        case "-":
                            patchLines.append(.remove(text))
                        case "+":
                            patchLines.append(.add(text))
                        default:
                            throw FileToolError.invalidPatch("Update lines must start with ' ', '-' or '+'.")
                        }

                        index += 1
                    }

                    guard patchLines.contains(where: {
                        if case .remove = $0 { return true }
                        if case .add = $0 { return true }
                        return false
                    }) else {
                        throw FileToolError.invalidPatch("Update chunk contains no changes.")
                    }

                    chunks.append(PatchChunk(context: context, lines: patchLines))
                }

                guard !chunks.isEmpty || destinationPath != nil else {
                    throw FileToolError.invalidPatch("Update File contains no chunks.")
                }

                operations.append(.update(path: path, destinationPath: destinationPath, chunks: chunks))
                continue
            }

            throw FileToolError.invalidPatch("Unknown patch directive: \(line)")
        }

        guard !operations.isEmpty else {
            throw FileToolError.invalidPatch("Patch contains no operations.")
        }

        return operations
    }
}

private enum PatchApplier {

    static func apply(_ chunks: [PatchChunk], to content: String, path: String) throws -> String {
        var lines = content.components(separatedBy: "\n")

        for chunk in chunks {
            let oldLines = chunk.lines.compactMap { line -> String? in
                switch line {
                case .context(let text), .remove(let text):
                    return text
                case .add:
                    return nil
                }
            }

            let newLines = chunk.lines.compactMap { line -> String? in
                switch line {
                case .context(let text), .add(let text):
                    return text
                case .remove:
                    return nil
                }
            }

            guard !oldLines.isEmpty else {
                throw FileToolError.invalidPatch("Update chunk for '\(path)' has no matchable context.")
            }

            let searchStart: Int
            if let context = chunk.context {
                guard let anchor = lines.firstIndex(where: { $0.contains(context) }) else {
                    throw FileToolError.patchContextNotFound(path: path, context: context)
                }
                searchStart = anchor
            } else {
                searchStart = 0
            }

            let matches = matchingRanges(of: oldLines, in: lines, startingAt: searchStart)

            guard matches.count == 1, let range = matches.first else {
                throw FileToolError.patchExpectedOneMatch(
                    path: path,
                    actual: matches.count
                )
            }

            lines.replaceSubrange(range, with: newLines)
        }

        return lines.joined(separator: "\n")
    }

    private static func matchingRanges(
        of needle: [String],
        in haystack: [String],
        startingAt start: Int
    ) -> [Range<Int>] {
        guard !needle.isEmpty, haystack.count >= needle.count, start < haystack.count else {
            return []
        }

        let lastStart = haystack.count - needle.count
        guard start <= lastStart else {
            return []
        }

        var matches: [Range<Int>] = []

        for index in start...lastStart {
            let range = index..<(index + needle.count)
            if Array(haystack[range]) == needle {
                matches.append(range)
            }
        }

        return matches
    }
}

enum FileToolError: LocalizedError {
    case outsideWorkingDirectory
    case unauthorizedOtherProject([String])
    case cannotModifyProjectRoot
    case readOnlyReference
    case invalidLineRange
    case lineOutOfRange
    case invalidPatch(String)
    case invalidMove(String)
    case fileAlreadyExists(String)
    case fileNotFound(String)
    case patchContextNotFound(path: String, context: String)
    case patchExpectedOneMatch(path: String, actual: Int)

    var errorDescription: String? {
        switch self {
        case .outsideWorkingDirectory:
            "Files outside the project's working folder (and registered projects' working folders) cannot be changed."
        case .unauthorizedOtherProject(let titles):
            "Cross-project access to \(titles.formatted()) has not been approved."
        case .cannotModifyProjectRoot:
            "A project's working folder itself or an ancestor directory containing it cannot be moved or deleted."
        case .readOnlyReference:
            "Project reference files are read-only."
        case .invalidLineRange:
            "start_line and line_count must be greater than zero."
        case .lineOutOfRange:
            "start_line is beyond the end of the file."
        case .invalidPatch(let message):
            "Invalid patch: \(message)"
        case .invalidMove(let message):
            "Invalid move: \(message)"
        case .fileAlreadyExists(let path):
            "Cannot write to '\(path)' because the file already exists."
        case .fileNotFound(let path):
            "Cannot modify '\(path)' because the file does not exist."
        case .patchContextNotFound(let path, let context):
            "Could not find patch context '\(context)' in '\(path)'."
        case .patchExpectedOneMatch(let path, let actual):
            "Expected patch chunk in '\(path)' to match exactly once, but found \(actual) matches."
        }
    }
}

struct ReadFileInput: Codable {
    let path: String
    let startLine: Int?
    let lineCount: Int?

    enum CodingKeys: String, CodingKey {
        case path
        case startLine = "start_line"
        case lineCount = "line_count"
    }
}

struct ReadFileOutput: Codable {
    let content: String
}

struct ApplyPatchInput: Codable {
    let patch: String
}

struct ApplyPatchOutput: Codable {
    let success: Bool
    let paths: [String]
}

struct MoveFileInput: Codable {
    let source: String
    let destination: String
    let overwrite: Bool?
}

struct MoveFileOutput: Codable {
    let success: Bool
    let source: String
    let destination: String
}

struct ListDirectoryInput: Codable {
    let path: String?
}

struct ListDirectoryOutput: Codable {
    let entries: [DirectoryEntry]
}

struct DirectoryEntry: Codable {
    let name: String
    let path: String
    let isDirectory: Bool

    enum CodingKeys: String, CodingKey {
        case name, path
        case isDirectory = "is_directory"
    }
}
