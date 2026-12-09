import Foundation
import AVFoundation
import WatchConnectivity
import WatchKit

/// Records on the watch itself and uploads the finished file STRAIGHT to Sharp's
/// Cloud Computer (background URLSession — over the phone's connection, Wi-Fi or
/// cellular), so it's transcribed and saved without the iPhone app ever opening.
/// Only if that upload fails does it fall back to handing the file to the
/// iPhone over WatchConnectivity.
final class WatchRecorder: NSObject, ObservableObject, WCSessionDelegate, URLSessionTaskDelegate {
    static let shared = WatchRecorder()
    static let uploadURL = URL(string: "https://207-148-6-194.sslip.io/v/aa6edc0decd726d1aef6f3e7ec489965/upload")!
    private lazy var uploads: URLSession = {
        let c = URLSessionConfiguration.background(withIdentifier: "com.connor.scribbly.watch.upload")
        c.sessionSendsLaunchEvents = true
        c.isDiscretionary = false
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()
    private var outbox: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("outbox")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    @Published var isRecording = false
    @Published var elapsed: TimeInterval = 0
    @Published var status: String = ""
    @Published var pendingTransfers = 0
    /// Recordings still on the watch (not yet confirmed by the server).
    @Published var waiting = 0
    @Published var sendingNow = false
    /// A plain session for the "Send now" button: it goes immediately, instead
    /// of whenever watchOS decides to run a background transfer.
    private lazy var now: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 120
        c.timeoutIntervalForResource = 1800
        c.waitsForConnectivity = false
        return URLSession(configuration: c)
    }()

    private var recorder: AVAudioRecorder?
    private var timer: Timer?
    private var startedAt: Date?
    private var fileURL: URL?
    /// Outbox file names this launch has handed to the direct upload and not yet
    /// heard back about (main thread only) — so a retry sweep never sends twice.
    private var inFlight = Set<String>()

    override init() {
        super.init()
        _ = uploads   // reconnect to any upload still running from a previous launch
        if WCSession.isSupported() {
            WCSession.default.delegate = self
            WCSession.default.activate()
        }
        retryOutbox()
        countWaiting()
    }

