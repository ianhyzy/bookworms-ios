import SwiftUI

#if canImport(UIKit)
    import UIKit
#else
    import AppKit
#endif

/// The books the reader dropped in the time frame, drawn in black and white.
///
/// Up to `coverLimit` books show as a grid of covers, and more as stacks of lettered spines,
/// so every title reads. A dim wire mesh wastebasket stands behind them. The card draws the
/// newest `maximumBooks`, and its count names every book.
struct DroppedCard: View {
    let input: ShareInput

    /// The most books that show their covers. More show their spines.
    static let coverLimit = 6
    /// The most books the card draws. Up to about this many books of typical thickness, two
    /// flat stacks fill the card's width before its height in every aspect, so spines keep the
    /// largest lettering their length allows; each book past it would thin every spine.
    static let maximumBooks = 26

    /// The newest `maximumBooks` of the dropped books, which the card draws.
    var shown: [CloudBook] { Array(input.books.prefix(Self.maximumBooks)) }

    var body: some View {
        let theme = ShareTheme.neutral
        ZStack {
            LinearGradient(
                colors: [theme.backdropLight.color, theme.backdropDark.color],
                startPoint: .top, endPoint: .bottom)
            VStack(spacing: input.aspect == .story ? 56 : 36) {
                VStack(spacing: 10) {
                    ShareStyle.title(heading, aspect: input.aspect)
                    Text(count)
                        .font(ShareStyle.serif(40))
                        .opacity(0.7)
                }
                .foregroundStyle(ShareStyle.cream.color)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                GeometryReader { proxy in
                    content(in: proxy.size)
                }
            }
            .padding(input.reachingInsets)
        }
    }

    /// "Dropped in 2025", "Dropped in August 2025", or "Books I dropped".
    private var heading: String {
        input.frame == .lifetime ? "Books I dropped" : "Dropped in \(input.frame.title)"
    }

    var count: String {
        input.books.count == 1
            ? "1 book I didn't finish" : "\(input.books.count) books I didn't finish"
    }

    private var showsCovers: Bool { input.books.count <= Self.coverLimit }

    /// The covers or the stacks, in front of a dim wastebasket about their size, which frames
    /// them and hides none.
    @ViewBuilder
    private func content(in size: CGSize) -> some View {
        if showsCovers {
            let layout = coverLayout(in: size)
            overBin(layout.extent, in: size) { coverGrid(layout) }
        } else {
            let layout = stackLayout(in: size)
            overBin(layout.extent, in: size) { spineStacks(layout) }
        }
    }

    /// `books`, which take up `extent`, in the middle of `size`, in front of the bin.
    private func overBin(_ extent: CGSize, in size: CGSize, @ViewBuilder books: () -> some View)
        -> some View
    {
        // The books sit in the middle of the space. The bin is wider than they are, into the
        // side margins if it must be, and about as tall. The front of its base reaches just
        // below them, and the back of its rim stays inside the space.
        let reach: CGFloat = 40
        let floor = (size.height + extent.height) / 2
        let radius = min(size.width / 2 + reach, max(extent.width * 0.64, extent.height * 0.37))
        let bottom =
            min(floor + extent.height * 0.02, size.height)
            - radius * Wastebasket.tilt * Wastebasket.taper
        let depth = min(extent.height, bottom - radius * Wastebasket.tilt - 12)
        let bin = Wastebasket(
            center: size.width / 2 + reach, bottom: bottom, radius: radius, depth: depth)
        return ZStack {
            Canvas { context, _ in bin.draw(in: &context) }
                .opacity(0.32)
                .padding(.horizontal, -reach)
            books()
        }
        .frame(width: size.width, height: size.height)
    }

    // MARK: - Covers

    private struct CoverLayout {
        let columns: Int
        let rows: Int
        /// Each cover's height.
        let height: CGFloat
        /// The grid's size.
        let extent: CGSize
    }

    private static let coverGap: CGFloat = 44

