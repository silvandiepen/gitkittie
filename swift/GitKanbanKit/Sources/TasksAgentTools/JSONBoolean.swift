import Foundation
#if canImport(CoreFoundation) && canImport(Darwin)
import CoreFoundation
#endif

/// Whether a value decoded by `JSONSerialization` is a JSON `true`/`false` (and which), as
/// opposed to a number. On Apple platforms both arrive as `NSNumber` and only the CFBoolean
/// type tells them apart; Foundation on Linux decodes booleans as `Bool`.
public func jsonBoolean(_ value: Any) -> Bool? {
    #if canImport(Darwin)
    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
    return number.boolValue
    #else
    if type(of: value) == Bool.self { return value as? Bool }
    if type(of: value) == NSNumber.self, let number = value as? NSNumber, String(cString: number.objCType) == "c" {
        return number.boolValue
    }
    return nil
    #endif
}
