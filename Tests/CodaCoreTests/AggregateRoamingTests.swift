import Foundation
import Testing
@testable import CodaCore

@Suite struct AggregateRoamingTests {
    private func track(_ id: Int, name: String, artist: String,
                       source: MusicProvider = .qq) -> Track {
        let song = ProviderSong(id: id, name: name, artists: artist, album: "b", coverURL: nil,
                                duration: 200, source: source)
        return Track(id: id, song: song, artists: [ArtistRef(id: 0, name: artist)],
                     album: AlbumRef(id: 0, name: "", picUrl: nil))
    }

    @Test func interleavesPlatformsAndDeduplicatesBySignature() {
        let buckets = [
            [track(1, name: "A", artist: "X"), track(2, name: "B", artist: "Y")],
            [track(3, name: " a ", artist: "x"), track(4, name: "C", artist: "Z")],
        ]
        let result = AggregateRoamingService.interleaveAndDeduplicate(buckets: buckets)
        #expect(result.map(\.id) == [1, 2, 4])
    }

    @Test func respectsExclusionsAndLimit() {
        let buckets = [[track(1, name: "A", artist: "X"), track(2, name: "B", artist: "Y"),
                        track(3, name: "C", artist: "Z")]]
        let result = AggregateRoamingService.interleaveAndDeduplicate(
            buckets: buckets, excludingIdentityKeys: [track(1, name: "A", artist: "X").identityKey], limit: 1)
        #expect(result.map(\.id) == [2])
    }
}

extension AggregateRoamingTests {
    @Test func sameNumericIDOnDifferentPlatformsIsNotDeduplicated() {
        // Bare ids collide across platforms; only the signature
        // dedup may drop a song, and these are different songs.
        let buckets = [
            [track(7, name: "A", artist: "X", source: .qq)],
            [track(7, name: "B", artist: "Y", source: .netease)],
        ]
        let result = AggregateRoamingService.interleaveAndDeduplicate(buckets: buckets)
        #expect(result.count == 2)
    }
}
