import Foundation

/// The trademark notice About RotorFS credits, in the words the website's
/// footer and the release notes carry. It lives outside `App/`, whose sources
/// the test gate keeps free of identity names such as the Keychain's.
enum RotorFSTrademarkNotice {
    static let text = String(localized: "Apple, Mac, Mac Studio, Mac mini, MacBook Pro, macOS, Finder, Keychain, iCloud, iCloud Keychain, Bonjour and Metal are trademarks of Apple Inc., registered in the U.S. and other countries and regions. Thunderbolt is a trademark of Intel Corporation or its subsidiaries. RotorFS is an independent project, not affiliated with or endorsed by Apple or Intel.")
}
