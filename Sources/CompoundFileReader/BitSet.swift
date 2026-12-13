//
//  BitSet.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

/// A fixed-size set of small non-negative integers.
internal struct BitSet {
    private var words: [UInt64]
    let count: Int

    init(count: Int) {
        self.count = count
        self.words = [UInt64](repeating: 0, count: (count + 63) / 64)
    }

    subscript(index: Int) -> Bool {
        get { words[index >> 6] & (1 << UInt64(index & 63)) != 0 }
        set {
            if newValue {
                words[index >> 6] |= 1 << UInt64(index & 63)
            } else {
                words[index >> 6] &= ~(1 << UInt64(index & 63))
            }
        }
    }

    /// Inserts `index`, returning whether it was newly inserted.
    mutating func insert(_ index: Int) -> Bool {
        if self[index] {
            return false
        }
        self[index] = true
        return true
    }
}
