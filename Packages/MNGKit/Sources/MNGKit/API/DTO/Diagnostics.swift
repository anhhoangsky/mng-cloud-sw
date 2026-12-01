import Foundation

/// Answer of `POST /api/v1/diagnostics`.
public struct DiagnosticsUploadResponse: Decodable, Equatable, Sendable {
    /// The server stored the report.
    public let ok: Bool
    /// The report code shown to the person and used to find the file on the
    /// server.
    public let id: String
}
