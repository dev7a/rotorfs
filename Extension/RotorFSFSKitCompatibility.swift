import FSKit
import Foundation

/// The error a failed enumeration reports, expressed so the kernel side can
/// return it to the caller.
///
/// A successful reply with the initial verifier is an enumeration that packed
/// nothing, which Finder draws as an empty folder. The reader's own failures
/// may carry a domain of their own, and an error the kernel cannot read as an
/// errno is no better than none. So a listing that failed always leaves here
/// as an invalid directory cookie, a POSIX error, or `EIO`; never as nothing.
func rotorFSEnumerationError(_ error: NSError?) -> NSError {
    if let error {
        // A generation that moved on is not a failure of the volume: the
        // caller must restart the enumeration.
        if error.code == Int(ESTALE) {
            return NSError(domain: FSKitErrorDomain, code: FSError.Code.invalidDirectoryCookie.rawValue)
        }
        // A peer's wire status reaches here as a POSIX code without having
        // been an errno, so the range is checked here too: a number the
        // kernel side cannot read is no better than none.
        if error.domain == FSKitErrorDomain
            || (error.domain == NSPOSIXErrorDomain && error.code > 0 && error.code <= Int(ELAST))
        {
            return error
        }
    }
    // The reader carries an errno in `code` whatever its domain; anything
    // else, a missing error included, is reported as a device failure.
    let code = error?.code ?? 0
    return NSError(
        domain: NSPOSIXErrorDomain, code: code > 0 && code <= Int(ELAST) ? code : Int(EIO),
        userInfo: error?.userInfo)
}
