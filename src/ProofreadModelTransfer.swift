import Darwin
import Foundation

// One delegate per transfer. URLSession serializes delegate callbacks. A
// cancelled task closes the session and keeps the already received prefix.
private final class ProofreadRangeTransfer: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    let endpoint: URL
    let entry: ProofreadModelIndex.Entry
    let archiveSize: UInt64
    let partial: FileHandle
    let progress: @Sendable (UInt64) -> Void
    private let lifecycle = NSLock()
    private var task: URLSessionDataTask?
    private var cancelled = false
    private var result: CheckedContinuation<Void, Error>?
    var received: UInt64
    var failure: Error?
    var lastReport = ProcessInfo.processInfo.systemUptime - 1
    private var range: String { "bytes=\(entry.offset + received)-\(entry.offset + entry.size - 1)" }

    init(endpoint: URL, entry: ProofreadModelIndex.Entry, archiveSize: UInt64, partial: FileHandle,
         received: UInt64, progress: @escaping @Sendable (UInt64) -> Void) {
        self.endpoint = endpoint
        self.entry = entry
        self.archiveSize = archiveSize
        self.partial = partial
        self.received = received
        self.progress = progress
    }

    private func permits(_ url: URL?) -> Bool {
        guard let url, url.user == nil, url.password == nil else { return false }
        if endpoint.scheme == "http", endpoint.host == "127.0.0.1" {
            return url.scheme == "http" && url.host == endpoint.host && url.port == endpoint.port
        }
        return url.scheme == "https" && (url.port == nil || url.port == 443)
            && ["github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com"].contains(url.host)
    }

    private func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 35)
        request.httpMethod = "GET"
        request.setValue(range, forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        request.setValue("NotesCopilot-Proofreading", forHTTPHeaderField: "User-Agent")
        return request
    }

    func run() async throws {
        guard permits(endpoint) else { throw ProofreadModelFailure.server }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lifecycle.withLock {
                    guard !cancelled else { continuation.resume(throwing: CancellationError()); return }
                    result = continuation
                    let task = session.dataTask(with: request(endpoint))
                    self.task = task
                    task.resume()
                }
            }
        } onCancel: {
            self.lifecycle.withLock {
                self.cancelled = true
                self.task?.cancel()
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(newRequest.url.flatMap { permits($0) ? request($0) : nil })
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let contentRange = "bytes \(entry.offset + received)-\(entry.offset + entry.size - 1)/\(archiveSize)"
        guard let response = response as? HTTPURLResponse, permits(response.url), response.statusCode == 206,
              response.value(forHTTPHeaderField: "Content-Range") == contentRange,
              [nil, "identity"].contains(response.value(forHTTPHeaderField: "Content-Encoding")) else {
            failure = ProofreadModelFailure.server
            completionHandler(.cancel)
            return
        }
        progress(received)
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        do {
            guard UInt64(data.count) <= entry.size - received else { throw ProofreadModelFailure.server }
            try partial.write(contentsOf: data)
            received += UInt64(data.count)
            let now = ProcessInfo.processInfo.systemUptime
            if received == entry.size || now - lastReport >= 0.125 {
                lastReport = now
                progress(received)
            }
        } catch {
            failure = error
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let continuation = lifecycle.withLock {
            let continuation = result
            result = nil
            self.task = nil
            return continuation
        }
        do {
            try partial.synchronize()
            if let failure { throw failure }
            if let error {
                let failure = ProofreadModelFailure.classify(error)
                // The transport can report a POSIX denial when networking is restricted.
                throw failure == .unsafeStorage ? ProofreadModelFailure.unavailable : failure
            }
            guard received == entry.size else { throw ProofreadModelFailure.incomplete }
            continuation?.resume()
        } catch { continuation?.resume(throwing: error) }
    }
}

enum ProofreadModelTransfer {
    static func fetch(entry: ProofreadModelIndex.Entry, archiveSize: UInt64, from endpoint: URL, into url: URL,
                      progress: @escaping @Sendable (UInt64) -> Void) async throws {
        try Task.checkCancellation()
        let fd = open(url.path, O_RDWR | O_CREAT | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ProofreadModelFile.posix() }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == getuid(),
              info.st_nlink == 1, info.st_mode & 0o777 == 0o600,
              info.st_size >= 0, UInt64(info.st_size) <= entry.size else { throw ProofreadModelFailure.unsafeStorage }
        let received = UInt64(info.st_size)
        if received == entry.size { progress(received); return }
        try ProofreadModelFile.assertSpace(entry.size - received, at: url.deletingLastPathComponent())
        try file.seek(toOffset: received)
        try await ProofreadRangeTransfer(endpoint: endpoint, entry: entry, archiveSize: archiveSize, partial: file,
                                        received: received, progress: progress).run()
    }
}
