import XCTest

@testable import Bookworms

/// Checks which books Checkout Card writes on its one card, and that the card draws.
final class CheckoutCardTests: XCTestCase {
    /// `count` fictional books finished in 2025, in finish order. Every third book is unrated;
    /// the others' ratings cycle through 1 to 5, and later books have more Hardcover ratings.
    private static func books(_ count: Int) -> [CloudBook] {
        (0..<count)
            .map { index in
                var book = CloudBook(
                    id: index + 1,
                    title: index == 2
                        ? "An Unusually Long Fictional Title That Keeps Going: With a Subtitle"
                        : "Fictional Book \(index + 1)",
                    author: "Author \(index + 1)", coverURL: nil, detailCoverURL: nil,
                    finished: String(format: "2025-%02d-%02d", index / 28 % 12 + 1, index % 28 + 1))
                book.rating = index % 3 == 2 ? nil : Double(index % 5 + 1)
                book.ratingsCount = index
                return book
            }
    }

    private func layout(_ count: Int, _ aspect: ShareAspect, username: String? = nil)
        -> CheckoutCardLayout
    {
        CheckoutCardLayout(
            ShareInput(
                template: .checkoutCard, aspect: aspect, books: Self.books(count),
                username: username))
    }

    /// A card fills the height inside the margins, 1520 pixels on a Story with its reach, 1174
    /// on Portrait, and 928 on Square, less 40 pixels of padding and the 2.7 rules of its
    /// heading, column headings, and footer.
    func testRowsFollowTheSize() {
        XCTAssertEqual(layout(5, .story), CheckoutCardLayout(books: Self.books(5), height: 1520))
        for (aspect, rows) in [(ShareAspect.story, 17), (.portrait, 13), (.square, 9)] {
            let layout = layout(5, aspect)
            XCTAssertEqual(layout.rule, CheckoutCardLayout.largestRule, "\(aspect)")
            XCTAssertEqual(layout.rows, rows, "\(aspect)")
            XCTAssertEqual(layout.books, Self.books(5), "\(aspect)")
            XCTAssertNil(layout.footer, "\(aspect)")
        }
    }

    /// The profile link takes 80 of a Story's 100 pixels of reach, and a line with them. At
    /// the most books a size holds, the card writes them all on its closest rules; with one
    /// more, it keeps as many as fit on its widest.
    func testMostBooksEachSizeHolds() {
        XCTAssertEqual(layout(5, .story, username: "fictional").rows, 16)
        for (aspect, username, most, kept) in [
            (ShareAspect.story, String?.none, 22, 17), (.story, "fictional", 21, 16),
            (.portrait, nil, 16, 13), (.square, nil, 12, 9),
        ] {
            let label = "\(aspect) \(username ?? "")"
            let full = layout(most, aspect, username: username)
            XCTAssertEqual(full.rule, CheckoutCardLayout.smallestRule, label)
            XCTAssertEqual(full.books.count, most, label)
            XCTAssertNil(full.footer, label)
            let over = layout(most + 1, aspect, username: username)
            XCTAssertEqual(over.rule, CheckoutCardLayout.largestRule, label)
            XCTAssertEqual(over.books.count, kept, label)
            XCTAssertNotNil(over.footer, label)
        }
    }

    /// A few more books than the card holds at the widest spacing close the rules up, down to
    /// the closest, and the card still writes them all.
    func testCloserRulesKeepEveryBook() {
        let some = layout(18, .story)
        XCTAssertEqual(some.rule, 70)
        XCTAssertEqual(some.rows, 18)
        XCTAssertEqual(some.books.count, 18)
        let most = layout(22, .story)
        XCTAssertEqual(most.rule, CheckoutCardLayout.smallestRule)
        XCTAssertEqual(most.books.count, 22)
        XCTAssertNil(most.footer)
    }

