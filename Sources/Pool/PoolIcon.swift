import SwiftUI

// The pools' own logos (each pool's site icon), bundled in Assets.xcassets as
// pool-*.imageset — square, opaque tiles, so nothing is fetched to draw a row.
//
// Each is a 180 px PNG: the site's largest icon, trimmed and centred at about 80 % on
// a white plate (Lucky Pool's and Pearl Fortune's are tiles already and fill it).
// Dark mode gets a <name>-dark.png beside it (tools/make-pool-icons-dark.py): the same
// logo on a dark plate, black glyphs (Pearl Fortune) turned light. Lucky
// Pool's full-colour tile serves both, and so does Jetski's (its gold glyph on the site's
// own near-black, tools/make-jetski-icon.py), Peryn's (its apple-touch-icon as published,
// already a 180 px tile on near-black) and Pearlhash.io's (its apple-touch-icon as published: a
// white pearl on the site's near-white).

extension PoolKind {
    /// This pool's logo in the asset catalog.
    var iconAsset: String {
        switch self {
        case .alphaPool:    return "pool-alphapool"
        case .luckyPool:    return "pool-luckypool"
        case .heroMiners:   return "pool-herominers"
        case .pearlFortune: return "pool-pearlfortune"
        case .pearlHash:    return ""   // delisted: no logo, the tile is left empty
        case .kryptex:      return "pool-kryptex"
        case .jetski:       return "pool-jetski"
        case .peryn:        return "pool-peryn"
        case .pearlhashIO:  return "pool-pearlhashio"
        case .f2pool:       return "pool-f2pool"
        }
    }
}

/// A pool's logo on a rounded tile, sized like PearlIconBadge so the two can stand in
/// for each other in a row.
struct PoolIcon: View {
    let pool: PoolKind
    var size: CGFloat = 38

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
        Image(pool.iconAsset)
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
            .clipShape(shape)
            .overlay(shape.strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
            .accessibilityHidden(true)   // the pool's name is always written next to it
            .opacity(pool.isDelisted ? 0 : 1)
    }
}
