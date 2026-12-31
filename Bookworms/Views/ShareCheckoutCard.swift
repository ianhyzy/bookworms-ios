import SwiftUI

/// Which of a time frame's books Checkout Card writes on its one card, and the spacing of the
/// card's rules.
///
/// The card fills the space inside the image's margins (`ShareInput.reachingInsets`). Its
/// heading takes `headingRules`, its column headings `columnHeadingRules`, and its footer one
/// rule; every other rule holds one book. Books that fit at `smallestRule` are all written, on
/// rules as far apart as they allow up to `largestRule`, in 2-pixel steps. A frame with more
/// books keeps the highest rated that fit at `largestRule`, so a card that leaves books out
/// has the largest handwriting, and the footer counts them (`footer`). Handwriting letters at
/// a fixed share of the rule (`CheckoutCard.handScale`), so `smallestRule` sets the smallest
/// handwriting.
struct CheckoutCardLayout: Equatable {
    static let largestRule: CGFloat = 72
    static let smallestRule: CGFloat = 58
    /// The heading's height, in rules.
    static let headingRules: CGFloat = 1.1
    /// The column headings' height, in rules.
    static let columnHeadingRules: CGFloat = 0.6
    /// The rules that the heading, the column headings, and the footer take.
    static let reservedRules = headingRules + columnHeadingRules + 1
    /// The room above the heading and below the footer, in pixels.
    static let verticalPadding: CGFloat = 20

    /// The rules' spacing, in pixels.
    let rule: CGFloat
    /// The lines the card rules for books; the lines past `books` stay blank.
    let rows: Int
    /// The books the card writes, in the order given.
    let books: [CloudBook]
    /// How many books the frame holds.
    let total: Int

    /// Chooses among `books`, in the order the card writes them, for a card `height` pixels
    /// tall. A card that can't hold them all keeps the highest rated, then the ones with the
    /// most Hardcover ratings, as a capped view shows its most popular books; unrated books
    /// come last.
    init(books: [CloudBook], height: CGFloat) {
        func lines(_ rule: CGFloat) -> Int {
            max(1, Int((height - 2 * Self.verticalPadding) / rule - Self.reservedRules))
        }
        total = books.count
        if books.count <= lines(Self.smallestRule) {
            rule =
                stride(from: Self.largestRule, through: Self.smallestRule, by: -2)
                .first { books.count <= lines($0) } ?? Self.smallestRule
            self.books = books
        } else {
            rule = Self.largestRule
            let kept = Set(
                books.sorted {
                    ($0.rating ?? -1, $0.ratingsCount ?? 0, $0.id)
                        > ($1.rating ?? -1, $1.ratingsCount ?? 0, $1.id)
                }
                .prefix(lines(rule)).map(\.id))
            self.books = books.filter { kept.contains($0.id) }
        }
        rows = lines(rule)
    }

    /// Chooses among `input`'s books for a card that fills the space inside its margins.
    init(_ input: ShareInput) {
        let insets = input.reachingInsets
        self.init(
            books: input.books, height: input.aspect.size.height - insets.top - insets.bottom)
    }

    /// The footer of a card that leaves books out, such as "17 top rated of 40 books", or
    /// "17 of 40 books" when a kept book has no rating.
    var footer: String? {
        guard books.count < total else { return nil }
        let rated = books.allSatisfy { ($0.rating ?? 0) > 0 }
        return "\(books.count) \(rated ? "top rated " : "")of \(total) books"
    }
}

