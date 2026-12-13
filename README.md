# CompoundFileReader

Swift package to read compound file (Structured Storage File) content documented in [MS-CFB](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-cfb/): the container used by .msg, .doc, .xls, .ppt, .msi, Thumbs.db and many other formats.

- **Fast.** Opening a file only reads its header and finds the sectors that describe it. The FAT, directory and streams are read in place from the file's bytes when needed, and nothing is copied until you read a stream.
- **Robust.** Damaged files never crash or hang the reader. Reading a stream whose sectors are broken throws an error rather than return wrong data, and the rest of the file can still be read.
- **Thorough.** For validators and forensic tools, `validate()` checks the whole file against the specification, and every structure of the file can be inspected.

## Installation

Add the following line to your project's SwiftPM dependencies:
```swift
.package(url: "https://github.com/hughbe/CompoundFileReader", from: "2.0.0"),
```

## Reading streams

```swift
import CompoundFileReader

let file = try CompoundFile(contentsOf: URL(fileURLWithPath: "<path-to-file>"))

// Find a stream by name, or by path. Names are matched exactly, or failing that ignoring case.
if let stream = file.rootStorage["WordDocument"] {
    let data = try stream.readData()

    // Read part of a stream, or into your own buffer with read(into:offset:).
    let header = try stream.readData(offset: 0, count: 32)
}
let name = try file.storage(atPath: "__recip_version1.0_#00000000/__substg1.0_3001001F")?.readData()

// List a storage's children, in directory order or by name.
for child in file.rootStorage.orderedChildren {
    print(child.name, child.isStream ? child.count : 0)
}

print(file.rootStorage)
```

A `CompoundFile` never changes after it is opened, so it and its storages can be used from several threads at once.

## Damaged files

Opening is lenient about defects in the chains that describe a file. Each one is recorded in `warnings`. Reading a stream is strict: it throws a `CompoundFileError` that says what is wrong, such as `chainTooShort` or `cycleInChain`.

```swift
let file = try CompoundFile(data: data)
for warning in file.validate() {
    print(warning) // "The stream of entry 6 can't be read: cycleInChain(sector: 0)."
}
```

## Low-level access

Every structure in the file can be read as stored:

- the header (`header`), and the sectors of the FAT, DIFAT, Mini FAT, directory and mini stream (`fatSectorLocations` and so on);
- the FAT and Mini FAT (`fat`, `fatEntry(_:)`, `miniFAT`, `miniFATEntry(_:)`), and the sectors the FAT marks free (`freeSectorLocations`);
- every directory entry, including unallocated entries and entries that are not in the directory tree (`directoryEntries`, `directoryEntry(_:)`, `getStorage(entryID:)`, `isReachable(entryID:)`);
- raw sectors and mini sectors (`readSector(_:)`, `readMiniSector(_:)`), and the chain of any stream (`sectorChain()`).

## Migrating from 1.x

- `CompoundFile.rootStorage` is now read-only. To pass it `inout`, copy it first: `var storage = file.rootStorage`.
- Prefer `storage[name]` to `storage.children[name]`: it finds one child without building a dictionary of them all.
- Prefer `readData()` to `data`, which returns empty data when a stream can't be read.
- `CompoundFileObjectType.unknownOrAllocated` is now `unknownOrUnallocated`.
