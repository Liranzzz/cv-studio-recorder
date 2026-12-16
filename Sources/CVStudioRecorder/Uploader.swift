import Foundation

/// A finished recording waiting to be sent to CV Studio. Persisted so "Retry Upload"
/// survives app restarts.
struct PendingUpload: Codable, Equatable {
    var filePath: String
    var company: String
    var jobId: String
    var importUrl: String

    var fileURL: URL { URL(fileURLWithPath: filePath) }
}

enum Uploader {
    private struct ImportResponse: Decodable { let redirectUrl: String? }

    /// Uploads the recording and returns the URL to open in the browser.
    static func upload(_ pending: PendingUpload) async throws -> URL {
        guard let endpoint = URL(string: pending.importUrl) else { throw RecorderError.invalidImportURL }
        let audio = try Data(contentsOf: pending.fileURL, options: .mappedIfSafe)

        let boundary = "CVStudioRecorder-\(UUID().uuidString)"
        var body = Data()
        func append(_ string: String) { body.append(Data(string.utf8)) }
        func field(_ name: String, _ value: String) {
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }
        field("company", pending.company)
        field("jobId", pending.jobId)
        field("stereoChannels", "left-interviewer")
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"audio\"; filename=\"\(pending.fileURL.lastPathComponent)\"\r\n")
        append("Content-Type: audio/mp4\r\n\r\n")
        body.append(audio)
        append("\r\n--\(boundary)--\r\n")

        var request = URLRequest(url: endpoint, timeoutInterval: 600)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        let (data, response) = try await URLSession.shared.upload(for: request, from: body)
        guard let http = response as? HTTPURLResponse else { throw RecorderError.uploadFailed("No HTTP response") }
        guard (200..<300).contains(http.statusCode) else {
            let detail = String(data: data.prefix(200), encoding: .utf8) ?? ""
            throw RecorderError.uploadFailed("CV Studio returned HTTP \(http.statusCode). \(detail)")
        }

        // redirectUrl is normally a path like "/interview-review/123"; resolve it against
        // the import URL's origin (http://localhost:3333 by default). Absolute URLs pass through.
        let redirect = (try? JSONDecoder().decode(ImportResponse.self, from: data))?.redirectUrl ?? "/"
        return URL(string: redirect, relativeTo: endpoint)?.absoluteURL ?? endpoint
    }
}
