import Foundation

/// Swift side of ObjCCatch.m: `try ObjC.attempt { … }` turns an Objective-C exception into a thrown error.
enum ObjC {
    static func attempt(_ body: () -> Void) throws {
        var error: NSError?
        if !HBCatchObjC(body, &error) {
            throw error ?? NSError(domain: "HelloBook.ObjCException", code: 1)
        }
    }
}
