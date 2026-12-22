import Foundation

/// A spine design's cloth, lettering, and accent colors.
struct SpineColors: Hashable, Sendable {
    var background: ColorValue
    var foreground: ColorValue
    var accent: ColorValue

    /// Whether the lettering reaches the 3.5:1 contrast with the cloth that
    /// `SpineDesignV1.validate()` and every reader of the design require.
    var isReadable: Bool { background.contrast(with: foreground) >= 3.5 }
}

/// What a generation run does with a book's saved design.
enum SavedDesignAction: Equatable {
    /// Leaves the saved design in place.
    case keep
    /// Saves this copy of the saved design, which keeps its colors, type, and cover hash under the
    /// book's new work-item hash, so readers that check the work-item hash, such as the Apple TV,
    /// still accept it.
    case save(SpineDesignV1)
    /// Designs the book again.
    case redesign
}

/// Colors and a font the reader chose for a spine, recorded in the design's `provenance`.
///
/// A recolored design keeps its record, work-item and cover hashes, generator version, font, and
/// `generatedAt`, and records the generator's colors in a `provenance` token:
/// `generated-colors:` followed by the background, text, and accent colors as six uppercase
/// hexadecimal digits each, separated by commas, such as
/// `generated-colors:1A2B3C,F4E9D0,C08040`. A space separates the token from any other
/// provenance, such as `series-reuse:12 generated-colors:1A2B3C,F4E9D0,C08040`. The token's
/// presence marks the colors as the reader's; recoloring a design back to the generator's colors
/// removes it.
///
/// A design the reader set in another font keeps the same fields and its colors, names the
/// font in its usual font fields, which every app draws, and carries the `reader-font` token
/// (`readerFontToken`). Either token keeps the design through generation runs
/// (`hasReaderEdits`).
extension SpineDesignV1 {
    private static let generatedColorsPrefix = "generated-colors:"

    /// The `provenance` token of a design whose font the reader chose
    /// (`refonted(family:postScriptName:instanceWeight:typeface:)`).
    static let readerFontToken = "reader-font"

    /// Whether the reader chose the design's font (`readerFontToken`).
    var hasReaderFont: Bool {
        provenance?.split(separator: " ").contains { $0 == Self.readerFontToken } == true
    }

    /// Whether the reader chose the design's colors or font, which keeps the design through
    /// generation runs (`action(workItemHash:coverHash:readerChoseCover:fromChosenCover:runTier:drawsSeriesLook:upgradesSeriesLook:)`,
    /// `outlasts(_:replacing:)`) and keeps a series look made from it from upgrades
    /// (`SeriesLookV1.isUpgraded(at:awaitingFont:)`).
    var hasReaderEdits: Bool { generatedColors != nil || hasReaderFont }

    /// The design's colors, or `nil` for a design with an invalid color, which `validate()`
    /// rejects.
    var colors: SpineColors? {
        guard let background = ColorValue(hex: backgroundHex),
            let foreground = ColorValue(hex: foregroundHex), let accent = ColorValue(hex: accentHex)
        else { return nil }
        return SpineColors(background: background, foreground: foreground, accent: accent)
    }

    /// The colors the generator chose, when the reader replaced them; `nil` when the design
    /// shows the generator's colors.
    var generatedColors: SpineColors? {
        guard
            let token = provenance?.split(separator: " ")
                .first(where: { $0.hasPrefix(Self.generatedColorsPrefix) })
        else { return nil }
        let hexes = token.dropFirst(Self.generatedColorsPrefix.count).split(separator: ",")
        guard hexes.count == 3, let background = ColorValue(hex: "#\(hexes[0])"),
            let foreground = ColorValue(hex: "#\(hexes[1])"),
            let accent = ColorValue(hex: "#\(hexes[2])")
        else { return nil }
        return SpineColors(background: background, foreground: foreground, accent: accent)
    }

