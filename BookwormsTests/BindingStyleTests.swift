import XCTest

@testable import Bookworms

final class BindingStyleTests: XCTestCase {
    private func book(_ id: Int, genres: [String]?) -> CloudBook {
        CloudBook(
            id: id, title: "Fictional Book \(id)", author: "Author \(id)", coverURL: nil,
            detailCoverURL: nil, genres: genres)
    }

    /// Only literary fiction and classics get deckle edges, about one in five of them, and a book
    /// keeps its style.
    func testDeckleEdgesGoToAFifthOfLiteraryBooks() {
        let ids = 1...2_000
        for genres in [
            ["Fantasy", "Thriller"], [], nil, ["LitRPG (Literary Role-Playing Game)"],
            ["Literary Criticism"],
        ] as [[String]?] {
            XCTAssertTrue(
                ids.allSatisfy { BindingStyle(of: book($0, genres: genres)) == .rounded },
                "\(String(describing: genres))")
        }
        for genres in [["Literary Fiction"], ["Fiction", "Classics"], ["Fiction; Literary"]] {
            let deckled = ids.filter { BindingStyle(of: book($0, genres: genres)) == .deckle }
            XCTAssertEqual(Double(deckled.count) / Double(ids.count), 0.2, accuracy: 0.04)
        }
        let literary = book(42, genres: ["Literary Fiction"])
        XCTAssertEqual(BindingStyle(of: literary), BindingStyle(of: literary))
    }
}