    private func outboxFiles() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: outbox, includingPropertiesForKeys: [.creationDateKey])) ?? [])
            .filter { $0.pathExtension.lowercased() == "m4a" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    func countWaiting() {
        let n = outboxFiles().count
        DispatchQueue.main.async { self.waiting = n }
    }

    /// The "Send now" button: every recording still on the watch goes up right
    /// now, one after another. Any slow background transfer for the same file is
    /// cancelled first; the server matches upload ids, so nothing is saved twice.
    func sendAllNow() {
        guard !sendingNow else { return }
        let files = outboxFiles()
        guard !files.isEmpty else { status = "Everything's already sent."; return }
        sendingNow = true
        status = "Sending \(files.count)…"
        uploads.getAllTasks { tasks in
            tasks.forEach { $0.cancel() }
            Task {
                let fmt = DateFormatter(); fmt.dateFormat = "MMM d, h:mm a"
                var sent = 0, failed = 0
                for (i, file) in files.enumerated() {
                    await MainActor.run { self.status = "Sending \(i + 1) of \(files.count)…" }
                    let created = (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
                    var req = URLRequest(url: Self.uploadURL)
                    req.httpMethod = "POST"
                    req.setValue("audio/mp4", forHTTPHeaderField: "Content-Type")
                    let title = "Watch memo — \(fmt.string(from: created))"
                    req.setValue(title.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "Watch%20memo", forHTTPHeaderField: "x-title")
                    req.setValue("m4a", forHTTPHeaderField: "x-ext")
                    req.setValue("watch-" + file.lastPathComponent, forHTTPHeaderField: "x-upload-id")
                    do {
                        let (_, resp) = try await self.now.upload(for: req, fromFile: file)
                        if (200..<300).contains((resp as? HTTPURLResponse)?.statusCode ?? 0) {
                            try? FileManager.default.removeItem(at: file); sent += 1
                        } else { failed += 1 }
                    } catch { failed += 1 }
                }
                // Anything the server couldn't take goes to the iPhone instead.
                if failed > 0, WCSession.default.activationState == .activated {
                    for file in self.outboxFiles() where !WCSession.default.outstandingFileTransfers.contains(where: { $0.file.fileURL.lastPathComponent == file.lastPathComponent }) {
                        WCSession.default.transferFile(file, metadata: ["title": "Watch memo", "duration": 0.0])
                    }
                }
                await MainActor.run {
                    self.sendingNow = false
                    self.countWaiting()
                    self.pendingTransfers = WCSession.default.outstandingFileTransfers.count
                    self.status = failed == 0 ? "Sent \(sent) — transcribing now." : "Sent \(sent). \(failed) going through your iPhone."
                }
            }
        }
    }

    /// Re-sends every outbox file that has no upload task and no
    /// WatchConnectivity transfer running — e.g. one whose send failed, or that
    /// was waiting when the app was killed. Runs on launch and on WCSession
    /// activation.
    func retryOutbox() {
        let files = ((try? FileManager.default.contentsOfDirectory(
            at: outbox, includingPropertiesForKeys: [.creationDateKey])) ?? [])
            .filter { $0.pathExtension.lowercased() == "m4a" }
        guard !files.isEmpty else { return }
        uploads.getAllTasks { tasks in
            let uploading = Set(tasks.compactMap { task -> String? in
                guard let path = task.taskDescription?.components(separatedBy: "\n").first, !path.isEmpty else { return nil }
                return URL(fileURLWithPath: path).lastPathComponent
            })
            DispatchQueue.main.async {
                var transferring = Set<String>()
                if WCSession.isSupported(), WCSession.default.activationState == .activated {
                    transferring = Set(WCSession.default.outstandingFileTransfers.map { $0.file.fileURL.lastPathComponent })
                }
                let fmt = DateFormatter(); fmt.dateFormat = "MMM d, h:mm a"
                for file in files {
                    let name = file.lastPathComponent
                    guard !uploading.contains(name), !transferring.contains(name), !self.inFlight.contains(name),
                          FileManager.default.fileExists(atPath: file.path) else { continue }
                    let created = (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
                    self.upload(file, title: "Watch memo — \(fmt.string(from: created))", duration: 0)
                }
            }
        }
    }

    func start() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.record, mode: .default)
            try session.setActive(true)
        } catch { status = "Mic unavailable: \(error.localizedDescription)"; return }
        session.requestRecordPermission { [weak self] ok in
            DispatchQueue.main.async {
                guard let self else { return }
                guard ok else { self.status = "Microphone access is off — allow it in the Watch app settings."; return }
                self.begin()
            }
        }
    }

    private func begin() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("watch-\(Int(Date().timeIntervalSince1970)).m4a")
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 22_050,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
        ]
        do {
            let r = try AVAudioRecorder(url: url, settings: settings)
            guard r.record() else { status = "Could not start recording. Tap again."; return }
            recorder = r; fileURL = url; startedAt = Date()
            isRecording = true; elapsed = 0; status = ""
            WKInterfaceDevice.current().play(.start)   // tone + tap: recording began
            timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                guard let self, let s = self.startedAt else { return }
                self.elapsed = max(self.elapsed, Date().timeIntervalSince(s))
            }
        } catch { status = "Could not start recording (\(error.localizedDescription)). Tap again." }
    }

    func finish() {
        timer?.invalidate(); timer = nil
        recorder?.stop(); recorder = nil
        if isRecording { WKInterfaceDevice.current().play(.stop) }   // tone + tap: recording ended
        isRecording = false
        try? AVAudioSession.sharedInstance().setActive(false)
        guard let url = fileURL else { return }
        let dur = elapsed
        let fmt = DateFormatter(); fmt.dateFormat = "MMM d, h:mm a"
        let title = "Watch memo — \(fmt.string(from: Date()))"
        fileURL = nil; elapsed = 0
        // Move out of tmp so the background upload can always read it.
        let fm = FileManager.default
        let kept = outbox.appendingPathComponent(url.lastPathComponent)
        var toSend: URL?
        do {
            try fm.moveItem(at: url, to: kept)
            toSend = kept
        } catch {
            // Move failed: try a copy, else send straight from tmp — but never
            // start an upload of a file that isn't there.
            if (try? fm.copyItem(at: url, to: kept)) != nil {
                try? fm.removeItem(at: url)
                toSend = kept
            } else if fm.fileExists(atPath: url.path) {
                toSend = url
            }
        }
        guard let file = toSend else {
            status = "The recording couldn't be saved on the watch."
            return
        }
        upload(file, title: title, duration: dur)
    }

    func discard() {
        timer?.invalidate(); timer = nil
        recorder?.stop(); recorder = nil
        isRecording = false; elapsed = 0
        if let url = fileURL { try? FileManager.default.removeItem(at: url) }
        fileURL = nil; status = "Discarded."
        try? AVAudioSession.sharedInstance().setActive(false)
    }

    private func upload(_ file: URL, title: String, duration: TimeInterval) {
        inFlight.insert(file.lastPathComponent)
        var req = URLRequest(url: Self.uploadURL)
        req.httpMethod = "POST"
        req.setValue("audio/mp4", forHTTPHeaderField: "Content-Type")
        req.setValue(title.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "Watch%20memo", forHTTPHeaderField: "x-title")
        req.setValue("m4a", forHTTPHeaderField: "x-ext")
        req.setValue("watch-" + file.lastPathComponent, forHTTPHeaderField: "x-upload-id")
        let task = uploads.uploadTask(with: req, fromFile: file)
        // Remember what to fall back with if the upload fails.
        task.taskDescription = [file.path, title, String(duration)].joined(separator: "\n")
        task.resume()
        status = "Uploading — no need to open your iPhone."
    }

    // MARK: URLSession (direct upload)
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let parts = (task.taskDescription ?? "").components(separatedBy: "\n")
        guard parts.count == 3 else { return }
        // The container path can change between launches; the name can't.
        let name = URL(fileURLWithPath: parts[0]).lastPathComponent
        let inOutbox = outbox.appendingPathComponent(name)
        let file = FileManager.default.fileExists(atPath: inOutbox.path) ? inOutbox : URL(fileURLWithPath: parts[0])
        DispatchQueue.main.async { self.inFlight.remove(name) }
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        let code = (task.response as? HTTPURLResponse)?.statusCode ?? 0
        if error == nil, (200..<300).contains(code) {
            try? FileManager.default.removeItem(at: file)
            DispatchQueue.main.async { self.status = "Sent — transcribing on the server."; self.countWaiting() }
        } else {
            // Fallback: hand it to the iPhone, which uploads it the same way.
            let meta: [String: Any] = ["title": parts[1], "duration": Double(parts[2]) ?? 0]
            DispatchQueue.main.async {
                if WCSession.default.activationState == .activated {
                    WCSession.default.transferFile(file, metadata: meta)
                    self.pendingTransfers = WCSession.default.outstandingFileTransfers.count
                    self.status = "Couldn't reach the server — sending through your iPhone instead."
                } else {
                    self.status = "Couldn't upload — saved on the watch, will retry."
                }
            }
        }
    }

    // MARK: WCSessionDelegate
    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        guard state == .activated else { return }
        DispatchQueue.main.async {
            self.pendingTransfers = session.outstandingFileTransfers.count
            self.retryOutbox()
        }
    }
    func session(_ session: WCSession, didFinish fileTransfer: WCSessionFileTransfer, error: Error?) {
        DispatchQueue.main.async {
            self.pendingTransfers = session.outstandingFileTransfers.count
            if let error { self.status = "Send failed (\(error.localizedDescription)) — will retry." }
            else {
                self.status = "Delivered to iPhone."
                try? FileManager.default.removeItem(at: fileTransfer.file.fileURL)
                try? FileManager.default.removeItem(at: self.outbox.appendingPathComponent(fileTransfer.file.fileURL.lastPathComponent))
            }
        }
    }
}