    /// Returns this design with `colors`, recording the generator's colors in `provenance` so
    /// they can be restored. Colors equal to the generator's remove the record. The surface
    /// becomes `SpineSurface.keptThroughRecolor`.
    ///
    /// The result fails `validate()` when `colors` is not readable. The provenance stays within
    /// 80 characters as `fitted(_:on:)` describes.
    func recolored(_ colors: SpineColors) -> SpineDesignV1 {
        let kept =
            provenance?.split(separator: " ").map(String.init)
            .filter { !$0.hasPrefix(Self.generatedColorsPrefix) } ?? []
        var token = ""
        if let generated = generatedColors ?? self.colors, colors != generated {
            token =
                Self.generatedColorsPrefix
                + [generated.background, generated.foreground, generated.accent]
                .map { $0.hex.dropFirst() }.joined(separator: ",")
        }
        let surface = surface?.keptThroughRecolor
        return rebuilt(
            workItemHash: workItemHash, coverHash: coverHash, colors: colors,
            provenance: Self.fitted(kept + [token], on: surface), surface: surface)
    }

    /// Returns this design set in `family`, the reader's choice: its instance `postScriptName`,
    /// which weighs `instanceWeight`, with `typeface` as its system stand-in. Keeps the colors and
    /// every other field, including `generatedAt`.
    ///
    /// The provenance gains `readerFontToken` and loses `systemFontToken`, since the design no
    /// longer awaits a font, and stays within 80 characters as `fitted(_:on:)` describes.
    func refonted(
        family: String, postScriptName: String?, instanceWeight: Int?, typeface: String
    ) -> SpineDesignV1 {
        var design = self
        design.fontFamily = family
        design.fontPostScriptName = postScriptName
        design.instanceWeight = instanceWeight
        design.typeface = typeface
        design.provenance = Self.readerFontProvenance(provenance, on: surface)
        return design
    }

    /// `provenance` with `readerFontToken` in place of any `systemFontToken`, as a font the
    /// reader chose leaves it on a design or look with `surface`
    /// (`refonted(family:postScriptName:instanceWeight:typeface:)`).
    static func readerFontProvenance(_ provenance: String?, on surface: SpineSurface?) -> String? {
        let kept = (provenance?.split(separator: " ").map(String.init) ?? [])
            .filter { $0 != systemFontToken && $0 != readerFontToken }
        return fitted(kept + [readerFontToken], on: surface)
    }

    // MARK: Reader toggles

    /// The reader's `toggle` choice: `true` for on, `false` for off, or `nil` when the reader
    /// hasn't chosen, so the app's default decides.
    func choice(_ toggle: SpineToggle) -> Bool? { Self.choice(toggle, in: provenance) }

    /// The reader's `toggle` choice that `provenance` records.
    static func choice(_ toggle: SpineToggle, in provenance: String?) -> Bool? {
        let tokens = provenance?.split(separator: " ") ?? []
        if tokens.contains(where: { $0 == toggle.tokens.on }) { return true }
        if tokens.contains(where: { $0 == toggle.tokens.off }) { return false }
        return nil
    }

    /// Returns this design with the reader's `toggle` `choice`, or with none for `nil`.
    func with(_ toggle: SpineToggle, _ choice: Bool?) -> SpineDesignV1 {
        var design = self
        design.provenance = Self.provenance(provenance, setting: toggle, to: choice, on: surface)
        return design
    }

    /// Returns this design with `other`'s choice, or lack of one, for every toggle and the edge
    /// style.
    func withChoices(of other: SpineDesignV1) -> SpineDesignV1 {
        var design = withEdgeStyle(other.edgeStyleChoice)
        design.provenance = Self.provenance(
            design.provenance, withChoicesIn: other.provenance, on: surface)
        return design
    }

