import SwiftUI

struct PopoverView: View {
    @ObservedObject var model: RecorderModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            permissions
            Divider()
            target
            recorder
            footer
        }
        .padding(16)
        .frame(width: 320)
    }

    // MARK: Sections

    private var header: some View {
        HStack {
            Image(systemName: "waveform.circle.fill")
                .font(.title2)
                .foregroundStyle(model.isRecording ? Color.red : Color.accentColor)
            Text("CV Studio Recorder").font(.headline)
            Spacer()
            Button { NSApp.terminate(nil) } label: { Image(systemName: "power") }
                .buttonStyle(.borderless)
                .help("Quit CV Studio Recorder")
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 6) {
            PermissionRow(title: "Microphone", state: model.micPermission, action: model.requestMicrophone)
            PermissionRow(title: "System Audio (Screen Recording)", state: model.screenPermission,
                          action: model.requestScreenRecording)
        }
    }

    private var target: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("TARGET").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            if model.canEditTarget {
                TextField("Company", text: $model.company)
                TextField("Job ID", text: $model.jobId)
            } else {
                Text(model.company.isEmpty ? "No company" : model.company).font(.body.weight(.medium))
                Text(model.jobId.isEmpty ? "No job ID" : "Job \(model.jobId)")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .textFieldStyle(.roundedBorder)
    }

    private var recorder: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(model.isRecording ? Color.red : Color.secondary.opacity(0.4))
                    .frame(width: 10, height: 10)
                Text(RecorderModel.format(model.elapsed))
                    .font(.system(size: 32, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(model.isRecording ? .primary : .secondary)
            }
            .frame(maxWidth: .infinity)

            LevelMeter(label: "System · L", level: model.systemLevel)
            LevelMeter(label: "Mic · R", level: model.micLevel)

            mainButton
        }
    }

    @ViewBuilder
    private var mainButton: some View {
        switch model.phase {
        case .idle:
            Button(action: model.start) {
                Label("Start Recording", systemImage: "record.circle").frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
        case .recording:
            Button(action: model.stopAndAnalyze) {
                Label("Stop & Analyze", systemImage: "stop.circle.fill").frame(maxWidth: .infinity)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .tint(.red)
        case .starting, .stopping, .uploading:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(model.phase == .starting ? "Starting…" : model.phase == .stopping ? "Finishing…" : "Uploading…")
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 28)
        }
    }

    @ViewBuilder
    private var footer: some View {
        if let error = model.errorMessage {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
        } else if let status = model.statusMessage {
            Label(status, systemImage: "checkmark.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
        }

        if model.pending != nil && model.phase == .idle {
            HStack {
                Text("Recording saved locally, not uploaded yet.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
            HStack {
                Button(action: model.retryUpload) { Label("Retry Upload", systemImage: "arrow.clockwise") }
                Button("Show in Finder", action: model.revealBackup).buttonStyle(.link)
            }
        }
    }
}

private struct PermissionRow: View {
    let title: String
    let state: PermissionState
    let action: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: state == .granted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(state == .granted ? Color.green : Color.orange)
            Text(title).font(.caption)
            Spacer()
            if state != .granted {
                Button(state == .unknown ? "Allow" : "Open Settings", action: action)
                    .font(.caption)
                    .buttonStyle(.link)
            }
        }
    }
}

private struct LevelMeter: View {
    let label: String
    let level: Float

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .frame(width: 72, alignment: .leading)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.15))
                    Capsule()
                        .fill(LinearGradient(colors: [.green, .yellow, .red], startPoint: .leading, endPoint: .trailing))
                        .frame(width: geo.size.width * CGFloat(level))
                        .animation(.linear(duration: 0.1), value: level)
                }
            }
            .frame(height: 6)
        }
    }
}
