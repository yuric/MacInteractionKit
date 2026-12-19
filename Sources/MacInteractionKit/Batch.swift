import Foundation

/// Creates a JSON request for the host's authenticated transport. No background
/// work, retries or storage are started by this request builder.
public enum InteractionBatch {
    public enum Invalid: Error { case empty, endpoint }
    public static func request(for events: [Interaction], to endpoint: URL) throws -> URLRequest {
        guard !events.isEmpty else { throw Invalid.empty }
        guard allowed(endpoint) else { throw Invalid.endpoint }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(events)
        return request
    }

    /// Creates `PUT <server>/v1/frames/<sha256>` for a screenshot's JPEG. Pass the
    /// collector origin and add `Authorization: Bearer mik_…` yourself. HTTP 204 means
    /// stored. Retry 408, 429 and 5xx, after Retry-After when present. Drop the frame
    /// on any other status. The frame event and its bytes may arrive in either order.
    public static func frameRequest(for frame: InteractionFrame, server: URL) throws -> URLRequest {
        guard !frame.jpeg.isEmpty else { throw Invalid.empty }
        guard allowed(server), var url = URLComponents(url: server, resolvingAgainstBaseURL: true),
              url.query == nil, url.fragment == nil, url.percentEncodedPath.isEmpty || url.percentEncodedPath == "/"
        else { throw Invalid.endpoint }
        url.path = "/v1/frames/" + frame.sha256
        guard let endpoint = url.url else { throw Invalid.endpoint }
        return frameRequest(for: frame, at: endpoint)
    }

    /// For a frame URL that the caller has already validated.
    static func frameRequest(for frame: InteractionFrame, at endpoint: URL) -> URLRequest {
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "PUT"
        request.httpShouldHandleCookies = false
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        request.httpBody = frame.jpeg
        return request
    }

    private static func allowed(_ endpoint: URL) -> Bool {
        guard let host = endpoint.host, !host.isEmpty, endpoint.user == nil, endpoint.password == nil else { return false }
        return endpoint.scheme == "https" || (endpoint.scheme == "http" && host == "127.0.0.1")
    }
}