/// The checkout card from a library book's pocket, filled in with a time frame's books: aged
/// card stock lying on the desk, with a heading filled in as a form is, such as "Avery Quill's
/// reading record — 2025" with the name and the frame written by hand, and ruled columns, each
/// book's finish date stamped in violet ink and its title written by hand, oldest first. It
/// uses the stock, inks, stamp, and red heading rule of the date-due card in a book's details
/// (`Stationery`).
///
/// A frame with more books than the card holds shows its highest rated, and the footer counts
/// them, such as "17 top rated of 40 books" (`CheckoutCardLayout`). With
/// `ShareInput.showsRatings`, a third column stamps each book's rating in stars. A year's or a
/// month's card stamps the month and day alone, since its heading names the year. Each entry
/// varies a little, by its book, in where it starts, its slant, its baseline, and its ink, as
/// handwriting and stamping do. A title takes its longest form that fits its line at a size
/// down to `smallestHand` (`ShareFittingText`), so every title stays on its own rule.
struct CheckoutCard: View {
    /// The Google Fonts family that the handwriting uses: Caveat, a casual hand under the SIL
    /// Open Font License, which `GoogleFonts` checks before it downloads a family.
    static let handFamily = "Caveat"
    static let handWeight = 500
    /// The handwriting's size as a share of the rule.
    static let handScale: CGFloat = 0.82
    /// The smallest handwriting, in pixels, to which a long title shrinks before it drops its
    /// subtitle: 85 percent of the handwriting at `CheckoutCardLayout.smallestRule`.
    static let smallestHand = CheckoutCardLayout.smallestRule * handScale * 0.85
    /// Noteworthy, which iOS and macOS install, for when Caveat can't download. A book's catalog
    /// cards use it too (`PaperType`).
    nonisolated static let fallbackHand = SpineFonts.installedFace(named: "Noteworthy-Light")

    let input: ShareInput

    /// The handwriting at `size`: `face`, else Noteworthy, else the system serif in italics.
    static func hand(_ face: FontFace?, size: CGFloat) -> Font {
        (face ?? fallbackHand)?.font(size: size) ?? .system(size: size, design: .serif).italic()
    }

    var body: some View {
        ZStack {
            ShareBlotter()
            card(CheckoutCardLayout(input)).padding(input.reachingInsets)
        }
    }

    private func card(_ layout: CheckoutCardLayout) -> some View {
        let rule = layout.rule
        let books = layout.books
        // A year's or a month's heading names the year, so its stamps leave it out.
        let stampsYear = input.frame.year == nil
        let dateColumn = rule * (stampsYear ? 3.3 : 2.1)
        // Five stamped stars and their gutter, or no column without ratings to show.
        let ratingColumn =
            input.showsRatings && books.contains { ($0.rating ?? 0) > 0 } ? rule * 2.5 : 0
        return VStack(spacing: 0) {
            heading(rule: rule)
            VStack(spacing: 0) {
                columnHeadings(rule: rule, dateColumn: dateColumn, ratingColumn: ratingColumn)
                ForEach(0..<layout.rows, id: \.self) { row in
                    entry(
                        row < books.count ? books[row] : nil, rule: rule, dateColumn: dateColumn,
                        ratingColumn: ratingColumn, stampsYear: stampsYear)
                }
            }
            // The column's printed red rule, from the column headings to the last line.
            .overlay(alignment: .leading) {
                Rectangle().fill(Stationery.red).frame(width: 2)
                    .padding(.leading, Self.side + dateColumn)
            }
            .overlay(alignment: .trailing) {
                if ratingColumn > 0 {
                    Rectangle().fill(Stationery.red).frame(width: 2)
                        .padding(.trailing, Self.side + ratingColumn)
                }
            }
            Spacer(minLength: 0)
            Text(layout.footer ?? "")
                .font(.system(size: rule * 0.36, weight: .medium))
                .foregroundStyle(Stationery.labelInk)
                .frame(maxWidth: .infinity, minHeight: rule, alignment: .trailing)
                .padding(.horizontal, Self.side)
        }
        .padding(.vertical, CheckoutCardLayout.verticalPadding)
        .environment(\.bookTextGround, Stationery.stockValue)
        // Only the card casts the shadow, not each line of ink on it.
        .background { stock.shadow(color: .black.opacity(0.5), radius: 26, y: 16) }
    }

    /// The space between the card's edges and its text, in pixels.
    private static let side: CGFloat = 32

