import Testing
@testable import LoupeCore

@Suite struct PhotoQueryTests {
    @Test func recentlyEditedSortsNewestEditFirstByDefault() {
        var q = PhotoQuery()
        q.sort = .rating
        q.ascending = false
        q.select(.favorites)
        #expect(q.scope == .favorites && q.sort == .rating && !q.ascending)  // the user's sort is kept

        q.select(.edited)
        #expect(q.sort == .edited && !q.ascending)
        q.ascending = true
        q.select(.edited)  // same kind of scope: the user's order stays
        #expect(q.sort == .edited && q.ascending)

        q.select(.all)  // edit time means nothing elsewhere: back to the sort from before
        #expect(q.scope == .all && q.sort == .rating && !q.ascending)
    }

    @Test func aSortPickedInRecentlyEditedIsKept() {
        var q = PhotoQuery()
        q.sort = .rating
        q.select(.edited)
        q.sort = .name
        q.select(.all)
        #expect(q.sort == .name && !q.ascending)

        q.select(.edited)  // and is what the next visit returns to
        q.select(.favorites)
        #expect(q.sort == .name && !q.ascending)
    }
}