    /// This design carrying `existing`'s choices, the edge style included, where it has none, for
    /// a save that replaces `existing`, such as a redesign or a better tier's design, so the
    /// reader's choices outlast it.
    func keepingChoices(of existing: SpineDesignV1?) -> SpineDesignV1 {
        let styled =
            edgeStyleChoice == nil ? withEdgeStyle(existing?.edgeStyleChoice) : self
        return SpineToggle.allCases.reduce(styled) { design, toggle in
            guard design.choice(toggle) == nil, let kept = existing?.choice(toggle) else {
                return design
            }
            return design.with(toggle, kept)
        }
    }

    /// `provenance`, of a design or look with `surface`, with `choice`'s token for `toggle` in
    /// place of any earlier one.
    static func provenance(
        _ provenance: String?, setting toggle: SpineToggle, to choice: Bool?,
        on surface: SpineSurface?
    ) -> String? {
        let kept = (provenance?.split(separator: " ").map(String.init) ?? [])
            .filter { $0 != toggle.tokens.on && $0 != toggle.tokens.off }
        let token = choice.map { $0 ? toggle.tokens.on : toggle.tokens.off }
        return fitted(kept + [token].compactMap { $0 }, on: surface)
    }

    /// `provenance`, of a design or look with `surface`, with the choices `source` records, or
    /// lack of them, for every toggle.
    static func provenance(
        _ provenance: String?, withChoicesIn source: String?, on surface: SpineSurface?
    ) -> String? {
        SpineToggle.allCases.reduce(provenance) {
            Self.provenance($0, setting: $1, to: choice($1, in: source), on: surface)
        }
    }

    // MARK: Edge style

    /// The reader's pick of how the cover edge paints, or `nil` for the book's automatic style
    /// (`SpineEdgeStyle.automatic(bookID:title:)`). A series look carries none: each book's own
    /// design holds the reader's pick.
    var edgeStyleChoice: SpineEdgeStyle? { SpineEdgeStyle.choice(in: provenance) }

    /// Returns this design with the reader's edge `style`, or Automatic for `nil`.
    func withEdgeStyle(_ style: SpineEdgeStyle?) -> SpineDesignV1 {
        var design = self
        let kept = (provenance?.split(separator: " ").map(String.init) ?? [])
            .filter { !Self.isEdgeStyleToken($0) }
        design.provenance = Self.fitted(kept + [style?.token].compactMap { $0 }, on: surface)
        return design
    }

    static func isEdgeStyleToken(_ token: String) -> Bool {
        token.hasPrefix(SpineEdgeStyle.tokenPrefix)
    }

    // MARK: Cover edge

    /// Whether the design's surface is a cover edge, which the reader can turn off.
    var hasCoverEdge: Bool { surface?.isCoverEdge == true }

    /// Whether a cover edge draws: the reader's choice (`SpineToggle.coverEdge`), else
    /// `coverEdges`, the device's setting, which a patchy edge (`SpineSurface.patchy`) doesn't
    /// follow.
    func drawsCoverEdge(coverEdges: Bool) -> Bool {
        choice(.coverEdge) ?? (coverEdges && surface?.patchy != true)
    }

    /// The surface to draw: the stored one, or, when `drawsCoverEdge(coverEdges:)` turns a cover
    /// edge off, plain ruled cloth in `backgroundHex` that keeps the edge's top-board tint.
    /// `backgroundHex` already reads against the lettering, because the builder checks it for
    /// readers that ignore `surface`.
    func drawnSurface(coverEdges: Bool) -> SpineSurface? {
        guard let surface, hasCoverEdge, !drawsCoverEdge(coverEdges: coverEdges) else {
            return surface
        }
        return SpineSurface(style: "solidRuled", headBoard: surface.headBoard)
    }