    /// Up to three columns of covers, as large as the rows allow.
    private func coverLayout(in size: CGSize) -> CoverLayout {
        let books = shown
        // At least one column, so that an empty list makes no rows.
        let columns = max(1, books.count <= 2 ? books.count : books.count <= 4 ? 2 : 3)
        let rows = (books.count + columns - 1) / columns
        let gaps = (
            across: Self.coverGap * CGFloat(columns - 1), down: Self.coverGap * CGFloat(rows - 1)
        )
        let widest =
            books.map { ShareCover.aspect(of: input.covers[$0.id], style: input.coverStyle) }.max()
            ?? 2 / 3
        let height = min(
            (size.height - gaps.down) / CGFloat(max(1, rows)),
            (size.width - gaps.across) / CGFloat(columns) / widest)
        return CoverLayout(
            columns: columns, rows: rows, height: height,
            extent: CGSize(
                width: height * widest * CGFloat(columns) + gaps.across,
                height: height * CGFloat(rows) + gaps.down))
    }

    private func coverGrid(_ layout: CoverLayout) -> some View {
        let books = shown
        return VStack(spacing: Self.coverGap) {
            ForEach(0..<layout.rows, id: \.self) { row in
                HStack(spacing: Self.coverGap) {
                    ForEach(
                        books[(row * layout.columns)..<min(books.count, (row + 1) * layout.columns)]
                    ) { book in
                        ShareCover(
                            book: book, look: input.look(for: book), cover: input.covers[book.id],
                            style: input.coverStyle, height: layout.height
                        )
                        .grayscale(1)
                        .shadow(color: .black.opacity(0.45), radius: 20, y: 14)
                    }
                }
            }
        }
    }

    // MARK: - Spines

    /// The book's size in the 3D views' proportions (`BookShape`): spine to fore edge, tail to
    /// head, and back to front cover.
    private func shape(_ book: CloudBook) -> SIMD3<Float> {
        BookShape(of: book, coverAspect: Book3DView.aspect(of: input.covers[book.id])).size
    }

    private struct StackLayout {
        /// Each stack's books, as indices into `shown`, top down.
        let stacks: [[Int]]
        let shapes: [SIMD3<Float>]
        /// Pixels per unit of `shape`.
        let scale: CGFloat
        /// The stacks' size.
        let extent: CGSize
    }

    /// The books lying flat in up to four stacks, newest on top, in their real proportions:
    /// as many stacks as give the longest spines.
    private func stackLayout(in size: CGSize) -> StackLayout {
        let shapes = shown.map(shape)
        let longest = CGFloat(shapes.map(\.y).max() ?? 1)
        let gap = Self.stackGap
        return (1...4)
            .map { columns in
                let stacks = Self.split(Array(shapes.indices), into: columns)
                let tallest = stacks.map { $0.reduce(0) { $0 + CGFloat(shapes[$1].z) } }.max() ?? 1
                let width = (size.width - gap * CGFloat(columns - 1)) / CGFloat(columns)
                let scale = min(width * 0.95 / longest, size.height / tallest)
                return StackLayout(
                    stacks: stacks, shapes: shapes, scale: scale,
                    extent: CGSize(
                        width: longest * scale * CGFloat(stacks.count)
                            + gap * CGFloat(stacks.count - 1),
                        height: tallest * scale))
            }
            .max { $0.scale < $1.scale }!
    }

    private static let stackGap: CGFloat = 48

    private func spineStacks(_ layout: StackLayout) -> some View {
        let books = shown
        return HStack(alignment: .bottom, spacing: Self.stackGap) {
            ForEach(layout.stacks, id: \.self) { stack in
                VStack(spacing: 0) {
                    ForEach(stack, id: \.self) { index in
                        let book = books[index]
                        let length = CGFloat(layout.shapes[index].y) * layout.scale
                        SpineView(book: book, look: input.look(for: book))
                            .frame(
                                width: length,
                                height: CGFloat(layout.shapes[index].z) * layout.scale
                            )
                            .grayscale(1)
                            .flatStackTwist(of: book, seed: input.seed)
                            .offset(
                                x: (ShareStyle.unit(input.seed, book.id, 8) - 0.5) * length * 0.08)
                    }
                }
                .shadow(color: .black.opacity(0.4), radius: 16, y: 10)
            }
        }
    }

