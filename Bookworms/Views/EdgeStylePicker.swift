import SwiftUI

/// The edge-style picker that the **Edge style** row of a book's **Spine design** card opens.
///
/// It lists **Automatic**, the style the book's spine paints by default
/// (`SpineEdgeStyle.automatic(bookID:title:)`, after `SpineEdgePaint.resolved`), then every
/// offered style (`SpineEdgeStyle.offered`), each row showing the book's spine painted in it. A
/// check marks the reader's pick, and a pick saves at once (`AppModel.setEdgeStyle(_:for:)`)
/// and leaves the picker open, as the font picker does. A series' volumes share their automatic
/// style, so for a book that shares its series' design, Automatic reads "Matches series", and
/// the styles' footer says a pick applies to this book only, in the words of the card's
/// **Changes apply to** choice.
struct EdgeStylePicker: View {
    /// The book as its details showed it. The picker shows the library's current copy, so a saved
    /// pick appears at once.
    let opened: CloudBook

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    /// The pick being saved, until its save ends: `.some(nil)` for Automatic.
    @State private var saving: SpineEdgeStyle??
    /// Why the last pick wasn't saved, until the reader dismisses the alert.
    @State private var saveError: String?
    @State private var rowWidth: CGFloat = 0

    init(book: CloudBook) { opened = book }

    private var book: CloudBook { model.book(id: opened.id) ?? opened }

    var body: some View {
        let book = book
        let look = model.look(for: book)
        // The style Automatic paints, which falls back to Soft where the drawn one can't paint.
        let automatic =
            look.surface.flatMap {
                SpineEdgePaint(
                    surface: $0, source: look.edgeSource, choice: nil,
                    cloth: look.background.hex, ink: look.foreground.hex, titleEnd: 0)?
                    .style
            }
            ?? SpineEdgeStyle.automatic(
                bookID: look.edgeSource.bookID, title: look.edgeSource.title)
        let inSeries = model.sharesSeriesDesign(book)
        NavigationStack {
            List {
                Section {
                    row(
                        nil, name: "Automatic",
                        detail: inSeries ? "Matches series: \(automatic.name)" : automatic.name,
                        look: look, paints: automatic)
                }
                Section {
                    ForEach(SpineEdgeStyle.offered, id: \.self) { style in
                        row(style, name: style.name, detail: nil, look: look, paints: style)
                    }
                } footer: {
                    if inSeries {
                        Text("Applies to this book only.")
                    }
                }
            }
            .navigationTitle("Edge style")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onGeometryChange(for: CGFloat.self) {
            $0.size.width
        } action: {
            rowWidth = $0
        }
        .alert(
            "The edge style was not changed",
            isPresented: Binding {
                saveError != nil
            } set: {
                if !$0 { saveError = nil }
            }
        ) {
        } message: {
            Text(saveError ?? "")
        }
    }

    /// The row for `choice`, `nil` for Automatic: the book's spine painted in `style`, `name`
    /// below it with `detail` beside it, and a check when it's the reader's pick.
    private func row(
        _ choice: SpineEdgeStyle?, name: String, detail: String?, look: SpineLook,
        paints style: SpineEdgeStyle
    ) -> some View {
        let isCurrent = look.edgeStyle == choice
        var painted = look
        painted.edgeStyle = style
        // The spine at its own length and thickness, shrunk whole to the row, so its lettering
        // lays out as the saved spine's does.
        let length = BookFactory.spineLength
        let scale = min(1, max(0.1, (rowWidth - 96) / length))
        return Button {
            pick(choice)
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 6) {
                    SpineView(book: book, look: painted)
                        .frame(width: length, height: book.slabThickness)
                        .scaleEffect(scale, anchor: .topLeading)
                        .frame(
                            width: length * scale, height: book.slabThickness * scale,
                            alignment: .topLeading)
                    HStack(spacing: 6) {
                        Text(name)
                        if let detail {
                            Text(detail).foregroundStyle(.secondary)
                        }
                    }
                    .font(.subheadline)
                    // The row is as wide as the shrunken spine; the label may run past it.
                    .fixedSize()
                }
                Spacer(minLength: 0)
                if saving == .some(choice) {
                    ProgressView()
                } else if isCurrent {
                    Image(systemName: "checkmark").foregroundStyle(.tint)
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(saving != nil)
        .accessibilityLabel(detail.map { "\(name), \($0)" } ?? name)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    private func pick(_ choice: SpineEdgeStyle?) {
        let book = book
        guard saving == nil, model.look(for: book).edgeStyle != choice else { return }
        saving = .some(choice)
        Task { [model] in
            do {
                try await model.setEdgeStyle(choice, for: book)
            } catch {
                saveError =
                    SpineWorker.iCloudMessage(for: error) ?? "Try again in a few minutes."
            }
            saving = nil
        }
    }
}
