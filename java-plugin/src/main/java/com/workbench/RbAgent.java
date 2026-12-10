package com.workbench;

import java.io.InputStream;
import java.net.URI;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;

/**
 * Zero-dependency JNI loader for go-agent librb_agent.so (Java 8 ~ 25).
 * Priority:
 *   1. Extract bundled native/linux-<arch>/librb_agent.so from JAR resources.
 *   2. Fallback: download from soUrl or <base>/workbench/wss?so=linux-<arch>.
 */
public class RbAgent {
    private static volatile boolean loaded = false;

    public static native int start(String cfgJson);
    public static native void stop();

    public static String detectGoArch() {
        String arch = System.getProperty("os.arch", "").toLowerCase();
        if (arch.contains("aarch64") || arch.contains("arm64")) {
            return "arm64";
        }
        return "amd64";
    }

    public static synchronized void ensureLoaded(String wsUrl, String customSoUrl, Path soPath, ClassLoader cl) throws Exception {
        if (loaded) return;
        String goArch = detectGoArch();
        if (soPath.getParent() != null) {
            Files.createDirectories(soPath.getParent());
        }

        String resourcePath = "native/linux-" + goArch + "/librb_agent.so";
        try (InputStream bundled = cl != null ? cl.getResourceAsStream(resourcePath) : null) {
            if (bundled != null) {
                Path tmp = soPath.resolveSibling(soPath.getFileName() + ".tmp");
                Files.copy(bundled, tmp, StandardCopyOption.REPLACE_EXISTING);
                Files.move(tmp, soPath, StandardCopyOption.REPLACE_EXISTING);
            } else if (!Files.exists(soPath)) {
                String url = (customSoUrl != null && !customSoUrl.isBlank())
                    ? customSoUrl.trim()
                    : wsUrl.replaceFirst("^wss://", "https://")
                           .replaceFirst("^ws://", "http://")
                           .replaceFirst("/workbench/.*$", "")
                      + "/workbench/wss?so=linux-" + goArch;
                Path tmp = soPath.resolveSibling(soPath.getFileName() + ".tmp");
                try (InputStream in = URI.create(url).toURL().openStream()) {
                    Files.copy(in, tmp, StandardCopyOption.REPLACE_EXISTING);
                }
                Files.move(tmp, soPath, StandardCopyOption.REPLACE_EXISTING);
            }
        }

        System.load(soPath.toAbsolutePath().toString());
        loaded = true;
    }

    public static int startEmbedded(String name, String wsUrl, String token, String customSoUrl, Path soPath, ClassLoader cl) throws Exception {
        ensureLoaded(wsUrl, customSoUrl, soPath, cl);
        String cfg = String.format(
            "{\"name\":\"%s\",\"url\":\"%s\",\"token\":\"%s\",\"noDaemon\":true}",
            esc(name == null ? "" : name),
            esc(wsUrl == null ? "" : wsUrl),
            esc(token == null ? "" : token)
        );
        return start(cfg);
    }

    private static String esc(String s) {
        return s.replace("\\", "\\\\").replace("\"", "\\\"");
    }
}
