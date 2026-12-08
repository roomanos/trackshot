import Foundation

/// Where TrackShot lives on the web. One place, so a fork only has to change
/// these to point its About screen and Help menu at its own home.
enum ProjectLinks {
    /// The open-source repository (MIT license).
    static let repository = URL(string: "https://github.com/olmeca2005/trackshot")!
    /// Bug reports and feature requests from the community.
    static let issues = URL(string: "https://github.com/olmeca2005/trackshot/issues")!
    /// The license text shipped with the source.
    static let license = URL(string: "https://github.com/olmeca2005/trackshot/blob/main/LICENSE")!
    /// The user guide.
    static let guide = URL(string: "https://roomanos.com/trackshot/guide")!
}
