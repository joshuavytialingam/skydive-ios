/// Fixed relay-discovery config for the broadcast extension.
///
/// Placeholder values are EMPTY in git. Scripts/build-macos.sh
/// overwrites this file at build time from Codemagic env vars
/// (MUSE_DISCOVERY_URL / MUSE_DISCOVERY_HMAC_HEX / MUSE_FRAME_KEY)
/// so no secret is ever committed. With empty values the extension
/// falls back to setupInfo / app-group config only.
///
/// discoveryURL is the fixed Telegraph getPage URL whose page text
/// is the HMAC-signed current relay URL (see publish_discovery.py).
enum RelayDiscovery {
    static let discoveryURL = ""
    static let hmacKeyHex = ""
    /// Frame-only key: relay accepts it ONLY for POST /live/frame,
    /// never for viewing frames, actions, or observations.
    static let frameKey = ""
}
