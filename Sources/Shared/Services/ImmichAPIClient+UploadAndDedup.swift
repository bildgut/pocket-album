import Foundation

extension ImmichAPIClient {
    // MARK: - Upload Checks

    /// Preflight check for duplicate files using their SHA-1 checksum.
    func checkBulkUpload(assets: [AssetBulkUploadCheckItem]) async throws -> [AssetBulkUploadCheckResult] {
        let url = baseURL.appending(path: "api/assets/bulk-upload-check")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)
        
        let body = ["assets": assets]
        request.httpBody = try jsonEncoder.encode(body)
        
        let (data, response) = try await performData(for: request, retryClass: .freely)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw APIError.httpError((response as? HTTPURLResponse)?.statusCode ?? -1)
        }
        
        let decoded = try jsonDecoder.decode(AssetBulkUploadCheckResponse.self, from: data)
        return decoded.results
    }
}

// MARK: - Data Models: Dedup
struct AssetBulkUploadCheckItem: Codable {
    let id: String
    let checksum: String // SHA-1 hex
}

struct AssetBulkUploadCheckResult: Codable {
    let id: String
    let action: String   // "accept" or "reject"
    let assetId: String? // the asset ID on the server if rejected/duplicate
    let isTrashed: Bool?
    let reason: String?
}

struct AssetBulkUploadCheckResponse: Codable {
    let results: [AssetBulkUploadCheckResult]
}
