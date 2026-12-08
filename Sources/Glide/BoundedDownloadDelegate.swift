import Foundation

final class BoundedDownloadDelegate: NSObject, URLSessionDataDelegate {
    private let maxBytes: Int64
    private let fileURL: URL?
    private let queue: OperationQueue
    private var task: URLSessionDataTask?
    private var fileHandle: FileHandle?
    private var buffer = Data()
    private var received: Int64 = 0
    private var gotResponse = false
    private var cancelled = false
    private var failure: Error?
    private var continuation: CheckedContinuation<Data, Error>?

    init(maxBytes: Int64, fileURL: URL?, queue: OperationQueue) {
        self.maxBytes = maxBytes
        self.fileURL = fileURL
        self.queue = queue
    }

    func start(request: URLRequest, session: URLSession, continuation: CheckedContinuation<Data, Error>) {
        queue.addOperation {
            if self.cancelled {
                session.invalidateAndCancel()
                continuation.resume(throwing: CancellationError())
                return
            }
            self.continuation = continuation
            if let fileURL = self.fileURL {
                do {
                    guard FileManager.default.createFile(atPath: fileURL.path, contents: nil) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    self.fileHandle = try FileHandle(forWritingTo: fileURL)
                } catch {
                    self.continuation = nil
                    session.invalidateAndCancel()
                    continuation.resume(throwing: error)
                    return
                }
            }
            let dataTask = session.dataTask(with: request)
            self.task = dataTask
            dataTask.resume()
        }
    }

    func cancel() {
        queue.addOperation {
            self.cancelled = true
            self.task?.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            failure = Updater.UpdateError.badResponse
            completionHandler(.cancel)
            return
        }
        let headerValue = http.value(forHTTPHeaderField: "Content-Length")
        guard Updater.isContentLengthAllowed(http.expectedContentLength, maxBytes: maxBytes),
              Updater.isContentLengthHeaderAllowed(headerValue, maxBytes: maxBytes) else {
            NSLog("Glide: update download rejected — Content-Length (%lld / %@) exceeds limit of %lld bytes",
                  http.expectedContentLength, headerValue ?? "nil", maxBytes)
            failure = Updater.UpdateError.tooLarge
            completionHandler(.cancel)
            return
        }
        gotResponse = true
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else {
            dataTask.cancel()
            return
        }
        let nextTotal = received.addingReportingOverflow(Int64(data.count))
        guard !nextTotal.overflow, Updater.isByteCountAllowed(nextTotal.partialValue, maxBytes: maxBytes) else {
            NSLog("Glide: update download aborted — streamed bytes exceeded limit of %lld bytes", maxBytes)
            failure = Updater.UpdateError.tooLarge
            dataTask.cancel()
            return
        }
        received = nextTotal.partialValue
        if let fileHandle {
            do {
                try fileHandle.write(contentsOf: data)
            } catch {
                failure = error
                dataTask.cancel()
            }
        } else {
            buffer.append(data)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        try? fileHandle?.close()
        fileHandle = nil
        self.task = nil
        session.invalidateAndCancel()
        guard let cont = continuation else { return }
        continuation = nil
        if let failure {
            cont.resume(throwing: failure)
        } else if let error {
            cont.resume(throwing: error)
        } else if !gotResponse {
            cont.resume(throwing: Updater.UpdateError.badResponse)
        } else if !Updater.isByteCountAllowed(received, maxBytes: maxBytes) {
            cont.resume(throwing: Updater.UpdateError.tooLarge)
        } else {
            cont.resume(returning: buffer)
        }
    }
}
