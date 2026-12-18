import Foundation
import Testing
@testable import CodaCore

@MainActor @Suite struct AggregateExploreTests {
    private func playlist(_ id: Int) throws -> PlaylistSummary {
        try JSONDecoder().decode(PlaylistSummary.self, from: Data(#"{"id":\#(id),"name":"歌单"}"#.utf8))
    }

    private let category = ExploreCategory(title: "测试", sources: [
        .init(provider: .netease, feed: .category("华语")),
        .init(provider: .qq, feed: .category(1)),
        .init(provider: .kugou, feed: .category(7)),
    ])

    @Test func emptyProvidersHaveNoExploreCategories() {
        #expect(ExploreCategory.all(of: []).isEmpty)
    }

    @Test func capsulesGroupByTierAndFeaturedFillsToThree() {
        func kind(_ title: String, _ tier: ExploreTier) -> ExploreCategory {
            .init(title: title, sources: [], tier: tier)
        }
        let categories = [
            kind("推荐歌单", .recommended),
            kind("热门飙升", .popular),
            kind("官方", .curated),
            kind("学习专注", .curated),
            kind("华语", .styles),
            kind("运动健身", .styles),
        ]
        // Two primary kinds top up with the plain curated kind.
        #expect(categories.exploreCategories(in: .featured).map(\.title)
            == ["推荐歌单", "热门飙升", "官方"])
        #expect(categories.exploreCategories(in: .styles).map(\.title) == ["华语"])
        #expect(categories.exploreCategories(in: .scenes).map(\.title)
            == ["学习专注", "运动健身"])
        // The topped-up kind stays under its own capsule too.
        #expect(categories.exploreCategories(in: .more).map(\.title) == ["官方"])
    }

    @Test func featuredCapsAtThreeAndOverflowLandsInMore() {
        func kind(_ title: String, _ tier: ExploreTier) -> ExploreCategory {
            .init(title: title, sources: [], tier: tier)
        }
        let categories = [
            kind("推荐歌单", .recommended),
            kind("热门飙升", .popular),
            kind("新歌推荐", .popular),
            kind("排行榜精选", .popular),
            kind("华语", .styles),
        ]
        #expect(categories.exploreCategories(in: .featured).map(\.title)
            == ["推荐歌单", "热门飙升", "新歌推荐"])
        #expect(categories.exploreCategories(in: .more).map(\.title) == ["排行榜精选"])
        // Fewer kinds than three: featured shows what there is.
        #expect(Array(categories.prefix(2)).exploreCategories(in: .featured).count == 2)
        #expect([ExploreCategory]().exploreCategories(in: .featured).isEmpty)
    }

    @Test func platformsTakeTurnsAndLaterPagesKeepEarlierCards() async throws {
        let pages: [MusicProvider: [[PlaylistSummary]]] = [
            .netease: [[try playlist(1), try playlist(2)], [try playlist(2), try playlist(3)]],
            .qq: [[try playlist(-1)], [try playlist(-2)]],
            .kugou: [[try playlist(-11)]],
        ]
        let model = ExploreCategoryModel { source, cursor in
            let own = pages[source.provider]!
            var next = cursor
            next.offset += 1
            return .init(playlists: own[cursor.offset], next: next.offset < own.count ? next : nil)
        }
        await model.refresh(category)
        #expect(model.items.map(\.id) == [1, -1, -11, 2])
        #expect(model.items.map(\.provider) == [.netease, .qq, .kugou, .netease])
        #expect(model.hasMore)
        await model.loadMore()
        #expect(model.items.map(\.id) == [1, -1, -11, 2, -2, 3])
        #expect(!model.hasMore)
        #expect(model.errorMessage == nil)
    }

    @Test func aFailedPlatformWaitsForTheOthersAndCanBeRetried() async throws {
        struct Offline: Error {}
        var offline = true
        let lists: [MusicProvider: [PlaylistSummary]] = [.netease: [try playlist(1)], .qq: [try playlist(-1)], .kugou: []]
        let model = ExploreCategoryModel { source, cursor in
            if source.provider == .qq, offline { throw Offline() }
            let more = source.provider == .netease && cursor.offset == 0
            return .init(playlists: lists[source.provider]!, next: more ? .init(offset: 1) : nil)
        }
        await model.refresh(category)
        #expect(model.items.map(\.id) == [1])
        #expect(model.hasMore)
        #expect(model.errorMessage == nil)
        await model.loadMore()
        #expect(!model.hasMore)
        #expect(model.errorMessage != nil)
        offline = false
        await model.loadMore()
        #expect(model.items.map(\.id) == [1, -1])
        #expect(model.errorMessage == nil)
        // Leaving a platform removes its playlists at once.
        offline = true
        await model.refresh(.init(title: "测试", sources: [category.sources[1]]), force: true)
        #expect(model.items.isEmpty)
        #expect(model.errorMessage != nil)
    }
}
