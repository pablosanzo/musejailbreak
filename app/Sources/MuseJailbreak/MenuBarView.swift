import AppKit
import SwiftUI

/// Menu bar popover: bridge toggle, connection details, status.
struct MenuBarView: View {
    @ObservedObject var engine: BridgeEngine
    @State private var copiedFlash = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header: title + status dot
            HStack {
                Text("Muse Jailbreak").font(.headline)
                Spacer()
                Circle().fill(dotColor).frame(width: 10, height: 10)
            }

            if engine.updateRequired {
                updatePanel
            } else {
            // Bridge toggle + spinner while starting
            HStack {
                Toggle("Bridge", isOn: Binding(
                    get: { isOn },
                    set: { _ in engine.toggle() }
                ))
                .toggleStyle(.switch)
                .font(.body)
                .disabled(isStarting)
                Spacer()
                if isStarting {
                    ProgressView()
                        .scaleEffect(0.7)
                        .frame(width: 16, height: 16)
                }
            }

            // Connection details (when tunnel is up)
            if let tunnelURL = engine.tunnelURL {
                VStack(alignment: .leading, spacing: 8) {
                    if engine.peerConnected {
                        Text("Muse connected ✓")
                            .font(.caption).foregroundColor(.green)
                    } else {
                        Text("Waiting for agent…")
                            .font(.caption).foregroundColor(.secondary)
                    }
                    Text("Share this with your Muse:")
                        .font(.caption).foregroundColor(.secondary)
                    Text(tunnelURL)
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let token = engine.tunnelToken {
                        Text("Token: \(token)")
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                        if let e2eKey = engine.tunnelE2EKey {
                            Text("E2E key: \(e2eKey)")
                                .font(.system(size: 11, design: .monospaced))
                                .textSelection(.enabled)
                        }
                        HStack {
                            Button("Copy details") {
                                let pb = NSPasteboard.general
                                pb.clearContents()
                                let e2e = engine.tunnelE2EKey.map { "\nE2E key: \($0)" } ?? ""
                                pb.setString("\(tunnelURL)\nToken: \(token)\(e2e)", forType: .string)
                                engine.notifyCopied()
                                withAnimation { copiedFlash = true }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                                    withAnimation { copiedFlash = false }
                                }
                            }
                            .font(.caption)
                            if copiedFlash {
                                Text("Copied to clipboard ✓")
                                    .font(.caption)
                                    .foregroundColor(.green)
                                    .transition(.opacity)
                            }
                        }
                        // Fallback manual: disponible siempre en Quick Tunnel,
                        // incluso con el agente conectado (cambia de transporte).
                        if engine.canTryFallback {
                            Button(engine.peerConnected ? "Switch to fallback" : "Try fallback instead") {
                                engine.switchToFallback()
                            }
                            .font(.caption)
                            .foregroundColor(.orange)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.accentColor.opacity(0.12))
                .cornerRadius(10)
            } else if let code = engine.code {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Share this code with Muse:")
                        .font(.caption).foregroundColor(.secondary)
                    Text(code)
                        .font(.system(size: 26, weight: .bold, design: .monospaced))
                        .textSelection(.enabled)
                    Button("Copy code") { engine.copyCode() }
                        .font(.caption)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.accentColor.opacity(0.12))
                .cornerRadius(10)
            }
            }

            // Status line at the bottom
            Divider()
                .padding(.top, 2)
            Text(statusLine)
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 330)
    }

    /// Panel del gate de versión: sustituye al toggle y a los detalles
    /// cuando esta build está por debajo de la mínima exigida.
    private var updatePanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Update required")
                .font(.subheadline).fontWeight(.semibold)
            Text("This version of Muse Jailbreak is no longer supported. Please download the latest version to keep using the bridge.")
                .font(.caption)
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Download the latest version") {
                if let url = URL(string: engine.updateDownloadURL) {
                    NSWorkspace.shared.open(url)
                }
            }
            .font(.caption)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.orange.opacity(0.15))
        .cornerRadius(10)
    }

    private var isOn: Bool {
        switch engine.state {
        case .on, .starting: return true
        case .off, .error: return false
        }
    }

    private var isStarting: Bool {
        if case .starting = engine.state { return true }
        return false
    }

    private var dotColor: Color {
        if engine.updateRequired { return .orange }
        switch engine.state {
        case .off: return .gray
        case .starting: return .orange
        case .on: return engine.peerConnected ? .green : .yellow
        case .error: return .red
        }
    }

    private var statusLine: String {
        if engine.updateRequired {
            return "Update required — please download the latest version."
        }
        switch engine.state {
        case .off:
            return "Off. Turn on the bridge to generate a connection."
        case .starting(let s):
            return s
        case .on:
            return engine.peerConnected
                ? "Muse connected and operational."
                : "On, waiting for Muse to connect…"
        case .error(let e):
            return "Error: \(e)"
        }
    }
}
