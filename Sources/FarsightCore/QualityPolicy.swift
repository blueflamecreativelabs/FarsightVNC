// SPDX-License-Identifier: GPL-3.0-or-later
import FarsightRFB

/// Turns a screen's quality settings into the RFB encodings and levels requested from the server.
public enum QualityPolicy {
    /// - Parameters:
    ///   - host: the host whose locality decides adaptive quality (the SSH host when tunnelling).
    ///   - pinSecurity: restrict authentication to the computer's configured method. Saved
    ///     computers pin; ad-hoc connections (Quick Connect, links) accept whatever the server
    ///     offers, but never send account passwords through VNC authentication (see `RFBClient`).
    public static func configuration(for screen: SavedScreen, host: String? = nil, viewOnly: Bool? = nil,
                                     pinSecurity: Bool = true) -> RFBConfiguration {
        var c = RFBConfiguration()
        c.viewOnly = viewOnly ?? screen.viewOnly
        if pinSecurity { c.allowedSecurityTypes = screen.authMethod.allowedSecurityTypes }
        let remote = !NetworkLocality.isLocal(host ?? screen.host)
        let reduce: Bool
        switch screen.qualityMode {
        case .always: reduce = true
        case .never: reduce = false
        case .onlyWhenRemote: reduce = remote
        }
        if reduce {
            c.encodings = [.copyRect, .tight, .zrle, .hextile, .zlib, .raw]
            // "Lossless" is a promise: compress harder, but never switch on JPEG.
            c.jpegQuality = screen.colorQuality.jpegLevel.map { min($0, 6) }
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