    /// Card stock that has yellowed toward its edges, with the dither that the app's paper props
    /// use (`CardStockSheet`).
    private var stock: some View {
        let shape = RoundedRectangle(cornerRadius: 14)
        return ZStack {
            Stationery.stock
            Image(.paperDither).resizable(resizingMode: .tile).opacity(0.06)
            EllipticalGradient(
                colors: [.clear, Color(red: 0.62, green: 0.45, blue: 0.22).opacity(0.26)],
                startRadiusFraction: 0.3, endRadiusFraction: 0.75)
        }
        .clipShape(shape)
        .overlay { shape.strokeBorder(.black.opacity(0.12), lineWidth: 1.5) }
    }

    /// The heading, one line of a form over the red rule: the reader's Hardcover name written
    /// before the printed "'s reading record —", then the time frame written after it. Without
    /// `ShareInput.owner`, it prints "Reading record —". A long name shrinks a little, then
    /// gives way to its first word, then ends with an ellipsis, so the frame always shows.
    private func heading(rule: CGFloat) -> some View {
        let size = rule * 0.88
        let printed = Font.system(size: rule * 0.42, weight: .medium)
        // One pen in one sitting, so the name and the frame share an ink; each sits a little
        // off level, as an entry does.
        let unit = { ShareStyle.unit(0, input.owner?.id ?? 0, $0) }
        let ink = Stationery.penInk.opacity(0.92 + 0.08 * unit(1))
        return HStack(alignment: .lastTextBaseline, spacing: 0) {
            if let owner = input.owner {
                let forms = [owner.displayName, owner.shortName]
                ShareFittingText(
                    forms: forms[0] == forms[1] ? [forms[0]] : forms, size: size, minimumScale: 0.8
                ) {
                    Self.hand(input.handwriting, size: $0)
                }
                .foregroundStyle(ink)
                .rotationEffect(.degrees((unit(2) - 0.5) * 2), anchor: .leading)
                .offset(y: (unit(3) - 0.5) * rule * 0.08)
                Text("’s reading record —").font(printed).fixedSize()
                    .padding(.leading, rule * 0.08)
            } else {
                Text("Reading record —").font(printed).fixedSize()
            }
            Text(input.period)
                .font(Self.hand(input.handwriting, size: size))
                .foregroundStyle(ink)
                .fixedSize()
                .rotationEffect(.degrees(-1.5 + (unit(4) - 0.5) * 1.6), anchor: .leading)
                .offset(y: (unit(5) - 0.5) * rule * 0.08)
                .padding(.leading, rule * (0.18 + 0.12 * unit(6)))
            Spacer(minLength: 0)
        }
        .foregroundStyle(Stationery.labelInk)
        .padding(.horizontal, Self.side)
        // Writing sits on the line, as the entries' does.
        .padding(.bottom, rule * 0.16)
        .frame(height: rule * CheckoutCardLayout.headingRules, alignment: .bottom)
        .overlay(alignment: .bottom) { Rectangle().fill(Stationery.red).frame(height: 3) }
    }

    private func columnHeadings(rule: CGFloat, dateColumn: CGFloat, ratingColumn: CGFloat)
        -> some View
    {
        HStack(alignment: .lastTextBaseline, spacing: 0) {
            Text("Finished").frame(width: dateColumn, alignment: .leading)
            Text("Title").padding(.leading, rule * 0.3)
            Spacer(minLength: 0)
            if ratingColumn > 0 {
                Text("Rating").padding(.leading, rule * 0.3)
                    .frame(width: ratingColumn, alignment: .leading)
            }
        }
        .font(.system(size: rule * 0.36, weight: .semibold).smallCaps())
        .tracking(1)
        .foregroundStyle(Stationery.labelInk)
        .padding(.horizontal, Self.side)
        .padding(.bottom, rule * 0.18)
        .frame(height: rule * CheckoutCardLayout.columnHeadingRules, alignment: .bottom)
        .overlay(alignment: .bottom) {
            Rectangle().fill(Stationery.inkValue.color.opacity(0.4)).frame(height: 3)
        }
    }

    /// The type size of the app's stamp buttons, at which `StampInk`'s patches and bleed are in
    /// proportion to a stamp's type.
    private static let stampSize: CGFloat = 15

