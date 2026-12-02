import Foundation
import ObjectiveC
import AVFoundation

/// The transport for every recording and audio file Scribbly sends: one file
/// streamed whole to the box, which transcribes, summarizes and saves it.
enum AudioUpload {

    struct Result {
        let entryID: String
        let title: String
        /// Set when the box accepted the upload as an async job (202 + jobId).
        var jobID: String? = nil
    }

    enum Failure: LocalizedError {
        case storage(Int, String)
        case server(Int, String)
        case noEntryID(String)
        case unverified(String)
        case emptyTranscript

        /// Plain-words cause. Strips JSON so a person never reads a raw server body.
        static func human(_ code: Int, _ body: String) -> String {
            var msg = body
            if let d = body.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                msg = (o["error"] as? String) ?? (o["message"] as? String) ?? body
            }
            msg = msg.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            switch code {
            case -1, 0:      return msg.isEmpty ? "no connection to the server." : String(msg.prefix(120)) + " (no connection)"
            case 500...599:  return "the server had a problem (HTTP \(code))." + (msg.isEmpty ? "" : " " + String(msg.prefix(100)))
            case 429:        return "the server is busy right now."
            default:         return (msg.isEmpty ? "HTTP \(code)." : String(msg.prefix(140)))
            }
        }

        var errorDescription: String? {
            switch self {
            case .storage(let c, let b): return "Upload failed: " + Failure.human(c, b)
            case .server(let c, let b):  return "Processing failed: " + Failure.human(c, b)
            case .noEntryID(let b):      return "Server did not confirm a saved note: \(b.prefix(140))"
            case .unverified(let id):    return "Note \(id) was not found in the library after saving."
            case .emptyTranscript:       return "No speech was found in that recording."
            }
        }
    }

    /// Raw recording → AAC .m4a (about a tenth the size). nil if it can't be
    /// converted, in which case the original is sent as-is.
    static func compressForUpload(_ src: URL, key: String) async -> URL? {
        let safe = key.replacingOccurrences(of: "/", with: "_")
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("upload-\(safe).m4a")
        try? FileManager.default.removeItem(at: out)
        let asset = AVURLAsset(url: src)
        guard let ex = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else { return nil }
        ex.outputURL = out
        ex.outputFileType = .m4a
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in ex.exportAsynchronously { c.resume() } }
        guard ex.status == .completed,
              let size = (try? out.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > 1000 else {
            try? FileManager.default.removeItem(at: out); return nil
        }
        return out
    }

    // MARK: - One-shot server pipeline

    /// Streams one audio file to the box, which transcribes + summarizes + saves
    /// it whole — no client-side splitting, no per-part calls, no length ceiling.
    /// Returns the saved entry. Progress reflects real bytes on the wire; once
    /// the upload completes the work continues on the server even if the app dies.
    static func ingestWhole(fileURL: URL, title: String?, mime: String = "audio/m4a", location: String? = nil,
                            appendTo: String? = nil, kind: String? = nil, uploadID: String? = nil,
                            onProgress: (@Sendable (Double) -> Void)? = nil) async throws -> Result {
        // Recordings are kept as raw audio on the phone (crash-safe), which is
        // ~10x bigger than needed. Send a compressed copy instead.
        var fileURL = fileURL, mime = mime
        var compressed: URL?
        if ["caf", "wav", "aif", "aiff"].contains(fileURL.pathExtension.lowercased()),
           let small = await compressForUpload(fileURL, key: uploadID ?? UUID().uuidString) {
            compressed = small; fileURL = small; mime = "audio/m4a"
        }
        defer { if let compressed { try? FileManager.default.removeItem(at: compressed) } }
        var req = URLRequest(url: URL(string: CorpusAPI.voiceIngestURL)!)
        req.httpMethod = "POST"
        req.setValue(mime, forHTTPHeaderField: "Content-Type")
        // Tell the box the true container so it names the temp file correctly and
        // ffmpeg/Groq see the real format — otherwise everything looks like m4a.
        let ext = fileURL.pathExtension.lowercased()
        if !ext.isEmpty { req.setValue(ext, forHTTPHeaderField: "x-ext") }
        #if targetEnvironment(simulator)
        // QA rig / simulator: the server accepts and discards it, so test
        // recordings never land in the real library or Activity.
        req.setValue("1", forHTTPHeaderField: "x-qa")
        #endif
        if let title, let enc = title.addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
            req.setValue(enc, forHTTPHeaderField: "x-title")
        }
        if let location, let enc = location.addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
            req.setValue(enc, forHTTPHeaderField: "x-location")
        }
        if let kind, let enc = kind.addingPercentEncoding(withAllowedCharacters: .alphanumerics) {
            req.setValue(enc, forHTTPHeaderField: "x-source-kind")
        }
        if let t = AuthTokens.access { req.setValue(t, forHTTPHeaderField: "x-auth") }
        // Same id on every resend, so the server never makes two entries from one recording.
        if let uploadID { req.setValue(uploadID, forHTTPHeaderField: "x-upload-id") }
        if let a = appendTo, let enc = a.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            req.setValue(enc, forHTTPHeaderField: "x-append-to")
        }
        // A background session: iOS keeps sending the file after the app is
        // switched away from or locked, instead of dropping it after ~30 seconds.
        let (data, resp) = try await BackgroundUploads.shared.upload(req, file: fileURL, onProgress: onProgress)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? -1
        let body = String(data: data, encoding: .utf8) ?? ""
        guard (200..<300).contains(code) else { throw Failure.server(code, body) }
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]

        // New async box: upload is accepted the instant bytes land (202) and the
        // box finishes transcription + save on its own clock. The phone is done.
        if let obj, obj["accepted"] as? Bool == true, let jobId = obj["jobId"] as? String {
            return Result(entryID: jobId, title: title ?? "Recording", jobID: jobId)
        }
        // Back-compat: an older synchronous box returns the finished entry inline.
        if let entry = obj?["entry"] as? [String: Any], let id = entry["id"] as? String {
            return Result(entryID: id, title: (entry["title"] as? String) ?? title ?? "Recording")
        }
        if let id = obj?["entryId"] as? String {
            return Result(entryID: id, title: title ?? "Recording")
        }
        throw Failure.server(code, (obj?["error"] as? String) ?? body)
    }
}

