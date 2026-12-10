package com.workbench;

import org.bukkit.command.Command;
import org.bukkit.command.CommandSender;
import org.bukkit.plugin.java.JavaPlugin;

import java.net.InetAddress;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;

public class WorkbenchTTYPlugin extends JavaPlugin {
    private volatile boolean started = false;
    private volatile String activeName = "";
    private volatile String activeUrl = "";
    private volatile String lastError = "";

    @Override
    public void onEnable() {
        saveDefaultConfig();
        startAgentAsync();
    }

    @Override
    public void onDisable() {
        stopAgent();
    }

    private String resolveToken() {
        String tok = getConfig().getString("token", "");
        if (tok != null && !tok.isBlank()) return tok.trim();
        Path tokenFile = getDataFolder().toPath().resolve("token.txt");
        if (Files.exists(tokenFile)) {
            try {
                String content = Files.readString(tokenFile, StandardCharsets.UTF_8).trim();
                if (!content.isEmpty()) return content;
            } catch (Exception ignored) {
            }
        }
        return "";
    }

    private String resolveName() {
        String name = getConfig().getString("name", "");
        if (name == null || name.isBlank() || "auto".equalsIgnoreCase(name.trim())) {
            String agentName = getConfig().getString("agent.name", "");
            if (agentName != null && !agentName.isBlank() && !"auto".equalsIgnoreCase(agentName.trim())) {
                return agentName.trim();
            }
            try {
                return InetAddress.getLocalHost().getHostName();
            } catch (Exception e) {
                return "mc-server";
            }
        }
        return name.trim();
    }

    private String resolveUrl() {
        String url = getConfig().getString("agent.url", "");
        if (url != null && !url.isBlank()) return url.trim();
        url = getConfig().getString("url", "wss://edge02.10w123.com/workbench/wss");
        return (url == null || url.isBlank()) ? "wss://edge02.10w123.com/workbench/wss" : url.trim();
    }

    private synchronized void startAgentAsync() {
        final String name = resolveName();
        final String url = resolveUrl();
        final String token = resolveToken();
        final String soUrl = getConfig().getString("so-url", "");
        final Path soPath = getDataFolder().toPath().resolve("native").resolve("librb_agent.so");

        this.activeName = name;
        this.activeUrl = url;
        this.lastError = "";

        Thread t = new Thread(() -> {
            try {
                getLogger().info("[WorkbenchTTY] Loading go-agent JNI (" + RbAgent.detectGoArch() + ") -> " + url + " as " + name);
                int rc = RbAgent.startEmbedded(name, url, token, soUrl, soPath, getClassLoader());
                if (rc == 0) {
                    started = true;
                    getLogger().info("[WorkbenchTTY] go-agent started in-process (rc=0).");
                } else {
                    started = false;
                    lastError = "RBStart returned " + rc;
                    getLogger().warning("[WorkbenchTTY] go-agent start failed: " + lastError);
                }
            } catch (Throwable e) {
                started = false;
                lastError = e.getClass().getSimpleName() + ": " + e.getMessage();
                getLogger().severe("[WorkbenchTTY] go-agent JNI error: " + lastError);
            }
        }, "WorkbenchTTY-GoAgent");
        t.setDaemon(true);
        t.start();
    }

    private synchronized void stopAgent() {
        if (!started) return;
        try {
            RbAgent.stop();
        } catch (Throwable e) {
            getLogger().warning("[WorkbenchTTY] stop error: " + e.getMessage());
        } finally {
            started = false;
        }
    }

    @Override
    public boolean onCommand(CommandSender sender, Command command, String label, String[] args) {
        if (!"wtty".equalsIgnoreCase(command.getName())) return false;
        String sub = args.length > 0 ? args[0].toLowerCase() : "status";
        switch (sub) {
            case "status":
                sender.sendMessage("[WorkbenchTTY] running=" + started + " name=" + activeName + " url=" + activeUrl
                    + (lastError.isEmpty() ? "" : " error=" + lastError));
                return true;
            case "reload":
                reloadConfig();
                stopAgent();
                startAgentAsync();
                sender.sendMessage("[WorkbenchTTY] Config reloaded and go-agent restarted.");
                return true;
            case "restart":
                stopAgent();
                startAgentAsync();
                sender.sendMessage("[WorkbenchTTY] go-agent restarted.");
                return true;
            default:
                sender.sendMessage("Usage: /wtty <status|restart|reload>");
                return true;
        }
    }
}
