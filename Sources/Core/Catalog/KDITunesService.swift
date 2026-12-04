import Foundation

// App discovery via the public iTunes Search API (no key required).
// The catalog shows what exists; installation always requires a signed
// .ipa file supplied by the user (import or direct URL).

struct CatalogApp: Identifiable, Equatable {
    let id: Int64
    let name: String
    let artist: String
    let iconURL: URL?
    let summary: String
    let storeURL: URL?
    let price: String
    let minimumOS: String?
}

enum KDCatalogError: Error, LocalizedError {
    case badURL
    case httpStatus(Int)

    public var errorDescription: String? {
        switch self {
        case .badURL:
            return "Could not build the search request."
        case .httpStatus(let code):
            return "Catalog search failed (HTTP \(code))."
        }
    }
}

enum KDITunesService {

    static func search(term: String, limit: Int = 25) async throws -> [CatalogApp] {
        var components = URLComponents(string: "https://itunes.apple.com/search")!
        components.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "entity", value: "software"),
            URLQueryItem(name: "limit", value: String(limit)),
        ]
        guard let url = components.url else { throw KDCatalogError.badURL }

        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            if let http = response as? HTTPURLResponse {
                throw KDCatalogError.httpStatus(http.statusCode)
            }
            throw KDCatalogError.httpStatus(0)
        }

        struct SearchResponse: Decodable {
            struct Result: Decodable {
                let trackId: Int64
                let trackName: String
                let artistName: String?
                let artworkUrl100: String?
                let artworkUrl512: String?
                let description: String?
                let trackViewUrl: String?
                let formattedPrice: String?
                let minimumOsVersion: String?
            }
            let results: [Result]
        }

        let decoded = try JSONDecoder().decode(SearchResponse.self, from: data)
        return decoded.results.map { result in
            CatalogApp(
                id: result.trackId,
                name: result.trackName,
                artist: result.artistName ?? "",
                iconURL: URL(string: result.artworkUrl512 ?? result.artworkUrl100 ?? ""),
                summary: result.description ?? "",
                storeURL: result.trackViewUrl.flatMap(URL.init(string:)),
                price: result.formattedPrice ?? "",
                minimumOS: result.minimumOsVersion
            )
        }
    }
}
