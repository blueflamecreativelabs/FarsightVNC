// SPDX-License-Identifier: GPL-3.0-or-later

/// The single source of truth for the version shown in the CLI. Kept equal to the repository's
/// `VERSION` file (a test enforces it); the app bundles take theirs from `VERSION` at build time.
public enum FarsightVersion {
    public static let string = "0.2.0"
}
