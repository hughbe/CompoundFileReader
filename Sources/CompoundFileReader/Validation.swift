//
//  Validation.swift
//
//
//  Created by Hugh Bellamy on 13/12/2026.
//

extension CompoundFile {
    /// Checks the whole file against [MS-CFB] and returns every defect found, starting with `warnings`,
    /// including what an earlier version of the file may have left behind (unreachable and leftover
    /// directory entries, and chains longer than their streams). Empty for a valid file.
    ///
    /// This reads every directory entry and follows every stream's sector chain, so it takes time in
    /// proportion to the file's size. Readers don't need to call it: reading a stream checks that stream.
    public func validate() -> [CompoundFileWarning] {
        var result = warnings
        withChains { chains in
            let directory = chains.directory
            let fat = chains.fat

            if header.byteOrder != 0xFFFE {
                result.append(.invalidHeaderField(field: "byte order", value: UInt32(header.byteOrder), assumed: 0xFFFE))
            }
            if majorVersion == 3 && header.numberOfDirectorySectors != 0 {
                result.append(.headerCountMismatch(field: "number of directory sectors", value: header.numberOfDirectorySectors, actual: 0))
            }
            if majorVersion == 4 && clampedInt(header.numberOfDirectorySectors) != directorySectorLocations.count {
                result.append(.headerCountMismatch(field: "number of directory sectors", value: header.numberOfDirectorySectors,
                                                   actual: UInt32(directorySectorLocations.count)))
            }

            // The header's other counts, against the structures followed to their ends. Opening only follows
            // the DIFAT and the Mini FAT as far as the file and the mini stream need.
            var ignored = [CompoundFileWarning]()
            let file = chains.file
            let allDIFATSectors = CompoundFile.followStructureChain(
                start: header.firstDIFATSectorLocation, chain: .difat, sectorCount: sectorCount, warnings: &ignored,
                next: { file.uint32(at: file.sectorOffset($0) + self.sectorSize - 4) })
            var fatSectorsListed = header.DIFAT.lazy.filter { $0 != CompoundFileSector.FREESECT }.count
            for sector in allDIFATSectors {
                let base = file.sectorOffset(sector)
                for i in 0..<(sectorSize / 4 - 1) where file.uint32(at: base + i * 4) != CompoundFileSector.FREESECT {
                    fatSectorsListed += 1
                }
            }
            let allMiniFATSectors = CompoundFile.followStructureChain(
                start: header.firstMiniFATSectorLocation, chain: .miniFAT, sectorCount: sectorCount, warnings: &ignored,
                next: fat.entry)
            for (field, value, actual) in [("number of FAT sectors", header.numberOfFATSectors, fatSectorsListed),
                                           ("number of DIFAT sectors", header.numberOfDIFATSectors, allDIFATSectors.count),
                                           ("number of mini FAT sectors", header.numberOfMiniFATSectors, allMiniFATSectors.count)]
                where clampedInt(value) != actual {
                result.append(.headerCountMismatch(field: field, value: value, actual: UInt32(actual)))
            }

            // Unallocated entries should be empty: anything else is left over from a deleted entry.
            for id in 0..<UInt32(directory.count) where directory.objectType(id) == CompoundFileObjectType.unknownOrUnallocated.rawValue {
                if !directory.isEmptyUnallocated(id) {
                    result.append(.unallocatedEntryNotEmpty(entryID: id, name: directory.name(id)))
                }
            }

            // The mini stream's chain should end after the mini stream.
            let miniStreamSize = directory.streamSize(0)
            let neededMiniStreamSectors = Int((miniStreamSize + UInt64(sectorSize) - 1) / UInt64(sectorSize))
            if neededMiniStreamSectors > 0 && miniStreamSectorLocations.count >= neededMiniStreamSectors {
                let last = miniStreamSectorLocations[neededMiniStreamSectors - 1]
                let next = fat.entry(last)
                if next != CompoundFileSector.ENDOFCHAIN {
                    result.append(.chainLongerThanStream(entryID: 0, next: next,
                                                         extraSectors: miniStreamSectorLocations.count - neededMiniStreamSectors,
                                                         mini: false))
                }
            }

            // Every sector should be in at most one chain, and the FAT should mark the FAT and DIFAT sectors.
            var usedSectors = BitSet(count: sectorCount)
            var usedMiniSectors = BitSet(count: miniSectorCapacity)
            func claim(_ sector: UInt32, mini: Bool) {
                if mini {
                    if !usedMiniSectors.insert(Int(sector)) {
                        result.append(.sectorInMultipleChains(sector: sector, mini: true))
                    }
                } else if !usedSectors.insert(Int(sector)) {
                    result.append(.sectorInMultipleChains(sector: sector, mini: false))
                }
            }
            for sector in fatSectorLocations where chains.file.isSector(sector) {
                claim(sector, mini: false)
                let value = fat.entry(sector)
                if value != CompoundFileSector.FATSECT {
                    result.append(.fatSectorNotMarked(sector: sector, value: value))
                }
            }
            for sector in difatSectorLocations {
                claim(sector, mini: false)
                let value = fat.entry(sector)
                if value != CompoundFileSector.DIFSECT {
                    result.append(.difatSectorNotMarked(sector: sector, value: value))
                }
            }
            for sector in directorySectorLocations + miniFATSectorLocations + miniStreamSectorLocations {
                claim(sector, mini: false)
            }

            func checkStream(_ id: UInt32) {
                let size = directory.streamSize(id)
                guard size > 0 else {
                    return
                }
                let mini = directory.usesMiniStream(id, cutoff: miniStreamCutoffSize)
                do {
                    try checkRead(entryID: id, offset: 0, count: 0)
                    let unit = UInt64(mini ? miniSectorSize : sectorSize)
                    var last = CompoundFileSector.ENDOFCHAIN
                    try chains.walk(start: directory.startSector(id), mini: mini, units: Int((size + unit - 1) / unit),
                                    streamSize: size) { _, sector in
                        claim(sector, mini: mini)
                        last = sector
                    }

                    // The chain should end here. Count any slack after it, stopping at the end of the table.
                    let next = mini ? chains.miniFAT.entry(last) : fat.entry(last)
                    if next != CompoundFileSector.ENDOFCHAIN {
                        let limit = mini ? chains.miniFAT.limit : fat.limit
                        var extra = 0
                        var sector = next
                        while extra < limit && sector <= CompoundFileSector.MAXREGSECT && clampedInt(sector) < limit {
                            extra += 1
                            sector = mini ? chains.miniFAT.entry(sector) : fat.entry(sector)
                        }
                        result.append(.chainLongerThanStream(entryID: id, next: next, extraSectors: extra, mini: mini))
                    }
                } catch {
                    result.append(.streamUnreadable(entryID: id, error: error as! CompoundFileError))
                }
            }

            // The directory tree, breadth first from the root.
            var reachable = BitSet(count: directory.count)
            reachable[0] = true
            var queue: [UInt32] = [0]
            while let storageID = queue.popLast() {
                func follow(_ id: UInt32, from parentID: UInt32) -> UInt32? {
                    guard id != CompoundFileStreamID.NOSTREAM else {
                        return nil
                    }
                    guard directory.contains(id) else {
                        result.append(.entryOutOfRange(parentID: parentID, entryID: id))
                        return nil
                    }
                    guard reachable.insert(Int(id)) else {
                        result.append(.entryReferencedMultipleTimes(entryID: id))
                        return nil
                    }
                    // Unallocated and root entries are not followed. Other invalid entries are left out of the
                    // children (below), but their siblings are still followed, as readers do.
                    let type = directory.objectType(id)
                    guard type != CompoundFileObjectType.unknownOrUnallocated.rawValue && type != CompoundFileObjectType.rootStorageObject.rawValue else {
                        result.append(.invalidEntry(entryID: id, error: .invalidEntryObjectType(objectType: type)))
                        return nil
                    }
                    return id
                }

                var previousName: [UInt16]?
                var names = Set<[UInt16]>()
                var stack = [UInt32]()
                var next = follow(directory.child(storageID), from: storageID)
                while next != nil || !stack.isEmpty {
                    while let id = next {
                        stack.append(id)
                        next = follow(directory.leftSibling(id), from: id)
                    }
                    let id = stack.removeLast()
                    next = follow(directory.rightSibling(id), from: id)

                    if let error = directory.validationError(id) {
                        result.append(.invalidEntry(entryID: id, error: error))
                        continue
                    }
                    let entryName = directory.name(id)
                    let name = CompoundFile.comparableName(entryName)
                    if !names.insert(name).inserted {
                        result.append(.duplicateName(storageID: storageID, name: entryName))
                    } else if let previousName = previousName, !CompoundFile.isOrdered(previousName, name) {
                        result.append(.childrenNotSorted(storageID: storageID, entryID: id))
                    }
                    previousName = name

                    if directory.isStorage(id) {
                        queue.append(id)
                    } else {
                        if directory.child(id) != CompoundFileStreamID.NOSTREAM {
                            result.append(.streamHasChildren(entryID: id))
                        }
                        checkStream(id)
                    }
                }
            }

            for id in 0..<UInt32(directory.count) where !reachable[Int(id)] && directory.isValidChild(id) {
                result.append(.unreachableEntry(entryID: id))
            }
        }
        return result
    }

    /// `name` as [MS-CFB] 2.6.4 compares names: in UTF-16, each code point uppercased with the simple
    /// (one-to-one) mapping.
    internal static func comparableName(_ name: String) -> [UInt16] {
        var result = [UInt16]()
        result.reserveCapacity(32)
        for scalar in name.unicodeScalars {
            if scalar.isASCII {
                result.append(DirectoryView.uppercase(UInt16(scalar.value)))
                continue
            }
            let mapping = scalar.properties.uppercaseMapping.unicodeScalars
            let upper = mapping.count == 1 ? mapping.first! : scalar
            result.append(contentsOf: String(upper).utf16)
        }
        return result
    }

    /// Whether `a` comes strictly before `b` in [MS-CFB] 2.6.4 order: shorter names first, then by code unit.
    internal static func isOrdered(_ a: [UInt16], _ b: [UInt16]) -> Bool {
        if a.count != b.count {
            return a.count < b.count
        }
        return a.lexicographicallyPrecedes(b)
    }
}
