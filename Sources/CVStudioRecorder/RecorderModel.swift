import AppKit
import AVFoundation
import Combine
import ScreenCaptureKit

enum PermissionState { case unknown, granted, denied }

enum RecorderError: LocalizedError {
    case microphoneDenied, screenRecordingDenied, noDisplay, noMicrophone
    case invalidImportURL, uploadFailed(String)

    var errorDescription: String? {
        switch self {
        case .microphoneDenied:
            return "Microphone access is off. Enable it in System Settings › Privacy & Security › Microphone."
        case .screenRecordingDenied:
            return "System audio needs Screen & System Audio Recording permission. Enable it in System Settings, then relaunch the app."
        case .noDisplay: return "No display available for system audio capture."
        case .noMicrophone: return "No microphone input device found."
        case .invalidImportURL: return "importUrl must be an http(s) URL on localhost."
        case .uploadFailed(let message): return message
        }
    }
}

@MainActor
final class RecorderModel: ObservableObject {
    enum Phase: Equatable { case idle, starting, recording, stopping, uploading }

    static let defaultImportURL = "http://localhost:3333/api/interview-review/import"
    private static let pendingKey = "pendingUpload"

    @Published var company = ""
    @Published var jobId = ""
    @Published private(set) var importUrl = defaultImportURL

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var systemLevel: Float = 0
    @Published private(set) var micLevel: Float = 0
    @Published private(set) var micPermission: PermissionState = .unknown
    @Published private(set) var screenPermission: PermissionState = .unknown
    @Published private(set) var errorMessage: String?
    @Published private(set) var statusMessage: String?
    @Published private(set) var pending: PendingUpload? {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(pending), forKey: Self.pendingKey) }
    }

    var isRecording: Bool { phase == .recording }
    var canEditTarget: Bool { phase == .idle }

    private let capture = AudioCapture()
    private var timer: Timer?
    private var startDate: Date?

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.pendingKey),
           let saved = try? JSONDecoder().decode(PendingUpload.self, from: data),
           FileManager.default.fileExists(atPath: saved.filePath) {
            pending = saved
        }
        capture.onLevels = { [weak self] system, mic in
            Task { @MainActor in
                guard let self, self.isRecording else { return }
                self.systemLevel = system
                self.micLevel = mic
            }
        }
        capture.onError = { [weak self] error in
            Task { @MainActor in
                guard let self, self.isRecording else { return }
                self.errorMessage = "Recording interrupted: \(error.localizedDescription)"
                self.stopAndAnalyze()
            }
        }
        refreshPermissions()
    }

    // MARK: - Target

    /// Updates the target job. Empty/nil values leave existing values untouched.
    func setTarget(company: String?, jobId: String?, importUrl: String?) throws {
        if let importUrl, !importUrl.isEmpty {
            guard Self.isLoopbackHTTP(importUrl) else { throw RecorderError.invalidImportURL }
            self.importUrl = importUrl
        }
        if let company { self.company = company }
        if let jobId { self.jobId = jobId }
    }

    static func isLoopbackHTTP(_ string: String) -> Bool {
        guard let url = URL(string: string), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = url.host?.lowercased() else { return false }
        return ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host)
    }

    // MARK: - Permissions

    func refreshPermissions() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: micPermission = .granted
        case .notDetermined: micPermission = .unknown
        default: micPermission = .denied
        }
        screenPermission = CGPreflightScreenCaptureAccess() ? .granted : .denied
    }

    func requestMicrophone() {
        if micPermission == .unknown {
            Task {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
                refreshPermissions()
            }
        } else {
            openPrivacySettings("Privacy_Microphone")
        }
    }

    func requestScreenRecording() {
        if !CGRequestScreenCaptureAccess() {
            openPrivacySettings("Privacy_ScreenCapture")
        }
        refreshPermissions()
    }

    private func openPrivacySettings(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    private func ensurePermissions() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .audio) else { throw RecorderError.microphoneDenied }
        default: throw RecorderError.microphoneDenied
        }
        if !CGPreflightScreenCaptureAccess() && !CGRequestScreenCaptureAccess() {
            throw RecorderError.screenRecordingDenied
        }
    }

    // MARK: - Recording

    func start() {
        guard phase == .idle else { return }
        phase = .starting
        errorMessage = nil
        statusMessage = nil
        Task {
            do {
                try await ensurePermissions()
                let url = try Self.newRecordingURL(company: company)
                try await capture.start(writingTo: url)
                startDate = Date()
                elapsed = 0
                phase = .recording
                startTimer()
            } catch {
                phase = .idle
                errorMessage = Self.describe(error)
            }
            refreshPermissions()
        }
    }

    private func startTimer() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, let start = self.startDate else { return }
                self.elapsed = Date().timeIntervalSince(start)
            }
        }
    }

    func stopAndAnalyze() {
        guard phase == .recording else { return }
        phase = .stopping
        Task {
            guard await finishRecording() else { return }
            await upload()
        }
    }

    func retryUpload() {
        Task { await upload() }
    }

    func revealBackup() {
        if let pending {
            NSWorkspace.shared.activateFileViewerSelecting([pending.fileURL])
        }
    }

    /// Called on quit: finalize an in-progress recording so it survives as a pending upload.
    func prepareForTermination() async {
        if phase == .recording { _ = await finishRecording() }
    }

    /// Stops capture and stores the file as the pending upload. Returns false if nothing was recorded.
    private func finishRecording() async -> Bool {
        phase = .stopping
        timer?.invalidate()
        timer = nil
        let url = await capture.stop()
        systemLevel = 0
        micLevel = 0
        phase = .idle
        guard let url else {
            errorMessage = errorMessage ?? "Nothing was recorded."
            return false
        }
        pending = PendingUpload(filePath: url.path, company: company, jobId: jobId, importUrl: importUrl)
        return true
    }

    private func upload() async {
        guard let job = pending, phase == .idle else { return }
        phase = .uploading
        statusMessage = "Uploading to CV Studio…"
        do {
            let destination = try await Uploader.upload(job)
            try? FileManager.default.removeItem(at: job.fileURL)
            pending = nil
            errorMessage = nil
            statusMessage = "Sent to CV Studio."
            NSWorkspace.shared.open(destination)
        } catch {
            statusMessage = nil
            errorMessage = Self.describe(error)
        }
        phase = .idle
    }

    // MARK: - Helpers

    private static func describe(_ error: Error) -> String {
        if let urlError = error as? URLError,
           [.cannotConnectToHost, .cannotFindHost, .timedOut, .networkConnectionLost].contains(urlError.code) {
            return "Couldn't reach CV Studio. Make sure it's running, then tap Retry Upload."
        }
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain && nsError.code == -3801 {  // userDeclined
            return RecorderError.screenRecordingDenied.errorDescription!
        }
        return error.localizedDescription
    }

    private static func newRecordingURL(company: String) throws -> URL {
        let dir = try FileManager.default
            .url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("CV Studio Recorder/Recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let slug = company.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: "-")
        let name = ["interview", slug.isEmpty ? nil : slug, formatter.string(from: Date())]
            .compactMap { $0 }.joined(separator: "-")
        return dir.appendingPathComponent(name).appendingPathExtension("m4a")
    }

    static func format(_ interval: TimeInterval) -> String {
        let total = Int(interval)
        let (h, m, s) = (total / 3600, (total % 3600) / 60, total % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}
