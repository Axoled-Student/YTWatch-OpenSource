import Foundation

struct OnlineLibrarySnapshot: Codable, Equatable, Sendable {
    static let key = "onlineMusicLibrary"
    let revision: Date
    let playlists: [Playlist]

    func encoded() throws -> Data {
        try JSONEncoder().encode(self)
    }

    static func decode(_ data: Data) throws -> Self {
        try JSONDecoder().decode(Self.self, from: data)
    }
}
