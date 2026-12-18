import Testing
@testable import TVCore

@Test func moveFromMoreToLastSlotOfNonFullBarSucceeds() {
    let result = TabBarReorder.reconcile(
        previousBar: ["home", "discover", "files"],
        previousMore: ["feed", "sites", "history"],
        proposedBar: ["home", "discover", "files", "feed"],
        proposedMore: ["sites", "history"],
        slots: 4
    )
    #expect(result.bar == ["home", "discover", "files", "feed"])
    #expect(result.more == ["sites", "history"])
}

@Test func moveFromBarToTopOfMoreSucceeds() {
    let result = TabBarReorder.reconcile(
        previousBar: ["home", "discover", "files"],
        previousMore: ["feed", "sites", "history"],
        proposedBar: ["home", "discover"],
        proposedMore: ["files", "feed", "sites", "history"],
        slots: 4
    )
    #expect(result.bar == ["home", "discover"])
    #expect(result.more == ["files", "feed", "sites", "history"])
}

@Test func moveFromMoreToLastSlotOfFullBarDisplacesOldLastTab() {
    let firstFromMore = TabBarReorder.reconcile(
        previousBar: ["home", "discover", "cloud", "search"],
        previousMore: ["files", "history", "feed"],
        proposedBar: ["home", "discover", "cloud", "search", "files"],
        proposedMore: ["history", "feed"],
        slots: 4
    )
    #expect(firstFromMore.bar == ["home", "discover", "cloud", "files"])
    #expect(firstFromMore.more == ["search", "history", "feed"])

    let laterFromMore = TabBarReorder.reconcile(
        previousBar: ["home", "discover", "cloud", "search"],
        previousMore: ["files", "history", "feed"],
        proposedBar: ["home", "discover", "cloud", "search", "feed"],
        proposedMore: ["files", "history"],
        slots: 4
    )
    #expect(laterFromMore.bar == ["home", "discover", "cloud", "feed"])
    #expect(laterFromMore.more == ["search", "files", "history"])
}

@Test func moveFromMoreToEarlierSlotOfFullBarDisplacesOldLastTab() {
    let result = TabBarReorder.reconcile(
        previousBar: ["home", "discover", "cloud", "search"],
        previousMore: ["files", "history"],
        proposedBar: ["home", "files", "discover", "cloud", "search"],
        proposedMore: ["history"],
        slots: 4
    )
    #expect(result.bar == ["home", "files", "discover", "cloud"])
    #expect(result.more == ["search", "history"])
}

@Test func moveCannotEmptyTheTabBar() {
    let result = TabBarReorder.reconcile(
        previousBar: ["home"],
        previousMore: ["discover", "files"],
        proposedBar: [],
        proposedMore: ["home", "discover", "files"],
        slots: 4
    )
    #expect(result.bar == ["home"])
    #expect(result.more == ["discover", "files"])
}

@Test func reorderWithinBarPreservesAllSlots() {
    let result = TabBarReorder.reconcile(
        previousBar: ["home", "discover", "cloud", "search"],
        previousMore: ["files", "history"],
        proposedBar: ["search", "home", "discover", "cloud"],
        proposedMore: ["files", "history"],
        slots: 4
    )
    #expect(result.bar == ["search", "home", "discover", "cloud"])
    #expect(result.more == ["files", "history"])
}

@Test func wideBarSlotLimitWorksWhenDroppingAtEnd() {
    let result = TabBarReorder.reconcile(
        previousBar: ["1", "2", "3", "4", "5", "6", "7"],
        previousMore: ["8", "9"],
        proposedBar: ["1", "2", "3", "4", "5", "6", "7", "8"],
        proposedMore: ["9"],
        slots: 7
    )
    #expect(result.bar == ["1", "2", "3", "4", "5", "6", "8"])
    #expect(result.more == ["7", "9"])
}
