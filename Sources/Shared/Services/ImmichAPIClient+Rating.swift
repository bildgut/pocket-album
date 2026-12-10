import Foundation

extension ImmichAPIClient {
    /// `PUT /api/assets` (`AssetBulkUpdateDto`) — setzt die Bewertung (`0...5`) für eines oder mehrere Assets.
    /// `0` entfernt die Bewertung.
    func updateAssetsRating(ids: [String], rating: Int) async throws {
        guard !ids.isEmpty else { return }
        let clampedRating = min(max(rating, 0), 5)

        let url = baseURL.appending(path: "api/assets")
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        applyAuthHeaders(to: &request)

        let body: [String: Any] = [
            "ids": ids,
            "rating": clampedRating
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await performData(for: request, retryClass: .freely)
        let statusCode = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200...204).contains(statusCode) else {
            let bodyStr = String(data: data, encoding: .utf8) ?? "nil"
            AppLogger.api.error("updateAssetsRating(\(ids.count) Assets, rating: \(clampedRating)) fehlgeschlagen (\(statusCode)): \(bodyStr)")
            throw APIError.httpError(statusCode)
        }
        AppLogger.api.info("updateAssetsRating(\(ids.count) Assets, rating: \(clampedRating)) → \(statusCode)")
    }
}
