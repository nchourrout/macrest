import AppKit
import Foundation
import Testing
@testable import MacRestCore

/// A misspelled SF Symbol draws nothing and fails silently. CI runs on the
/// deployment target, so this checks the names exist on the oldest macOS
/// MacRest supports.
@Suite struct SymbolTests {
    @Test func operationKindsHaveSymbols() {
        for kind in BackrestOperation.Kind.allCases {
            #expect(NSImage(systemSymbolName: kind.symbol, accessibilityDescription: nil) != nil, "\(kind)")
        }
    }

    @Test func storageKindsHaveSymbols() {
        for kind in StorageForm.Kind.allCases {
            #expect(NSImage(systemSymbolName: kind.symbol, accessibilityDescription: nil) != nil, "\(kind)")
        }
    }
}
