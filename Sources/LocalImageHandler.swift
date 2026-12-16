import Foundation
import WebKit

/// Serves `mdrd-image:` requests from the page, off the main thread.
struct LocalImageHandler: URLSchemeHandler {
    func reply(for request: URLRequest) -> AsyncThrowingStream<URLSchemeTaskResult, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .utility) {
                do {
                    guard let url = request.url else { throw CocoaError(.fileReadInvalidFileName) }
                    let image = try ImagePolicy.load(url)
                    continuation.yield(.response(URLResponse(
                        url: url, mimeType: image.mimeType, expectedContentLength: image.data.count,
                        textEncodingName: nil)))
                    continuation.yield(.data(image.data))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
