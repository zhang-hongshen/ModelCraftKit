# CedarKit

CedarKit is the Swift package for local inference, agent tools, and conversation storage shared by [Cedar](https://github.com/zhang-hongshen/Cedar) and [Cedar CLI](https://github.com/zhang-hongshen/cedar-cli).

## Overview

- Run text and vision models, transcribe speech, and generate images, audio, and video locally.
- Stream `ExecutionEvent` updates from `ThreadService` and track tasks with `Ticket`.
- Read and patch files, run sandboxed commands, search projects, and connect to MCP servers.
- Find and download models from Hugging Face or discover models already in the local cache.
- Configure SwiftData storage for conversations, projects, and memory with `ModelContainer.configureShared`.

## Requirements

- macOS 15 or later on Apple silicon
- Swift 6 language mode

## Installation

The `CedarKit` module is available on `main`. Add the package to `Package.swift`.

```swift
dependencies: [
    .package(url: "https://github.com/zhang-hongshen/CedarKit.git", branch: "main"),
]
```

For a checkout next to your project, use `.package(path: "../CedarKit")` instead. In either case, add the `CedarKit` library to your target’s dependencies.

```swift
.target(
    name: "YourTarget",
    dependencies: [
        .product(name: "CedarKit", package: "CedarKit"),
    ]
)
```

> **Note:** On macOS 15 hosts that deploy against newer SDKs containing `FoundationModels`, pass `-weak_framework FoundationModels` to your executable linker settings if needed.

## Quick start

This example streams a reply from the first installed language model and keeps the conversation in memory. You can download a model in Cedar or with `/model pull` in Cedar CLI.

```swift
import CedarKit
import SwiftData

@MainActor
func run() async throws {
    ModelContainer.configureShared(isStoredInMemoryOnly: true)
    SkillManager.shared.loadSkills()

    let modelStore = LocalModelStore()
    await modelStore.reload()
    guard let model = modelStore.models.first else { return }

    let service = ThreadService()
    service.onEvent = { event in
        if case .assistantChunk(let chunk) = event {
            print(chunk, terminator: "")
        }
    }

    let thread = service.createThread()
    let message = Message(role: .user, content: "Explain Swift actors in two sentences.")
    try await service.sendMessage(model: model, thread: thread, message: message)
}
```

If your app uses Cedar’s desktop data, call `try URL.moveLegacyAppSupportDirectory()` before configuring the on-disk store. To keep your app’s conversations separate, supply its own `storageDirectory` to `ModelContainer.configureShared`.

## License

See [LICENSE](LICENSE).