/// Uploads that survive the app leaving the screen. iOS runs them in its own
/// process; results come back through the delegate (and relaunch the app when
/// it was closed, via handleEventsForBackgroundURLSession).
final class BackgroundUploads: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = BackgroundUploads()
    static let identifier = "com.connor.scribbly.uploads"

    private let lock = NSLock()
    private var bodies: [Int: Data] = [:]
    private var waiting: [Int: CheckedContinuation<(Data, URLResponse), Error>] = [:]
    private var progress: [Int: @Sendable (Double) -> Void] = [:]
    /// Set by the app delegate when iOS wakes us for finished uploads.
    var finishedEventsHandler: (() -> Void)?

    lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        cfg.isDiscretionary = false
        cfg.sessionSendsLaunchEvents = true
        cfg.timeoutIntervalForResource = 6 * 3600
        return URLSession(configuration: cfg, delegate: self, delegateQueue: nil)
    }()

    func upload(_ req: URLRequest, file: URL, onProgress: (@Sendable (Double) -> Void)?) async throws -> (Data, URLResponse) {
        // If this recording is already on its way (a transfer iOS kept going while
        // the app was closed), follow that one instead of sending it a second time.
        let id = req.value(forHTTPHeaderField: "x-upload-id")
        let running = await session.allTasks.first {
            id != nil && $0.state == .running && $0.originalRequest?.value(forHTTPHeaderField: "x-upload-id") == id
        }
        return try await withCheckedThrowingContinuation { cont in
            let task = running ?? session.uploadTask(with: req, fromFile: file)
            lock.lock()
            waiting[task.taskIdentifier] = cont
            if running == nil { bodies[task.taskIdentifier] = Data() }
            if let onProgress { progress[task.taskIdentifier] = onProgress }
            lock.unlock()
            if running == nil { task.resume() }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        lock.lock(); let cb = progress[task.taskIdentifier]; lock.unlock()
        cb?(Double(totalBytesSent) / Double(totalBytesExpectedToSend))
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock(); bodies[dataTask.taskIdentifier, default: Data()].append(data); lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let cont = waiting.removeValue(forKey: task.taskIdentifier)
        let body = bodies.removeValue(forKey: task.taskIdentifier) ?? Data()
        progress.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        // No waiter means the app was closed mid-upload; the recording is still
        // queued on the phone and its resend is matched by upload id on the server.
        guard let cont else { return }
        if let error { cont.resume(throwing: error) }
        else { cont.resume(returning: (body, task.response ?? URLResponse())) }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async {
            let h = self.finishedEventsHandler
            self.finishedEventsHandler = nil
            h?()
        }
    }
}
