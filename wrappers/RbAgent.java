package com.workbench;

import java.io.InputStream;
import java.net.URI;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.StandardCopyOption;

/**
 * Zero-dependency JNI loader for librb_agent.so (Java 8 ~ 25).
 * Automatically downloads librb_agent.so for current OS/arch and runs rb-agent in-process.
 */
public class RbAgent {
    private static volatile boolean loaded = false;

    public static native int start(String cfgJson);
    public static native void stop();

    public static synchronized void ensureLoaded(String wsUrl, Path soPath) throws Exception {
        if (loaded) return;
        if (!Files.exists(soPath)) {
            String arch = System.getProperty("os.arch", "").toLowerCase();
            String goArch = (arch.contains("aarch64") || arch.contains("arm64")) ? "arm64" : "amd64";
            String base = wsUrl.replaceFirst("^wss://", "https://")
                               .replaceFirst("^ws://", "http://")
                               .replaceFirst("/workbench/.*$", "");
            String url = base + "/workbench/wss?so=linux-" + goArch;
            Path tmp = soPath.resolveSibling(soPath.getFileName() + ".tmp");
            if (soPath.getParent() != null) Files.createDirectories(soPath.getParent());
            try (InputStream in = URI.create(url).toURL().openStream()) {
                Files.copy(in, tmp, StandardCopyOption.REPLACE_EXISTING);
            }
            Files.move(tmp, soPath, StandardCopyOption.REPLACE_EXISTING);
        }
        System.load(soPath.toAbsolutePath().toString());
        loaded = true;
    }

    public static int startEmbedded(String name, String wsUrl, String token) throws Exception {
        ensureLoaded(wsUrl, Path.of("/tmp/librb_agent.so"));
        String cfg = String.format(
            "{\"name\":\"%s\",\"url\":\"%s\",\"token\":\"%s\",\"noDaemon\":true}",
            esc(name), esc(wsUrl), esc(token == null ? "" : token)
        );
        return start(cfg);
    }

    private static String esc(String s) {
        return s.replace("\\", "\\\\").replace("\"", "\\\"");
    }
}