    /// `tokens` as the `provenance` of a design or look with `surface`, in at most 80 characters,
    /// or `nil` without a token. To fit, tokens go in this order:
    ///
    /// 1. Tokens that are neither the reader's nor the tier's (`tierTokens`), such as
    ///    `series-reuse`.
    /// 2. The reader's choices that draw nothing: a separator dot off solid cloth, then the
    ///    cover-edge choice without a cover edge, then an edge style on an edge the reader turned
    ///    off. A recolored cover edge keeps no surface, so it draws neither toggle. A redesign no
    ///    longer finds a choice that went.
    /// 3. The end of a backup model's token, never past its provider, so it still names a backup
    ///    model. The tokens of local defaults and Apple's on-device model stay whole, because a
    ///    shortened one would name another tier (`tier`).
    ///
    /// When the model token can't shorten enough, `readerFontToken` goes first if
    /// `generatedColorsPrefix`'s token already keeps the design through runs. Resetting the colors
    /// then leaves the font to a better tier's run. The edge style goes last: even without a cover
    /// edge of its own, a book may paint its series look's edge in it (`edgeStyleChoice`).
    private static func fitted(_ tokens: [String], on surface: SpineSurface?) -> String? {
        var tokens = tokens.filter { !$0.isEmpty }
        func excess() -> Int { tokens.joined(separator: " ").count - 80 }
        func isProtected(_ token: String) -> Bool {
            token.hasPrefix("model:") || token == systemFontToken
                || token.hasPrefix(generatedColorsPrefix) || token == readerFontToken
                || SpineToggle.allTokens.contains(token) || isEdgeStyleToken(token)
        }
        while excess() > 0, let other = tokens.firstIndex(where: { !isProtected($0) }) {
            tokens.remove(at: other)
        }

        let edge = SpineToggle.coverEdge.tokens
        let dot = SpineToggle.separatorDot.tokens
        let hasEdge = surface?.isCoverEdge == true
        // Without a choice, each device's setting decides whether a cover edge or cloth draws.
        let mayDrawCloth =
            hasEdge ? !tokens.contains(edge.on) : surface?.style == "solidRuled"
        let isEdgeOff = hasEdge && tokens.contains(edge.off)
        let unused: [(String) -> Bool] = [
            { !mayDrawCloth && ($0 == dot.on || $0 == dot.off) },
            { !hasEdge && ($0 == edge.on || $0 == edge.off) },
            { isEdgeOff && isEdgeStyleToken($0) },
        ]
        for isUnused in unused where excess() > 0 {
            tokens.removeAll(where: isUnused)
        }

        let model = tokens.first { $0.hasPrefix("model:") } ?? ""
        let isFixed = model == ModelTier.localToken || model == ModelTier.onDeviceToken
        let provider =
            model.firstIndex(of: "/").map { model[...$0] } ?? model.prefix("model:".count)
        let spareable = isFixed ? 0 : model.count - provider.count
        let isRecolored = tokens.contains { $0.hasPrefix(generatedColorsPrefix) }
        let lastResorts: [(String) -> Bool] = [
            { isRecolored && $0 == readerFontToken }, isEdgeStyleToken,
        ]
        for isLastResort in lastResorts where excess() > spareable {
            tokens.removeAll(where: isLastResort)
        }
        if excess() > 0, let index = tokens.firstIndex(of: model) {
            tokens[index] = String(model.dropLast(min(excess(), spareable)))
        }
        return tokens.isEmpty ? nil : tokens.joined(separator: " ")
    }

