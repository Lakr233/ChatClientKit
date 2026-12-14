# ChatClientKit

- Source is the default: `swift build`, `swift test` (no env var)
- Prebuilt binary is opt-in: `CHATCLIENTKIT_USE_BINARY=1` (`./Script/test.sh` sets it; `CHATCLIENTKIT_USE_SOURCE=1` wins if both are set)
- Static lint: `python3 ./Script/lint.py`
- Local XCFramework: `./Script/build.sh --help`