    /// Prints `mark`, which draws at a type size, at `size` in a stamp's uneven violet ink
    /// (`StampInk`), placed by `book` and `salt`. The canvas draws the mark at `stampSize` and
    /// is scaled up, so the ink takes and bleeds as it does on the app's stamp buttons.
    private func stamped<Mark: View>(
        _ book: CloudBook, salt: UInt64, size: CGFloat, @ViewBuilder mark: (CGFloat) -> Mark
    ) -> some View {
        // The mark in clear ink lays out the stamp, here and inside the scaled canvas.
        mark(size).foregroundStyle(.clear)
            .overlay {
                mark(Self.stampSize).foregroundStyle(.clear)
                    .background {
                        StampInk(
                            book: book.id, salt: salt, ink: Stationery.stampInk,
                            type: mark(Self.stampSize).foregroundStyle(Stationery.stampInk))
                    }
                    .fixedSize()
                    .scaleEffect(size / Self.stampSize)
            }
    }

    /// One ruled line: the book's stamped finish date, its handwritten title, and in a rating
    /// column `ratingColumn` wide its stamped stars, or a blank line without a book.
    private func entry(
        _ book: CloudBook?, rule: CGFloat, dateColumn: CGFloat, ratingColumn: CGFloat,
        stampsYear: Bool
    ) -> some View {
        HStack(alignment: .lastTextBaseline, spacing: 0) {
            if let book {
                let unit = { ShareStyle.unit(0, book.id, $0) }
                let date =
                    book.finishedDate?
                    .formatted(stampsYear ? Stationery.stampFormat : Stationery.dayStampFormat)
                    .uppercased() ?? ""
                stamped(book, salt: 1, size: rule * 0.36) {
                    Text(date).font(.system(size: $0, weight: .semibold, design: .monospaced))
                        .fixedSize()
                }
                // An inked stamp sits a degree or two off level.
                .rotationEffect(.degrees((unit(2) - 0.5) * 3.5))
                .offset(x: (unit(3) - 0.5) * rule * 0.12)
                .frame(width: dateColumn, alignment: .leading)
                // A different pen now and then, as the entries were written on different days.
                ShareFittingText(
                    forms: ShareStyle.titles(book), size: rule * Self.handScale,
                    minimumScale: Self.smallestHand / (rule * Self.handScale), book: book
                ) {
                    Self.hand(input.handwriting, size: $0)
                }
                .foregroundStyle(
                    (unit(4) < 0.25 ? Stationery.ink : Stationery.penInk)
                        .opacity(0.92 + 0.08 * unit(5))
                )
                .rotationEffect(.degrees((unit(6) - 0.5) * 1.6), anchor: .leading)
                .offset(y: (unit(7) - 0.5) * rule * 0.08)
                .padding(.leading, rule * (0.3 + 0.25 * unit(8)))
                .frame(maxWidth: .infinity, alignment: .leading)
                // Keeps the writing off the rating column's rule.
                .padding(.trailing, ratingColumn > 0 ? rule * 0.25 : 0)
                if ratingColumn > 0 {
                    // The rating's filled and half stars; an unrated book's line stays blank.
                    stamped(book, salt: 2, size: rule * 0.34) { size in
                        HStack(spacing: size * 0.06) {
                            ForEach(0..<5, id: \.self) { index in
                                let symbol = ShareStars.symbol(
                                    rating: book.rating ?? 0, index: index)
                                if symbol != "star" { Image(systemName: symbol) }
                            }
                        }
                        .font(.system(size: size, weight: .semibold))
                    }
                    .rotationEffect(.degrees((unit(10) - 0.5) * 3))
                    .offset(x: (unit(11) - 0.5) * rule * 0.1)
                    .padding(.leading, rule * 0.3)
                    .frame(width: ratingColumn, alignment: .leading)
                }
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, Self.side)
        // Writing sits on the line, so descenders cross it.
        .padding(.bottom, rule * 0.16)
        .frame(height: rule, alignment: .bottom)
        .overlay(alignment: .bottom) { Rectangle().fill(Stationery.rule).frame(height: 2) }
    }
}
