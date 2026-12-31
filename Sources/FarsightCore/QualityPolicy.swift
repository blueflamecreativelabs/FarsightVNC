// SPDX-License-Identifier: GPL-3.0-or-later
import FarsightRFB

/// Turns a screen's quality settings into the RFB encodings and levels requested from the server.
public enum QualityPolicy {
    public static func configuration(for screen: SavedScreen, host: String? = nil, viewOnly: Bool? = nil) -> RFBConfiguration {
        var c = RFBConfiguration()
        c.viewOnly = viewOnly ?? screen.viewOnly
        // Accept servers that require no authentication: nothing secret is sent, and when the
        // server also offers password/Mac auth, chooseSecurity() still prefers it if we have credentials.
        c.allowUnauthenticated = true
        let remote = !NetworkLocality.isLocal(host ?? screen.host)
        let reduce: Bool
        switch screen.qualityMode {
        case .always: reduce = true
        case .never: reduce = false
        case .onlyWhenRemote: reduce = remote
        }
        if reduce {
            c.encodings = [.copyRect, .tight, .zrle, .hextile, .zlib, .raw]
            c.jpegQuality = min(screen.colorQuality.jpegLevel ?? 6, 6)
            c.compressionLevel = 9
        } else {
            c.encodings = screen.colorQuality == .lossless
                ? [.copyRect, .zrle, .tight, .hextile, .zlib, .raw]
                : RFBEncoding.defaultPreference
            c.jpegQuality = screen.colorQuality.jpegLevel
            c.compressionLevel = remote ? 6 : 1
        }
        return c
    }
}
