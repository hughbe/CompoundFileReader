//
//  ConformanceTests.swift
//
//
//  Created by Hugh Bellamy on 14/12/2026.
//

import CompoundFileReader
import XCTest

final class ConformanceTests: XCTestCase {
    private func requireHashableAndSendable<T: Hashable & Sendable>(_ type: T.Type) {}

    func testWarningsAndErrorsAreHashableAndSendable() {
        requireHashableAndSendable(CompoundFileError.self)
        requireHashableAndSendable(CompoundFileWarning.self)
        requireHashableAndSendable(CompoundFileWarning.Chain.self)

        // Warnings can be counted and de-duplicated in a set.
        let warnings: Set<CompoundFileWarning> = [
            .chainCycle(chain: .directory, sector: 3),
            .chainCycle(chain: .directory, sector: 3),
            .invalidEntry(entryID: 1, error: .invalidEntryID(entryID: 9)),
        ]
        XCTAssertEqual(2, warnings.count)
    }
}
