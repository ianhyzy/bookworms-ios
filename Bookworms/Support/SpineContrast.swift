import Foundation

/// APCA (SAPC-4 / 0.1.9 constants) lightness contrast and an OKLab lightness nudge that moves a
/// failing pair to the target without discarding the cover's tint.
enum SpineContrast {
    /// Signed Lc: positive for dark text on light, negative for light text on dark.
    static func apca(text: ColorValue, background: ColorValue) -> Double {
        func y(_ c: ColorValue) -> Double {
            func lin(_ v: Int) -> Double { pow(Double(v) / 255, 2.4) }
            let value = 0.2126729 * lin(c.red) + 0.7151522 * lin(c.green) + 0.0721750 * lin(c.blue)
            return value < 0.022 ? value + pow(0.022 - value, 1.414) : value
        }
        let yt = y(text)
        let yb = y(background)
        if yb > yt {
            let s = (pow(yb, 0.56) - pow(yt, 0.57)) * 1.14
            return s < 0.1 ? 0 : (s - 0.027) * 100
        } else {
            let s = (pow(yb, 0.65) - pow(yt, 0.62)) * 1.14
            return s > -0.1 ? 0 : (s + 0.027) * 100
        }
    }

    // OKLab (Björn Ottosson), sRGB in and out with gamut clamping.
    struct Lab: Equatable, Sendable {
        var l: Double
        var a: Double
        var b: Double

        var chroma: Double { hypot(a, b) }

        func distance(to other: Lab) -> Double {
            squaredDistance(to: other).squareRoot()
        }

        func squaredDistance(to other: Lab) -> Double {
            let dl = l - other.l
            let da = a - other.a
            let db = b - other.b
            return dl * dl + da * da + db * db
        }
    }