    /// Whether saving `design` leaves this saved design of the same book in place: `design` doesn't
    /// outrank it (`isOutranked(by:awaitingFont:)`), from any generator, or it carries the reader's
    /// colors or font (`hasReaderEdits`). So the first device to save a work at a tier keeps it, a
    /// better tier's design replaces only one from local defaults or the on-device model, one whose
    /// font downloaded replaces one that awaits it, and a save decided from an older read, such as
    /// under another library snapshot's hashes, replaces no design it wouldn't replace now. Only
    /// this design moved to a new work-item hash, with every other field as it is now
    /// (`SavedDesignAction.save(_:)`), replaces it whatever its tier, so a move decided before
    /// the reader recolored the design or set it in another font leaves it. A series copy with the
    /// generator's colors and font also gives way to a newer copy under its work-item hash from its
    /// tier or a better one, which needs its font no more than it does, because a copy follows its
    /// group's look; an untracked copy (`isUntrackedCopy`) gives way to any newer copy of its work.
    /// With `replacing`, for a redesign the reader asked for or a design of the cover the reader
    /// chose, only a saved design of the same work that is no older stays.
    func outlasts(_ design: SpineDesignV1, replacing: Bool) -> Bool {
        guard accountID == design.accountID, bookID == design.bookID else { return false }
        let sameWork = workItemHash == design.workItemHash && coverHash == design.coverHash
        if replacing { return sameWork && generatedAt >= design.generatedAt }
        if isSeriesReuse, !hasReaderEdits, design.isSeriesReuse,
            workItemHash == design.workItemHash, design.generatedAt > generatedAt,
            isUntrackedCopy || design.tier >= tier && (awaitsFont || !design.awaitsFont)
        {
            return false
        }
        // `design` is this design under another work-item hash. A move decided from an older
        // read, before the reader recolored this design or set it in another font, doesn't
        // match, so the reader's edit stays, and the next check moves the edited design.
        if !sameWork, let colors,
            rebuilt(
                workItemHash: design.workItemHash, coverHash: coverHash, colors: colors,
                provenance: provenance, surface: surface) == design
        {
            return false
        }
        return !isOutranked(by: design.tier, awaitingFont: design.awaitsFont)
            || hasReaderEdits
    }

    /// What a generation run at `runTier` does with this saved design for a book whose work-item
    /// hash is `workItemHash` and whose cover, downloaded for this run, hashes to `coverHash`.
    /// `readerChoseCover` tells whether the reader chose another cover since the book's last
    /// check, such as with **Change cover**, and `fromChosenCover` whether the downloaded cover is
    /// the one the reader chose. `drawsSeriesLook` tells whether the book draws its
    /// look group's `SeriesLookV1` instead of this design. `upgradesSeriesLook` tells whether the
    /// book's design is to replace its group's look (`SeriesLookV1.upgradeSource(among:)`).
    ///
    /// A run replaces a design from local defaults or the on-device model only with a better
    /// tier's, and a design from Private Cloud Compute or the backup model never
    /// (`isOutranked(by:awaitingFont:)`), except with a design of a cover the reader chose
    /// (`comesFromAnotherCover(than:readerChoseCover:fromChosenCover:)`). A design with the
    /// generator's colors and font stays when `runTier` doesn't outrank it, whatever generator
    /// version made it, and so does a design the reader recolored or set in another font
    /// (`hasReaderEdits`), at any tier, or the design of a book that
    /// draws a series look, since redesigning that book changes nothing on the shelf. A design that
    /// stays is kept while the work-item hash matches; after a metadata change it is saved again
    /// under the new work-item hash with its cover hash, colors, font, generator, and
    /// `generatedAt`, because the Apple TV ignores a design whose work-item hash doesn't match the
    /// book. A new image behind the book's default cover changes nothing, and the design keeps the
    /// hash of the cover it comes from. So a new generator version, a recheck, or a run at the same
    /// or a weaker tier never replaces a model's choices, and no run replaces a capable model's. A
    /// design that awaits its font ranks below its tier, so a run at its tier designs the book
    /// again, and that design replaces it once the font downloads (`outlasts(_:replacing:)`). A
    /// series copy without a model token (`isUntrackedCopy`) never upgrades a look, so it is
    /// redesigned instead: it reads as Private Cloud Compute whatever made its source, which may be
    /// the very look it would replace. A copy with a model token follows the tier rule, and one
    /// that stays upgrades the look.
    func action(
        workItemHash: String, coverHash: String, readerChoseCover: Bool,
        fromChosenCover: Bool = false, runTier: ModelTier, drawsSeriesLook: Bool = false,
        upgradesSeriesLook: Bool = false
    ) -> SavedDesignAction {
        let stays =
            hasReaderEdits || drawsSeriesLook
            || (!isOutranked(by: runTier) && !(upgradesSeriesLook && isUntrackedCopy))
        guard stays,
            !comesFromAnotherCover(
                than: coverHash, readerChoseCover: readerChoseCover,
                fromChosenCover: fromChosenCover),
            let colors
        else { return .redesign }
        guard self.workItemHash != workItemHash else { return .keep }
        return .save(
            rebuilt(
                workItemHash: workItemHash, coverHash: self.coverHash, colors: colors,
                provenance: provenance, surface: surface))
    }

