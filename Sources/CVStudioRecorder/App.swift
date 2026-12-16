import AppKit
import Combine
import SwiftUI

@main
enum CVStudioRecorderApp {
    @MainActor static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)  // menu bar only, no Dock icon
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let serverPort: UInt16 = 48921

    private let model = RecorderModel()
    private let popover = NSPopover()
    private var statusItem: NSStatusItem!
    private var server: LocalServer?
    private var cancellables = Set<AnyCancellable>()

    func applicationWillFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePopover(_:))

        let hosting = NSHostingController(rootView: PopoverView(model: model))
        hosting.sizingOptions = .preferredContentSize
        popover.contentViewController = hosting
        popover.behavior = .transient

        model.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.updateStatusButton() }
            .store(in: &cancellables)
        updateStatusButton()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            server = try LocalServer(port: Self.serverPort) { [weak self] request in
                self?.route(request) ?? .json(503, ["error": "unavailable"])
            }
        } catch {
            NSLog("CV Studio Recorder: could not start HTTP server: \(error)")
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard model.isRecording else { return .terminateNow }
        Task {
            await model.prepareForTermination()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    // MARK: - Deep link: cvstudio-recorder://start?company=...&jobId=...&importUrl=...

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where url.scheme?.lowercased() == "cvstudio-recorder" {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
            if model.canEditTarget {
                do {
                    try model.setTarget(company: value("company"), jobId: value("jobId"), importUrl: value("importUrl"))
                } catch {
                    try? model.setTarget(company: value("company"), jobId: value("jobId"), importUrl: nil)
                }
            }
            showPopover()
        }
    }

    // MARK: - HTTP routes

    private func route(_ request: HTTPRequest) -> HTTPResponse {
        // Only CV Studio (served from localhost) may drive the recorder from a browser.
        if let origin = request.headers["origin"], !RecorderModel.isLoopbackHTTP(origin) {
            return .json(403, ["error": "origin not allowed"])
        }

        switch (request.method, request.path) {
        case ("GET", "/health"):
            return .json(200, ["status": "ok"])

        case ("POST", "/record"):
            // Browser sends text/plain via no-cors, so ignore Content-Type and just parse JSON.
            guard let json = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any] else {
                return .json(400, ["error": "body must be a JSON object"])
            }
            func string(_ key: String) -> String? {
                switch json[key] {
                case let s as String: return s
                case let n as NSNumber: return n.stringValue
                default: return nil
                }
            }
            guard model.phase == .idle else { return .json(409, ["error": "recorder busy", "status": "busy"]) }
            do {
                try model.setTarget(company: string("company") ?? "", jobId: string("jobId") ?? "",
                                    importUrl: string("importUrl"))
            } catch {
                return .json(400, ["error": error.localizedDescription])
            }
            model.start()
            return .json(200, ["status": "recording"])

        default:
            return .json(404, ["error": "not found"])
        }
    }

    // MARK: - Status item

    private func updateStatusButton() {
        guard let button = statusItem?.button else { return }
        switch model.phase {
        case .recording:
            button.image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "Recording")
            button.contentTintColor = .systemRed
            button.title = " " + RecorderModel.format(model.elapsed)
        case .uploading:
            button.image = NSImage(systemSymbolName: "arrow.up.circle", accessibilityDescription: "Uploading")
            button.contentTintColor = nil
            button.title = ""
        default:
            let name = model.pending != nil ? "waveform.badge.exclamationmark" : "waveform"
            button.image = NSImage(systemSymbolName: name, accessibilityDescription: "CV Studio Recorder")
                ?? NSImage(systemSymbolName: "waveform", accessibilityDescription: "CV Studio Recorder")
            button.contentTintColor = nil
            button.title = ""
        }
        button.imagePosition = .imageLeading
        button.font = .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .medium)
    }

    @objc private func togglePopover(_ sender: Any?) {
        popover.isShown ? popover.performClose(sender) : showPopover()
    }

    private func showPopover() {
        guard let button = statusItem?.button else { return }
        model.refreshPermissions()
        NSApp.activate(ignoringOtherApps: true)
        if !popover.isShown {
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
        popover.contentViewController?.view.window?.makeKey()
    }
}