    static func lab(red: Double, green: Double, blue: Double) -> Lab {
        func lin(_ value: Double) -> Double {
            let x = max(0, min(1, value / 255))
            return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
        }
        let r = lin(red)
        let g = lin(green)
        let b = lin(blue)
        let l = cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b)
        let m = cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b)
        let s = cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b)
        return Lab(
            l: 0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
            a: 1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
            b: 0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s)
    }

    static func lab(_ c: ColorValue) -> Lab {
        lab(red: Double(c.red), green: Double(c.green), blue: Double(c.blue))
    }

    static func srgbChannels(_ lab: Lab) -> (r: Double, g: Double, b: Double) {
        let l = lab.l + 0.3963377774 * lab.a + 0.2158037573 * lab.b
        let m = lab.l - 0.1055613458 * lab.a - 0.0638541728 * lab.b
        let s = lab.l - 0.0894841775 * lab.a - 1.2914855480 * lab.b
        let l3 = l * l * l
        let m3 = m * m * m
        let s3 = s * s * s
        let r = 4.0767416621 * l3 - 3.3077115913 * m3 + 0.2309699292 * s3
        let g = -1.2684380046 * l3 + 2.6097574011 * m3 - 0.3413193965 * s3
        let b = -0.0041960863 * l3 - 0.7034186147 * m3 + 1.7076147010 * s3
        func srgb(_ x: Double) -> Double {
            let c = max(0, min(1, x))
            let v = c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1 / 2.4) - 0.055
            return max(0, min(255, v * 255))
        }
        return (srgb(r), srgb(g), srgb(b))
    }

    static func color(_ lab: Lab) -> ColorValue {
        let (r, g, b) = srgbChannels(lab)
        return ColorValue(red: Int(r.rounded()), green: Int(g.rounded()), blue: Int(b.rounded()))
    }

    /// Whether `ink` reads on `cloth`: the one contrast rule for spine lettering, on flat cloth
    /// and on a cover-matched surface alike.
    static func passes(
        _ ink: ColorValue, on cloth: ColorValue,
        minimumLc: Double = 60, minimumWCAG: Double = 3.5
    ) -> Bool {
        abs(apca(text: ink, background: cloth)) >= minimumLc
            && ink.contrast(with: cloth) >= minimumWCAG
    }

    /// `lab` at no more chroma than dyed cloth shows, or `nil` when it is already within it: true
    /// cover reds, blues, and yellows stay vivid, and only neon extremes are tamed. The ceiling is
    /// 0.195 through mid-lightness and tapers above 0.78 lightness. Flat cloth and cover-matched
    /// surfaces share it, so neither is duller than the other.
    static func clothMuted(_ lab: Lab) -> Lab? {
        let limit = 0.195 - max(0, lab.l - 0.78) * 0.30
        guard lab.chroma > limit else { return nil }
        let scale = limit / lab.chroma
        return Lab(l: lab.l, a: lab.a * scale, b: lab.b * scale)
    }

    /// Returns a pair whose absolute APCA contrast reaches `minimumLc` (default 60) and whose WCAG
    /// contrast reaches `minimumWCAG` (default 3.5:1), matching the shared contract floor while
    /// keeping saturated cover cloths vivid.
    ///
    /// A pair that already passes returns unchanged. Otherwise, the ink keeps its proposed polarity
    /// unless dark ink on a rich mid-to-dark cloth (`l < 0.70`, `chroma >= 0.08`) cannot pass even
    /// as near-black, in which case it flips cleanly to light ink rather than washing the cloth
    /// into a pastel. Ink steps toward near-black (`#12110F`) or near-white (`#FCFAF6`) in 24
    /// steps while preserving hue; if extreme ink still falls short, the cloth steps gently in 40
    /// 5% lightness increments keeping full in-gamut chroma.
    static func resolve(
        foreground: ColorValue, background: ColorValue,
        minimumLc: Double = 60, minimumWCAG: Double = 3.5
    ) -> (foreground: ColorValue, background: ColorValue) {
        func passes(_ ink: ColorValue, _ cloth: ColorValue) -> Bool {
            Self.passes(ink, on: cloth, minimumLc: minimumLc, minimumWCAG: minimumWCAG)
        }
        guard !passes(foreground, background) else { return (foreground, background) }
        let bgLab = lab(background)
        let bgChroma = hypot(bgLab.a, bgLab.b)
        let before = apca(text: foreground, background: background)
        // APCA reports 0 for near-equal luminance; then the cloth's lightness picks the polarity.
        var useDarkInk = before == 0 ? bgLab.l >= 0.55 : before > 0

        // Prevent washing a rich mid-tone cloth (e.g. cherry red #EE3642) into pastel pink just to
        // preserve a dark ink: when near-black fails on a rich mid/dark cloth, flip cleanly to
        // light ink instead.
        let lightInk = ColorValue(red: 252, green: 250, blue: 246)
        let darkInk = ColorValue(red: 18, green: 17, blue: 15)
        var flippedToLight = false
        if useDarkInk && bgLab.l < 0.70 && bgChroma >= 0.08 && !passes(darkInk, background) {
            if passes(lightInk, background) {
                return (lightInk, background)
            }
            useDarkInk = false
            flippedToLight = true
        }

        let extremeInk = useDarkInk ? darkInk : lightInk
        if !flippedToLight {
            // 1. Step ink toward its extreme while keeping hue.
            let fgLab = lab(foreground)
            let inkTarget: Double = useDarkInk ? 0.06 : 0.98
            var curFg = fgLab
            for _ in 0..<24 {
                curFg.l += (inkTarget - curFg.l) * 0.16
                let chromaScale = max(0.25, 1.0 - max(0.0, abs(curFg.l - 0.55) - 0.25) * 2.2)
                let candidate = color(
                    Lab(l: curFg.l, a: fgLab.a * chromaScale, b: fgLab.b * chromaScale))
                if passes(candidate, background) { return (candidate, background) }
            }
            if passes(extremeInk, background) { return (extremeInk, background) }
        }

        // 2. Step cloth gently in 5% lightness increments while preserving full in-gamut chroma.
        let bgTarget: Double = useDarkInk ? 0.98 : 0.06
        var curBg = bgLab
        for _ in 0..<40 {
            curBg.l += (bgTarget - curBg.l) * 0.05
            let candidate = color(Lab(l: curBg.l, a: bgLab.a, b: bgLab.b))
            if passes(extremeInk, candidate) { return (extremeInk, candidate) }
        }
        return (extremeInk, background)
    }
}