    /// Splits `items` into `count` runs of nearly equal length, in order.
    private static func split(_ items: [Int], into count: Int) -> [[Int]] {
        let size = (items.count + count - 1) / count
        return stride(from: 0, to: items.count, by: max(1, size))
            .map {
                Array(items[$0..<min(items.count, $0 + size)])
            }
    }

}

/// A round, tapered wastebasket of open wire mesh, seen from a little above.
struct Wastebasket {
    /// The basket's middle, in the card's x coordinates.
    let center: CGFloat
    /// The y of the front of its base.
    let bottom: CGFloat
    /// The rim's radius.
    let radius: CGFloat
    /// The height from base to rim.
    let depth: CGFloat

    /// How flat the rim and base ellipses look: the camera's view down onto them.
    static let tilt: CGFloat = 0.2
    /// The base's radius as a share of the rim's.
    static let taper: CGFloat = 0.8
    private var tilt: CGFloat { Self.tilt }

    private var top: CGFloat { bottom - depth }
    private var bottomRadius: CGFloat { radius * Self.taper }

    /// A point on the wall at `angle` around (0 at the front) and `level` down from the rim
    /// (0...1).
    private func point(_ angle: CGFloat, _ level: CGFloat) -> CGPoint {
        let r = radius + (bottomRadius - radius) * level
        return CGPoint(
            x: center + r * sin(angle), y: top + depth * level + r * tilt * cos(angle))
    }

    private func ellipse(level: CGFloat) -> Path {
        let r = radius + (bottomRadius - radius) * level
        let y = top + depth * level
        return Path(
            ellipseIn: CGRect(x: center - r, y: y - r * tilt, width: r * 2, height: r * tilt * 2))
    }

    /// The wall's wires: two sets of diagonals that cross in open diamonds, and a ring halfway
    /// down.
    private var wires: Path {
        var path = Path()
        func trace(_ point: (CGFloat) -> (angle: CGFloat, level: CGFloat)) {
            path.addLines(
                (0...32)
                    .map {
                        let (angle, level) = point(CGFloat($0) / 32)
                        return self.point(angle, level)
                    })
        }
        let count = 18
        let cell = 2 * CGFloat.pi / CGFloat(count)
        for index in 0..<count {
            for turn: CGFloat in [-1, 1] {
                let start = cell * CGFloat(index)
                trace { (start + turn * $0 * cell * 2.2, $0) }
            }
        }
        trace { (2 * .pi * $0, 0.5) }
        return path
    }

    /// The brushed metal of the wires, rim, and base, brightest a little left of the middle,
    /// where the light falls.
    private var metal: GraphicsContext.Shading {
        .linearGradient(
            Gradient(stops: [
                .init(color: Color(white: 0.30), location: 0),
                .init(color: Color(white: 0.62), location: 0.22),
                .init(color: Color(white: 0.82), location: 0.38),
                .init(color: Color(white: 0.58), location: 0.62),
                .init(color: Color(white: 0.34), location: 0.88),
                .init(color: Color(white: 0.24), location: 1),
            ]),
            startPoint: CGPoint(x: center - radius, y: 0),
            endPoint: CGPoint(x: center + radius, y: 0))
    }

    /// Draws the floor shadow, the base plate, the wires, the rim, and the base's edge.
    func draw(in context: inout GraphicsContext) {
        context.drawLayer { layer in
            layer.addFilter(.blur(radius: radius * 0.08))
            let shadow = CGRect(
                x: center - bottomRadius * 1.25, y: bottom - bottomRadius * tilt * 0.6,
                width: bottomRadius * 2.5, height: bottomRadius * tilt * 2.4)
            layer.fill(Path(ellipseIn: shadow), with: .color(.black.opacity(0.45)))
        }
        let metal = metal
        context.fill(ellipse(level: 1), with: .color(Color(white: 0.22)))
        context.stroke(
            wires, with: metal,
            style: StrokeStyle(lineWidth: radius * 0.016, lineCap: .round, lineJoin: .round))
        context.stroke(ellipse(level: 1), with: metal, lineWidth: radius * 0.05)
        context.stroke(ellipse(level: 0), with: metal, lineWidth: radius * 0.045)
        context.stroke(
            ellipse(level: 0), with: .color(.white.opacity(0.35)), lineWidth: radius * 0.012)
    }
}
