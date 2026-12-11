#!/bin/bash
set -euo pipefail

cd "$(dirname "$0")/.."
[ -f Upstream.versions ] || { echo "[!] Repository root not found. Run this script from a full checkout of the repository." >&2; exit 1; }

XCFRAMEWORK_PATH=${1:-BinaryTarget/ChatClientKit.xcframework}
[ -d "$XCFRAMEWORK_PATH" ] || { echo "[!] xcframework not found: $XCFRAMEWORK_PATH. Run ./Script/build.sh first." >&2; exit 1; }

format_output() { if command -v xcbeautify >/dev/null 2>&1; then xcbeautify --disable-colored-output --disable-logging; else cat; fi; }

WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/Consumer/BinaryTarget" "$WORK_DIR/Consumer/Sources/Consumer" "$WORK_DIR/Consumer/Tests/ConsumerTests"
ditto "$XCFRAMEWORK_PATH" "$WORK_DIR/Consumer/BinaryTarget/ChatClientKit.xcframework"

cat >"$WORK_DIR/Consumer/Package.swift" <<'EOF'
// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "Consumer",
    platforms: [.macOS(.v14), .iOS(.v17), .macCatalyst(.v17)],
    products: [.library(name: "Consumer", targets: ["Consumer"])],
    targets: [
        .binaryTarget(name: "ChatClientKit", path: "BinaryTarget/ChatClientKit.xcframework"),
        .target(name: "Consumer", dependencies: ["ChatClientKit"]),
        .testTarget(name: "ConsumerTests", dependencies: ["Consumer", "ChatClientKit"]),
    ]
)
EOF

cat >"$WORK_DIR/Consumer/Sources/Consumer/Consumer.swift" <<'EOF'
import ChatClientKit
import Foundation

public func makeSmokeRequest() throws -> ChatRequestBody {
    try ChatRequest {
        ChatRequest.model("smoke-model")
        ChatRequest.messages {
            ChatRequest.Message.system(content: .text("You are helpful."))
            ChatRequest.Message.user(content: .text("Hello"))
        }
    }.asChatRequestBody()
}
public func makeRemoteClient() -> RemoteCompletionsChatClient { RemoteCompletionsChatClient(model: "smoke-model", baseURL: "https://example.com", path: "/v1/chat/completions", apiKey: "test-key") }
public func makeResponsesClient() -> RemoteResponsesChatClient { RemoteResponsesChatClient(model: "smoke-model", baseURL: "https://example.com", path: "/v1/responses", apiKey: "test-key") }
public func makeMLXClient() -> MLXChatClient { MLXChatClient(url: URL(fileURLWithPath: "/tmp/model"), preferredKind: .llm) }
public func makePromptPreview(_ messages: [ChatRequestBody.Message]) -> String { AppleIntelligencePromptBuilder.makePrompt(from: messages) }
EOF

cat >"$WORK_DIR/Consumer/Tests/ConsumerTests/ConsumerTests.swift" <<'EOF'
import ChatClientKit
import Consumer
import Foundation
import Metal
import Testing

struct ConsumerTests {
    @Test func `Consumer links and exercises ChatClientKit binary API`() async throws {
        let body = try makeSmokeRequest()
        #expect(body.model == "smoke-model")
        #expect(body.messages.count == 2)

        let remote = makeRemoteClient()
        let responses = makeResponsesClient()
        let mlx = makeMLXClient()
        #expect(remote.model == "smoke-model")
        #expect(responses.model == "smoke-model")
        #expect(await mlx.errorCollector.getError() == nil)
        #expect(makePromptPreview(body.messages) == "Hello")

        let sse = try #require(ServerSentEvent.parse(from: Data("data: ping\n".utf8)))
        #expect(sse.data == "ping")

        await MLXModelCoordinator.shared.reset()
        #if !targetEnvironment(simulator) && !arch(x86_64)
            if MTLCreateSystemDefaultDevice() != nil { MLXModelCoordinator.clearMemoryCache() }
        #endif
    }
}
EOF

SLICES=$(python3 -c '
import plistlib, sys
slices = {("macos", None): "macos", ("ios", None): "ios", ("ios", "simulator"): "iossimulator", ("ios", "maccatalyst"): "maccatalyst"}
for lib in plistlib.load(open(sys.argv[1], "rb")).get("AvailableLibraries", []):
    if name := slices.get((lib.get("SupportedPlatform"), lib.get("SupportedPlatformVariant"))): print(name)
' "$XCFRAMEWORK_PATH/Info.plist")

run_xcodebuild() {
    local action="$1" destination="$2"
    echo "[*] consumer $action destination=$destination"
    xcodebuild -scheme Consumer -destination "$destination" \
        -derivedDataPath "$WORK_DIR/DerivedData" -packageCachePath "$WORK_DIR/PackageCache" \
        CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" \
        "$action" 2>&1 | format_output \
        || { echo "[!] Consumer $action failed for $destination." >&2; exit 1; }
}

(
    cd "$WORK_DIR/Consumer"
    for slice in $SLICES; do
        case "$slice" in
            macos)        run_xcodebuild build "generic/platform=macOS"; run_xcodebuild test "platform=macOS" ;;
            ios)          run_xcodebuild build "generic/platform=iOS" ;;
            iossimulator) run_xcodebuild build "generic/platform=iOS Simulator" ;;
            maccatalyst)  run_xcodebuild build "generic/platform=macOS,variant=Mac Catalyst"; run_xcodebuild test "platform=macOS,variant=Mac Catalyst" ;;
        esac
    done
)
echo "[*] xcframework consumer tests passed"
