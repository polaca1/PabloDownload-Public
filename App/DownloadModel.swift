import Foundation
import SwiftUI

func fileSize(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount:n,countStyle:.file) }
struct APIError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@MainActor final class DownloadModel: ObservableObject {
    @Published var pendingURL: String?
    @Published var error: String?
}