    /// Whether this design comes from another cover than the one the reader chose, so a run
    /// designs the book again whatever the design's tier. The run downloaded a cover that hashes
    /// to `coverHash`, another than this design's, and either the reader chose another cover
    /// since the book's last check (`readerChoseCover`) or the downloaded cover is the reader's
    /// choice (`fromChosenCover`) and the design has the generator's colors and font. So a device
    /// that never saw the choice, or whose first design from it failed, still designs the chosen
    /// cover, and new bytes behind the chosen cover's URL redesign the book too. A default cover
    /// downloaded because the chosen one is missing replaces no design unless the choice is new,
    /// and a design the reader recolored or set in another font gives way only to a new choice.
    func comesFromAnotherCover(
        than coverHash: String, readerChoseCover: Bool, fromChosenCover: Bool
    ) -> Bool {
        self.coverHash != coverHash
            && (readerChoseCover || fromChosenCover && !hasReaderEdits)
    }

    /// Whether the design is a series copy (`isSeriesReuse`) without a model token, as copies
    /// made before copies recorded their source's tier are, so its generator alone decides its
    /// tier (`modelToken`), whatever model made its source.
    var isUntrackedCopy: Bool {
        isSeriesReuse
            && provenance?.split(separator: " ").contains { $0.hasPrefix("model:") } != true
    }

    /// A series copy of `source`, a series look's design or another book's saved design, for the
    /// book `bookID`: `source`'s type and colors, or the generator's colors when the reader
    /// recolored `source`, since the reader's colors stay with `source`'s book. Its `provenance`
    /// is `series-reuse:<source's book ID>` and `source`'s tier tokens (`tierTokens`), so the copy
    /// has its source's tier and awaits its source's font. `nil` when `source` has an invalid
    /// color.
    init?(
        copying source: SpineDesignV1, bookID: Int, accountID: String, workItemHash: String,
        coverHash: String, generatorVersion: String = CloudContract.generatorVersion,
        generatedAt: Date = Date()
    ) {
        guard let colors = source.generatedColors ?? source.colors else { return nil }
        self.init(
            version: 1, accountID: accountID, bookID: bookID, workItemHash: workItemHash,
            coverHash: coverHash, generatorVersion: generatorVersion, generatedAt: generatedAt,
            backgroundHex: colors.background.hex, foregroundHex: colors.foreground.hex,
            accentHex: colors.accent.hex, typeface: source.typeface, weight: source.weight,
            uppercase: source.uppercase, fontFamily: source.fontFamily,
            fontPostScriptName: source.fontPostScriptName, instanceWeight: source.instanceWeight,
            provenance: String(
                (["series-reuse:\(source.bookID)"] + source.tierTokens)
                    .joined(separator: " ").prefix(80)),
            surface: source.surface)
    }

    /// Whether this design is a series copy of `source` as `source` is now
    /// (`init(copying:bookID:accountID:workItemHash:coverHash:generatorVersion:generatedAt:)`),
    /// from any generator version and date.
    func isCopy(of source: SpineDesignV1) -> Bool {
        SpineDesignV1(
            copying: source, bookID: bookID, accountID: accountID, workItemHash: workItemHash,
            coverHash: coverHash, generatorVersion: generatorVersion, generatedAt: generatedAt)
            == self
    }

