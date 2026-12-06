import Foundation
import Combine
import GRDB

@MainActor
class PlaylistManager: ObservableObject {
    @Published var playlists: [PlaylistViewModel] = []
    
    private let db: DatabasePool
    private var cancellables = Set<AnyCancellable>()
    
    init(db: DatabasePool) {
        self.db = db
        refreshPlaylists()
        NotificationCenter.default.publisher(for: .libraryDidUpdate)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.refreshPlaylists()
            }
            .store(in: &cancellables)
    }
    
    func refreshPlaylists() {
        Task {
            let fetched = await Task.detached(priority: .userInitiated) { [db] in
                (try? db.fetchPlaylists()) ?? []
            }.value
            DispatchQueue.main.async {
                self.playlists = fetched
            }
        }
    }
    
    func createPlaylist(name: String) -> Int64? {
        if let id = try? db.createPlaylist(name: name) {
            refreshPlaylists()
            return id
        }
        return nil
    }

    func createSmartPlaylist(name: String, definition: SmartPlaylistDefinition) -> Int64? {
        if let id = try? db.createSmartPlaylist(name: name, definition: definition) {
            refreshPlaylists()
            return id
        }
        return nil
    }

    func updateSmartPlaylist(id: Int64, name: String, definition: SmartPlaylistDefinition) {
        do {
            try db.updateSmartPlaylist(id: id, name: name, definition: definition)
            refreshPlaylists()
        } catch {
            print("Failed to update smart playlist: \(error)")
        }
    }

    func previewSmartPlaylistCount(definition: SmartPlaylistDefinition) -> Int {
        (try? db.previewSmartPlaylistCount(definition: definition)) ?? 0
    }

    func fetchTracks(forPlaylistId id: Int64) -> [TrackViewModel] {
        (try? db.fetchTracks(forPlaylistId: id)) ?? []
    }
    
    func deletePlaylist(id: Int64) {
        try? db.deletePlaylist(id: id)
        refreshPlaylists()
    }
    
    func renamePlaylist(id: Int64, newName: String) {
        try? db.renamePlaylist(id: id, newName: newName)
        refreshPlaylists()
    }
    
    func addTracks(to playlistId: Int64, trackIds: [Int64]) {
        guard playlists.first(where: { $0.id == playlistId })?.isSmart != true else { return }
        do {
            try db.addTracksToPlaylist(playlistId: playlistId, trackIds: trackIds)
            loadPlaylists() // refresh
        } catch {
            print("Failed to add tracks to playlist: \(error)")
        }
    }
    
    func toggleFavorite(forTrackId trackId: Int64) throws -> Bool {
        return try db.toggleFavorite(forTrackId: trackId)
    }
    
    func loadPlaylists() {
        refreshPlaylists()
    }
}
