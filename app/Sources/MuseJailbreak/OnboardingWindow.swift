import AppKit
import SwiftUI

/// Ventana de onboarding centrada (no popover): guía al usuario por los dos
/// requisitos del puente — permiso de Accesibilidad y Chrome con puerto CDP.
///
/// Pasos:
///   1. Bienvenida
///   2. Accesibilidad: botón que abre Ajustes directamente en el panel;
///      avanza solo cuando el permiso está concedido (poll de AXIsProcessTrusted)
///   3. Chrome: explica el reinicio único y lo ejecuta con el OK del usuario
///   4. Listo
struct OnboardingView: View {
    @ObservedObject var engine: BridgeEngine
    var onOpenSystemSettings: (() -> Void)?
    var onPermissionGranted: (() -> Void)?
    var onComplete: () -> Void

    @State private var step = 0
    @State private var accessibilityGranted = false
    @State private var timer: Timer?

    var body: some View {
        VStack(spacing: 20) {
            // Indicador de pasos
            HStack(spacing: 8) {
                ForEach(0..<4) { i in
                    Circle()
                        .fill(i <= step ? Color.accentColor : Color.gray.opacity(0.3))
                        .frame(width: 10, height: 10)
                }
            }
            .padding(.top, 8)

            Group {
                switch step {
                case 0: welcomeStep
                case 1: accessibilityStep
                case 2: chromeStep
                default: doneStep
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(32)
        .frame(width: 480, height: 420)
        .onAppear { startPolling() }
        .onDisappear { timer?.invalidate() }
    }

    // MARK: - Pasos

    private var welcomeStep: some View {
        VStack(spacing: 16) {
            Text("Muse Jailbreak")
                .font(.largeTitle).bold()
            Text("Muse will drive your Chrome like it's you: seeing the screen and making real clicks.")
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
            Text("It needs two things, and I only ask once:")
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
            VStack(alignment: .leading, spacing: 8) {
                Label("Accessibility permission (for real clicks and typing)", systemImage: "hand.tap")
                Label("A dedicated Chrome for Muse (log in once)", systemImage: "globe")
            }
            .font(.callout)
            Spacer()
            Button("Get started") { step = 1 }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        }
    }

    private var accessibilityStep: some View {
        VStack(spacing: 16) {
            Text("Accessibility Permission")
                .font(.title2).bold()
            Text("Muse's clicks and keystrokes are real system events, made at the OS level on your Mac. macOS requires this permission for that.")
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
            if accessibilityGranted {
                Label("Permission granted", systemImage: "checkmark.circle.fill")
                    .foregroundColor(.green)
                    .font(.headline)
            } else {
                Button("Open Accessibility Settings") {
                    // Bajar la ventana para que se vean los Ajustes debajo.
                    onOpenSystemSettings?()
                    engine.openAccessibilitySettings()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                Text("Enable Muse Jailbreak in the list and come back here.")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
            }
            Spacer()
            HStack {
                Button("Back") { step = 0 }.buttonStyle(.plain)
                Spacer()
                Button("Continue") { step = 2 }
                    .buttonStyle(.borderedProminent)
                    .disabled(!accessibilityGranted)
            }
        }
    }

    private var chromeStep: some View {
        VStack(spacing: 16) {
            Text("A Chrome just for Muse")
                .font(.title2).bold()
            Text("When you turn on the bridge, a dedicated Chrome window will open for Muse, separate from yours.")
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
            Text("While Muse is working, please let it control the screen: it will bring its Chrome to the front for each click or keystroke. You can keep chatting from your phone meanwhile.")
                .multilineTextAlignment(.center)
                .font(.callout)
                .foregroundColor(.secondary)
            Text("Log in to your usual sites in that window. You only need to do it once: sessions are saved.")
                .multilineTextAlignment(.center)
                .font(.headline)
            Spacer()
            HStack {
                Button("Back") { step = 1 }.buttonStyle(.plain)
                Spacer()
                Button("Continue") { step = 3 }
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var doneStep: some View {
        VStack(spacing: 16) {
            Text("All set")
                .font(.largeTitle).bold()
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 60))
                .foregroundColor(.green)
            Text("Turn on the bridge from the menu bar icon and share the connection details with Muse.")
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
            Spacer()
            Button("Start using") {
                engine.markOnboardingComplete()
                onComplete()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
    }

    // MARK: - Polling

    private func startPolling() {
        accessibilityGranted = engine.isAccessibilityGranted()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            let a = engine.isAccessibilityGranted()
            if a != accessibilityGranted {
                accessibilityGranted = a
                // Al conceder el permiso, traer la ventana de vuelta al frente.
                if a { onPermissionGranted?() }
            }
        }
    }
}

/// Crea y muestra la ventana de onboarding centrada en la pantalla principal.
final class OnboardingWindowController {
    private var window: NSWindow?

    func show(engine: BridgeEngine, onComplete: @escaping () -> Void) {
        let view = OnboardingView(
            engine: engine,
            onOpenSystemSettings: { [weak self] in
                // Bajar la ventana para que se vean los Ajustes del Sistema.
                self?.window?.level = .normal
            },
            onPermissionGranted: { [weak self] in
                // Permiso concedido: traer la ventana de vuelta al frente.
                guard let w = self?.window else { return }
                w.level = .floating
                w.makeKeyAndOrderFront(nil)
                NSApplication.shared.activate(ignoringOtherApps: true)
            },
            onComplete: { [weak self] in
                self?.close()
                onComplete()
            }
        )
        let hosting = NSHostingController(rootView: view)
        let w = NSWindow(contentViewController: hosting)
        w.title = "Muse Jailbreak"
        w.styleMask = [.titled, .closable]
        w.isReleasedWhenClosed = false
        // Por encima de todo para que el usuario la vea sí o sí.
        w.level = .floating
        w.makeKeyAndOrderFront(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
        // Centrar DESPUÉS de que el layout de SwiftUI esté completo (el
        // tamaño de la ventana no es definitivo hasta entonces).
        DispatchQueue.main.async {
            w.center()
        }
        window = w
    }

    func close() {
        window?.close()
        window = nil
    }
}