    /// The `provenance` token that names the model that made this design, such as
    /// "model:apple/on-device". Without one, the generator decides: `nil`, for Private Cloud
    /// Compute, from any version of this app's generator, such as `ios-pcc-v1` or
    /// `CloudContract.generatorVersion`, whose Private Cloud Compute designs record none;
    /// `ModelTier.onDeviceToken` from any version of the retired Mac companion's generator, such
    /// as `mac-foundation-models-v1` or `CloudContract.macGeneratorVersion`, which designed with
    /// Apple's on-device model; and `ModelTier.localToken` from any other generator, such as the
    /// Apple TV's looks (`CloudContract.appleTVGeneratorVersion`), which come from no model. So a
    /// design keeps its tier when a new generator version ships. The companion used no other
    /// model, so a `ModelTier.localToken` on its generator, which builds that read
    /// `mac-foundation-models-v1` as local defaults wrote into looks made from its designs, also
    /// reads as `ModelTier.onDeviceToken`.
    var modelToken: String? {
        let isCompanion = generatorVersion.hasPrefix("mac-foundation-models-")
        if let token = provenance?.split(separator: " ").first(where: { $0.hasPrefix("model:") }) {
            return isCompanion && token == ModelTier.localToken
                ? ModelTier.onDeviceToken : String(token)
        }
        if generatorVersion.hasPrefix("ios-pcc-") { return nil }
        if isCompanion { return ModelTier.onDeviceToken }
        return ModelTier.localToken
    }

    /// The model tier that made this design, from its `modelToken`.
    var tier: ModelTier { ModelTier(modelToken: modelToken) }

    /// The model that made this design, from its `modelToken`, as the Spines tab's **Saved
    /// designs** and a book's **Spine design** card name it
    /// (`ModelTier.designerName(modelToken:)`).
    var madeBy: String { ModelTier.designerName(modelToken: modelToken) }

    /// The `provenance` token of a local-defaults design whose Google Fonts family couldn't
    /// download, such as while Google Fonts was unreachable, so it uses its style's system
    /// typeface (`BookAnalyzer.design(book:accountID:workItemHash:cover:using:)`).
    static let systemFontToken = "font:system"

    /// Whether the design stands in its system typeface for a family that couldn't download
    /// (`systemFontToken`). It ranks below the other designs of its tier
    /// (`isOutranked(by:awaitingFont:)`), so a later run redesigns it, and upgrades the series
    /// look made from it, once the font downloads.
    var awaitsFont: Bool {
        provenance?.split(separator: " ").contains { $0 == Self.systemFontToken } == true
    }

    /// The `provenance` tokens that place the design in the tier rule, which its series copies
    /// and looks carry: its `modelToken` and, when it awaits a font, `systemFontToken`.
    var tierTokens: [String] {
        [modelToken, awaitsFont ? Self.systemFontToken : nil].compactMap { $0 }
    }

    /// Whether a design from `tier` replaces this one under the tier rule: this design's tier is
    /// replaceable and `tier` is better (`ModelTier.isReplaced(by:)`), or it is this design's
    /// tier and only this design awaits a font. `awaitingFont` tells whether the other design
    /// awaits one too.
    func isOutranked(by tier: ModelTier, awaitingFont: Bool = false) -> Bool {
        self.tier.isReplaced(by: tier) || (self.tier == tier && awaitsFont && !awaitingFont)
    }

    private func rebuilt(
        workItemHash: String, coverHash: String, colors: SpineColors, provenance: String?,
        surface: SpineSurface?
    ) -> SpineDesignV1 {
        SpineDesignV1(
            version: version, accountID: accountID, bookID: bookID, workItemHash: workItemHash,
            coverHash: coverHash, generatorVersion: generatorVersion, generatedAt: generatedAt,
            backgroundHex: colors.background.hex, foregroundHex: colors.foreground.hex,
            accentHex: colors.accent.hex, typeface: typeface, weight: weight,
            uppercase: uppercase, fontFamily: fontFamily, fontPostScriptName: fontPostScriptName,
            instanceWeight: instanceWeight, provenance: provenance, choice: choice, surface: surface
        )
    }
}

