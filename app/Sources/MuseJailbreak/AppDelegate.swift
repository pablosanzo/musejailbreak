import AppKit
import Combine
import SwiftUI

/// Punto de entrada: app de menu bar sin Dock ni ventanas principales.
@main
struct MuseJailbreakMain {
    static func main() {
        let delegate = AppDelegate()
        let app = NSApplication.shared
        app.delegate = delegate // weak, pero `delegate` vive en este stack hasta que app.run() vuelve
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private let engine = BridgeEngine()
    private var cancellables = Set<AnyCancellable>()
    private let onboarding = OnboardingWindowController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = statusItem.button {
            button.image = menuBarIcon(dimmed: true) // arranca apagado
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        statusItem.toolTip = "Muse Jailbreak"

        popover.contentViewController = NSHostingController(rootView: MenuBarView(engine: engine))
        // .applicationDefined: the popover ONLY closes when we tell it to.
        // .transient would close it when Chrome launches (app resigns active),
        // which is exactly what we don't want — the user needs to see/copy
        // the URL+token while Chrome opens in the background.
        popover.behavior = .applicationDefined

        engine.$state
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshStatusItem() }
            .store(in: &cancellables)

        // Onboarding la primera vez (ventana centrada, no popover): guía por
        // Accesibilidad y el reinicio de Chrome. Si ya está hecho, popover normal.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            if self.engine.needsOnboarding() {
                self.onboarding.show(engine: self.engine) { [weak self] in
                    self?.showPopover()
                }
            } else {
                self.showPopover()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        engine.turnOff() // solo desconecta; el Chrome del usuario sigue vivo
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // MARK: - icono de la menu bar

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp {
            showContextMenu(for: sender, with: event)
        } else {
            togglePopover()
        }
    }

    private func togglePopover() {
        if popover.isShown {
            popover.performClose(nil)
        } else {
            showPopover()
        }
    }

    private func showPopover() {
        guard let button = statusItem.button else { return }
        engine.refreshVersionGateIfStale()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    private func showContextMenu(for button: NSStatusBarButton, with event: NSEvent) {
        let on: Bool = {
            if case .on = engine.state { return true }
            return false
        }()
        let menu = NSMenu()
        let toggleItem = NSMenuItem(title: on ? "Turn bridge off" : "Turn bridge on",
                                    action: #selector(toggleFromMenu), keyEquivalent: "")
        let quitItem = NSMenuItem(title: "Quit Muse Jailbreak",
                                  action: #selector(quitFromMenu), keyEquivalent: "q")
        toggleItem.target = self
        menu.addItem(toggleItem)
        menu.addItem(.separator())
        quitItem.target = self
        menu.addItem(quitItem)
        NSMenu.popUpContextMenu(menu, with: event, for: button)
    }

    @objc private func toggleFromMenu() { engine.toggle() }
    @objc private func quitFromMenu() { NSApplication.shared.terminate(nil) }

    private func refreshStatusItem() {
        guard let button = statusItem.button else { return }
        let tip: String
        let dimmed: Bool
        switch engine.state {
        case .off:
            tip = "Muse Jailbreak: apagado"; dimmed = true
        case .starting:
            tip = "Muse Jailbreak: arrancando…"; dimmed = false
        case .on:
            tip = "Muse Jailbreak: encendido"; dimmed = false
        case .error:
            tip = "Muse Jailbreak: error"; dimmed = true
        }
        button.image = menuBarIcon(dimmed: dimmed)
        statusItem.toolTip = tip
    }

    /// Icono "M" oficial de Muse en gris fijo (no template: el gris es el
    /// color pedido). Atenuado cuando el puente está apagado.
    private func menuBarIcon(dimmed: Bool) -> NSImage {
        let img: NSImage
        // Bundle.main: los recursos van en Contents/Resources del .app.
        // (Bundle.module apuntaba al directorio de compilación, lo que
        // disparaba el prompt de acceso a Documentos.)
        if let bundled = Bundle.main.image(forResource: "MenuBarIcon") {
            img = bundled
        } else if let mod = Bundle.module.image(forResource: "MenuBarIcon") {
            img = mod // fallback solo en desarrollo
        } else {
            img = dotImage(color: .systemGray) // fallback si falta el recurso
        }
        img.isTemplate = false
        guard dimmed else { return img }
        let size = img.size
        let faded = NSImage(size: size)
        faded.lockFocus()
        img.draw(in: NSRect(origin: .zero, size: size),
                 from: NSRect(origin: .zero, size: size),
                 operation: .sourceOver, fraction: 0.35)
        faded.unlockFocus()
        faded.isTemplate = false
        return faded
    }

    /// Punto de color dibujado por código (sin assets empaquetados).
    private func dotImage(color: NSColor) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size)
        img.lockFocus()
        color.setFill()
        let rect = NSRect(x: 3, y: 3, width: 12, height: 12)
        NSBezierPath(ovalIn: rect).fill()
        NSColor.white.withAlphaComponent(0.85).setStroke()
        NSBezierPath(ovalIn: rect).stroke()
        img.unlockFocus()
        img.isTemplate = false
        return img
    }
}
