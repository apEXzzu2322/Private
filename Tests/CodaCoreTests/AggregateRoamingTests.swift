import Foundation
import Testing
@testable import CodaCore

@Suite struct AggregateRoamingTests {
    private func track(_ id: Int, name: String, artist: String,
                       source: MusicProvider = .qq, duration: Double = 200) -> Track {
        let song = ProviderSong(id: id, name: name, artists: artist, album: "b", coverURL: nil,
                                duration: duration, source: source)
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

extension AggregateRoamingTests {
    @Test func weightedLanesContributeByFrequency() {
        let buckets = [
            [track(1, name: "A1", artist: "X"), track(2, name: "A2", artist: "X"),
             track(3, name: "A3", artist: "X")],
            [track(4, name: "B1", artist: "Y"), track(5, name: "B2", artist: "Y")],
        ]
        let result = AggregateRoamingService.interleaveAndDeduplicate(
            buckets: buckets, weights: [2, 1])
        #expect(result.map(\.id) == [1, 2, 4, 3, 5])
    }

    @Test func duplicatesDoNotConsumeLaneQuota() {
        let buckets = [
            [track(1, name: "A", artist: "X"), track(2, name: "A", artist: "X"),
             track(3, name: "B", artist: "X")],
            [track(4, name: "C", artist: "Y")],
        ]
        let result = AggregateRoamingService.interleaveAndDeduplicate(
            buckets: buckets, weights: [2, 1])
        #expect(result.map(\.id) == [1, 3, 4])
    }

    @Test func sameRecordingAcrossPlatformsDeduplicates() {
        // Feat. annotation and a 2-second length difference are the
        // same recording listed by two catalogs.
        let buckets = [
            [track(1, name: "Song (feat. Z)", artist: "X", source: .qq, duration: 202)],
            [track(2, name: "Song", artist: "X", source: .netease, duration: 200)],
        ]
        let result = AggregateRoamingService.interleaveAndDeduplicate(buckets: buckets)
        #expect(result.map(\.id) == [1])
    }

    @Test func liveVersionIsNotDeduplicatedAgainstStudio() {
        let buckets = [
            [track(1, name: "Song", artist: "X", source: .qq)],
            [track(2, name: "Song (Live)", artist: "X", source: .netease)],
        ]
        let result = AggregateRoamingService.interleaveAndDeduplicate(buckets: buckets)
        #expect(result.count == 2)
    }

    @Test func veryDifferentLengthIsNotDeduplicated() {
        let buckets = [
            [track(1, name: "Song", artist: "X", source: .qq, duration: 200)],
            [track(2, name: "Song", artist: "X", source: .netease, duration: 260)],
        ]
        let result = AggregateRoamingService.interleaveAndDeduplicate(buckets: buckets)
        #expect(result.count == 2)
    }

    @Test func excludingTracksDeduplicatesByRecording() {
        let queued = track(1, name: "Song", artist: "X", source: .qq)
        let buckets = [[track(2, name: "Song", artist: "X", source: .netease),
                        track(3, name: "Other", artist: "Y", source: .netease)]]
        let result = AggregateRoamingService.interleaveAndDeduplicate(
            buckets: buckets, excludingTracks: [queued])
        #expect(result.map(\.id) == [3])
    }
}