/// A drawing detail the reader turns on or off for one book's spine, recorded in the design's
/// `provenance` as one of two tokens, so every app reads the choice without a change to the
/// record's fields (`SpineDesignV1.choice(_:)`). Without either token the reader hasn't chosen,
/// and the app's default decides. The Apple TV reads the same tokens.
enum SpineToggle: CaseIterable, Sendable {
    /// Whether a cover-edge `surface` (`extendedEdge` or `bandedEdge`) draws: `reader-edge`
    /// draws the edge, and `reader-solid` draws the design's own cloth as plain ruled cloth
    /// (`SpineDesignV1.drawnSurface(coverEdges:)`). The surface stays in the record, so turning
    /// the edge back on restores it. **Solid cover spine** shows the inverse.
    case coverEdge
    /// Whether a solid spine draws its separator dot (`SeparatorDot`): `reader-dot` or
    /// `reader-no-dot`.
    case separatorDot

    /// The tokens that turn the detail on and off.
    var tokens: (on: String, off: String) {
        switch self {
        case .coverEdge: ("reader-edge", "reader-solid")
        case .separatorDot: ("reader-dot", "reader-no-dot")
        }
    }

    /// Every toggle's tokens, which `provenance` keeps when it must shorten while the spine draws
    /// them (`SpineDesignV1.fitted(_:on:)`).
    static let allTokens = Set(allCases.flatMap { [$0.tokens.on, $0.tokens.off] })
}

/// The dot between a solid spine's title and author: an occasional detail on about one in five
/// longer books, which the reader turns on or off per book (`SpineToggle.separatorDot`). The
/// Apple TV keeps the same rules in its own `SeparatorDot`.
enum SeparatorDot {
    /// The fewest pages for which a spine offers the dot.
    static let minimumPages = 400

    /// Whether a spine drawn on `surface` for a book of `pages` offers the dot: plain ruled cloth
    /// (`solidRuled`) on a book of at least `minimumPages`. A spine still leaves the dot out
    /// where its lettering leaves no room.
    static func isOffered(surface: SpineSurface?, pages: Int?) -> Bool {
        surface?.style == "solidRuled" && (pages ?? 0) >= minimumPages
    }

    /// Whether the dot draws by default for the design that `seed` names: the series source's
    /// book ID, so a series agrees, or the book's own. About one ID in five, picked by a
    /// SplitMix64 hash so that neighboring IDs don't fall into a pattern.
    static func isPicked(seed: Int) -> Bool {
        var z = UInt64(bitPattern: Int64(seed)) &+ 0x9E37_79B9_7F4A_7C15
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return (z ^ (z >> 31)) % 5 == 0
    }

    /// Whether `design` turns the dot on: the reader's choice, else the default pick for the
    /// design's book, which is the series source's for a design a series shares. A series
    /// look's copies carry the look's pick (`SpineDesignV1.pickingSeparatorDot(seed:)`).
    static func isOn(in design: SpineDesignV1) -> Bool {
        design.choice(.separatorDot) ?? isPicked(seed: design.bookID)
    }
}

extension SpineDesignV1 {
    /// This design with the separator dot's default pick for `seed` recorded as its choice,
    /// unless the reader chose: a series look's copy for one book, drawn but never saved, which
    /// takes the look's source book as `seed` so every book in the series agrees. The token is
    /// appended without `fitted(_:on:)`, so the copy keeps the look's whole model token.
    func pickingSeparatorDot(seed: Int) -> SpineDesignV1 {
        guard choice(.separatorDot) == nil else { return self }
        var design = self
        let token = SpineToggle.separatorDot.tokens
        design.provenance = [provenance, SeparatorDot.isPicked(seed: seed) ? token.on : token.off]
            .compactMap(\.self).joined(separator: " ")
        return design
    }
}