    /// A frame with more books than fit at the closest rules keeps the highest rated that fit
    /// at the widest, the ones with the most Hardcover ratings among equals and unrated books
    /// last, in the order given, and its footer counts them.
    func testLongFramesKeepTheTopRated() {
        let books = Self.books(40)
        let layout = layout(40, .story)
        XCTAssertEqual(layout.rule, CheckoutCardLayout.largestRule)
        XCTAssertEqual(layout.rows, 17)
        XCTAssertEqual(layout.total, 40)
        XCTAssertEqual(layout.footer, "17 top rated of 40 books")
        // Among the 40, sixteen books have 3 stars or more, all kept; of the six with 2 stars,
        // the last, with the most Hardcover ratings, takes the line left.
        let kept = books.filter { ($0.rating ?? 0) >= 3 || $0.id == 37 }
        XCTAssertEqual(kept.count, 17)
        XCTAssertEqual(layout.books.map(\.id), kept.map(\.id))
        XCTAssertEqual(layout.books.map(\.id), layout.books.map(\.id).sorted(), "finish order")
        for aspect in ShareAspect.allCases {
            let layout = self.layout(267, aspect)
            XCTAssertEqual(layout.books.count, layout.rows, "\(aspect)")
            XCTAssertTrue(layout.books.allSatisfy { $0.rating == 5 }, "\(aspect)")
        }
    }

    func testNoBooksLeaveABlankCard() {
        XCTAssertEqual(layout(0, .story).books, [])
        XCTAssertNil(layout(0, .story).footer)
    }

    /// A card that keeps an unrated book, for want of rated ones, doesn't call its books top
    /// rated.
    func testFooterCallsOnlyRatedBooksTopRated() {
        var books = Self.books(40)
        for index in books.indices where index >= 5 { books[index].rating = nil }
        let layout = CheckoutCardLayout(books: books, height: 1520)
        XCTAssertEqual(layout.footer, "17 of 40 books")
        XCTAssertTrue(layout.books.contains { $0.rating == nil })
    }

    /// A year's card stamps the month and day, since its heading names the year; a frame that
    /// can span years stamps the year too, even when its books share one.
    @MainActor
    func testOnlyAYearsCardLeavesTheYearOffItsStamps() throws {
        func input(_ frame: TimeFrame) -> ShareInput {
            ShareInput(template: .checkoutCard, aspect: .square, books: Self.books(3), frame: frame)
        }
        // The fixture's books were all finished in 2025, so both headings read "2025".
        XCTAssertEqual(input(.lifetime).period, input(.year(2025)).period)
        XCTAssertNotEqual(
            try XCTUnwrap(input(.year(2025)).render()?.cgImage?.dataProvider?.data as Data?),
            try XCTUnwrap(input(.lifetime).render()?.cgImage?.dataProvider?.data as Data?))
    }

    /// The heading writes the reader's name rather than their username, so another username
    /// with the same name draws the same card. Without a name, without a profile, and with a name
    /// too long for the line, it draws a heading of its own.
    @MainActor
    func testHeadingWritesTheReadersName() throws {
        func render(_ owner: ReaderProfile?) throws -> Data {
            var input = ShareInput(
                template: .checkoutCard, aspect: .portrait, books: Self.books(3),
                frame: .year(2025))
            input.owner = owner
            return try XCTUnwrap(input.render()?.cgImage?.dataProvider?.data as Data?)
        }
        let unnamed = try render(nil)
        let named = try render(ReaderProfile(id: 7, username: "averyreads", name: "Avery Quill"))
        let username = try render(ReaderProfile(id: 7, username: "averyreads"))
        let long = try render(
            ReaderProfile(
                id: 7, username: "averyreads",
                name: "Avery Bartholomew Quillingsworth-Montgomery the Third"))
        XCTAssertEqual(Set([unnamed, named, username, long]).count, 4)
        let renamed = try render(
            ReaderProfile(id: 7, username: "otherreader", name: "Avery Quill"))
        XCTAssertEqual(renamed, named, "The heading writes the name, not the username")
    }

    /// The card draws at the image's size, and draws another image with the rating column
    /// hidden, for a frame that fits and for one that doesn't.
    @MainActor
    func testCardRendersWithAndWithoutRatings() throws {
        for (count, aspect) in [(5, ShareAspect.story), (40, .portrait), (40, .square)] {
            func render(showsRatings: Bool) throws -> Data {
                let input = ShareInput(
                    template: .checkoutCard, aspect: aspect, books: Self.books(count),
                    frame: .year(2025), showsRatings: showsRatings)
                let image = try XCTUnwrap(input.render()?.cgImage, "\(aspect)")
                XCTAssertEqual(image.width, Int(aspect.size.width), "\(aspect)")
                XCTAssertEqual(image.height, Int(aspect.size.height), "\(aspect)")
                return try XCTUnwrap(image.dataProvider?.data as Data?)
            }
            XCTAssertNotEqual(
                try render(showsRatings: true), try render(showsRatings: false), "\(aspect)")
        }
    }
}
