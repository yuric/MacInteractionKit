import Foundation

/// Creates a JSON request for the host's authenticated transport. No background
/// work, retries or storage are started by this request builder.
public enum InteractionBatch {
    public enum Invalid: Error { case empty, endpoint }
    public static func request(for events: [Interaction], to endpoint: URL) throws -> URLRequest {
        guard !events.isEmpty else { throw Invalid.empty }
        guard let host = endpoint.host, !host.isEmpty, endpoint.user == nil, endpoint.password == nil,
              endpoint.scheme == "https" || (endpoint.scheme == "http" && host == "127.0.0.1")
        else { throw Invalid.endpoint }
        var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(events)
        return request
    }
}
