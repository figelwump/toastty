import CoreFoundation
import Foundation

/// Foundation on Linux does not make these type-ID functions visible.
/// Keep CoreFoundation private to this shim so its C declarations do not
/// shadow the Glibc types used by other mirrored files.
public func CFGetTypeID(_ value: NSNumber) -> UInt {
    CoreFoundation.CFGetTypeID(value)
}

public func CFBooleanGetTypeID() -> UInt {
    CoreFoundation.CFBooleanGetTypeID()
}
