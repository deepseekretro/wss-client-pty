# WorkbenchTTY 2.0.0 (Paper/Spigot Plugin — go-agent JNI)

Zero-Python, zero-external-dependency Minecraft Paper/Spigot plugin that embeds `go-agent` (`librb_agent.so`) directly in-process via JNI (`com.workbench.RbAgent`).

## Features
- Bundles `native/linux-amd64/librb_agent.so` inside the JAR (with automatic fallback download from `/workbench/wss?so=linux-<arch>` if not bundled).
- Compatible with existing `plugins/WorkbenchTTY/config.yml` and `token.txt`.
- Runs full Go agent (WSS PTY, SSH, SFTP, metrics, auto-reconnect) without installing Python or spawning extra wrapper scripts.

## Build
```bash
# Optional: pre-place librb_agent.so into src/main/resources/native/linux-amd64/librb_agent.so
PAPER_API=/path/to/paper-api.jar ./build.sh
```
Output: `dist/WorkbenchTTY-2.0.0.jar`
