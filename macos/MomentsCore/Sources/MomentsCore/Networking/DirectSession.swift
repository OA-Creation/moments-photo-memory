import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Connections for requests to an AI service, which carry a key and the
/// person's content: they talk to the address they were given and to no other.
///
/// Left to itself, `URLSession` follows a redirect and takes the request's
/// headers along, so a service could pass a key on to another address. Here
/// a redirect is the answer: the caller reads its 3xx status as a failure.
public enum DirectSession {
    public static func session(configuration: URLSessionConfiguration) -> URLSession {
        URLSession(configuration: configuration, delegate: RedirectRefusal(), delegateQueue: nil)
    }
}

/// Answers every redirect with no.
public final class RedirectRefusal: NSObject, URLSessionTaskDelegate, Sendable {
    public func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
