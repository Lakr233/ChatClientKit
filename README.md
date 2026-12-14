# ChatClientKit

Swift Package unifying remote LLM APIs, local MLX models, and Apple Intelligence behind `ChatService`. MIT License.

## Source Or Prebuilt Binary

ChatClientKit builds from source by default. `swift build`, `swift test`, `xcodebuild`, and Xcode.app need no setup. Only source mode builds the `MLX`, `MLXLLM`, and `MLXLMCommon` modules alongside ChatClientKit and supports `@testable import ChatClientKit`.

The prebuilt XCFramework is opt-in. Set `CHATCLIENTKIT_USE_BINARY=1` in the environment of the process that resolves the package:

- Command line: `CHATCLIENTKIT_USE_BINARY=1 swift build` or `CHATCLIENTKIT_USE_BINARY=1 xcodebuild ...`
- Xcode.app does not read your shell environment, and scheme environment variables do not reach `Package.swift`. Run `launchctl setenv CHATCLIENTKIT_USE_BINARY 1`, then quit and reopen Xcode. Undo it with `launchctl unsetenv CHATCLIENTKIT_USE_BINARY`.

Binary mode uses `BinaryTarget/ChatClientKit.xcframework` if it exists (built by `./Script/build.sh`). Otherwise it downloads the release zip pinned in `Package.swift`. It provides only the `ChatClientKit` and `ServerEvent` modules.

`CHATCLIENTKIT_USE_SOURCE=1` is still accepted and selects source mode. If both variables are set, source mode wins.
