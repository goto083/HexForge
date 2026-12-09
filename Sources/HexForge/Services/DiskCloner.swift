import Foundation

/// Copies a source (regular file or raw device) to a destination byte for byte,
/// in fixed-size blocks, with progress reporting and cancellation.
///
/// `clone(from:to:options:progress:log:)` is blocking and should be run on a
/// background queue; `cancel()` is safe to call from any thread.
final class DiskCloner {

    struct Options {
        /// Block size in bytes. Rounded up to at least one sector.
        var blockSize: Int = 1 << 20      // 1 MiB
        /// Re-read both sides afterwards and compare.
        var verify: Bool = false
        /// Logical sector size used for ranges, offsets and bad-sector handling.
        var sectorSize: Int = 512
        /// When true the whole medium is copied and the start/count fields are
        /// ignored (matches WinHex's "copy entire storage medium").
        var wholeMedia: Bool = true
        /// First source sector (ignored when `wholeMedia`).
        var startSector: Int64 = 0
        /// First destination sector.
        var targetSector: Int64 = 0
        /// Number of sectors to copy (ignored when `wholeMedia`).
        var sectorCount: Int64 = 0
        /// Copy from the end of the range towards the front.
        var reverse: Bool = false
        /// Overlap reading block N+1 with writing block N.
        var simultaneousIO: Bool = false
        /// Extra sectors skipped after an unreadable one (0 = keep going).
        var skipBadSectors: Int = 0
        /// Bytes written for an unreadable sector; nil aborts on the first one.
        var badSectorFill: [UInt8]? = nil
        /// Suppress per-sector bad-sector log lines.
        var quiet: Bool = true
    }

    enum CloneError: LocalizedError {
        case sameSourceAndDestination
        case sourceUnreadable(String)
        case destinationUnwritable(String)
        case cancelled
        case verifyMismatch(offset: Int64)
        case nothingToCopy
        case badSector(offset: Int64)

        var errorDescription: String? {
            switch self {
            case .sameSourceAndDestination:
                return L.t("Source and destination are the same.")
            case .sourceUnreadable(let path):
                return L.f("Cannot read source: %@", path)
            case .destinationUnwritable(let path):
                return L.f("Cannot write destination: %@", path)
            case .cancelled:
                return L.t("Clone cancelled.")
            case .verifyMismatch(let offset):
                return L.f("Verification failed at offset 0x%@.", String(offset, radix: 16).uppercased())
            case .nothingToCopy:
                return L.t("Nothing to copy for the selected range.")
            case .badSector(let offset):
                return L.f("Unreadable sector at 0x%@ and no fill pattern is configured.",
                           String(offset, radix: 16).uppercased())
            }
        }
    }

    private let lock = NSLock()
    private var stopped = false
    private var badSectorCount = 0

    func cancel() { lock.lock(); stopped = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    /// - Parameter progress: called with `(bytesDone, totalBytes)`; `totalBytes`
    ///   is the size of the selected range.
    /// - Parameter log: optional human-readable log (bad sectors, mode changes).
    func clone(from source: URL,
               to destination: URL,
               options: Options,
               progress: (Int64, Int64) -> Void,
               log: ((String) -> Void)? = nil) throws {

        if source.standardizedFileURL == destination.standardizedFileURL {
            throw CloneError.sameSourceAndDestination
        }

        guard let sourceHandle = FileHandle(forReadingAtPath: source.path) else {
            throw CloneError.sourceUnreadable(source.path)
        }
        defer { try? sourceHandle.close() }

        let fm = FileManager.default
        if !fm.fileExists(atPath: destination.path) {
            _ = fm.createFile(atPath: destination.path, contents: nil)
        }
        guard let destHandle = FileHandle(forWritingAtPath: destination.path) else {
            throw CloneError.destinationUnwritable(destination.path)
        }
        defer { try? destHandle.close() }

        let sector = max(512, options.sectorSize)
        let destStart = max(0, options.targetSector) * Int64(sector)
        let destIsRegular = (try? destination.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
        if destIsRegular && destStart == 0 {
            try destHandle.truncate(atOffset: 0)
        }

        let sourceSize = Self.size(of: source)
        let byteStart: Int64 = options.wholeMedia ? 0 : max(0, options.startSector) * Int64(sector)
        var copyBytes: Int64
        if options.wholeMedia {
            guard sourceSize > byteStart else { throw CloneError.nothingToCopy }
            copyBytes = sourceSize - byteStart
        } else {
            copyBytes = max(0, options.sectorCount) * Int64(sector)
            if sourceSize > 0 {
                copyBytes = min(copyBytes, max(0, sourceSize - byteStart))
            }
        }
        guard copyBytes > 0 else { throw CloneError.nothingToCopy }

        let block = max(sector, options.blockSize)
        var copied: Int64 = 0
        progress(0, copyBytes)

        if options.reverse {
            var cursor = byteStart + copyBytes
            while cursor > byteStart {
                if isCancelled { throw CloneError.cancelled }
                let length = Int(min(Int64(block), cursor - byteStart))
                let offset = cursor - Int64(length)
                try sourceHandle.seek(toOffset: UInt64(offset))
                let data = try Self.readFully(sourceHandle, upTo: length)
                if data.isEmpty { break }
                try write(data, at: destStart + (offset - byteStart), handle: destHandle)
                copied += Int64(data.count)
                cursor -= Int64(length)
                progress(copied, copyBytes)
                if data.count < length { break }
            }
        } else if options.simultaneousIO {
            copied += try copyWithPrefetch(sourceHandle: sourceHandle,
                                           destHandle: destHandle,
                                           byteStart: byteStart,
                                           copyBytes: copyBytes,
                                           destStart: destStart,
                                           block: block,
                                           sector: sector,
                                           options: options,
                                           progress: progress,
                                           log: log)
        } else {
            copied += try copySequentially(sourceHandle: sourceHandle,
                                           destHandle: destHandle,
                                           byteStart: byteStart,
                                           copyBytes: copyBytes,
                                           destStart: destStart,
                                           block: block,
                                           sector: sector,
                                           options: options,
                                           progress: progress,
                                           log: log)
        }

        try destHandle.synchronize()

        // Verification compares the copied span. Skip it when bad sectors were
        // skipped, because the destination then intentionally has gaps.
        if options.verify && badSectorCount == 0 {
            try verifyRange(source: source,
                            destination: destination,
                            sourceStart: byteStart,
                            destStart: destStart,
                            length: copied,
                            blockSize: block,
                            progress: progress)
        }
    }

    // MARK: - Copy loops

    private func copySequentially(sourceHandle: FileHandle,
                                  destHandle: FileHandle,
                                  byteStart: Int64,
                                  copyBytes: Int64,
                                  destStart: Int64,
                                  block: Int,
                                  sector: Int,
                                  options: Options,
                                  progress: (Int64, Int64) -> Void,
                                  log: ((String) -> Void)?) throws -> Int64 {

        var cursor = byteStart
        let end = byteStart + copyBytes
        var copied: Int64 = 0

        while cursor < end {
            if isCancelled { throw CloneError.cancelled }
            let length = Int(min(Int64(block), end - cursor))
            let result = try readBlock(offset: cursor, length: length, handle: sourceHandle,
                                       sector: sector, options: options, log: log)
            if result.data.isEmpty { break }
            try write(result.data, at: destStart + (cursor - byteStart), handle: destHandle)
            copied += Int64(result.data.count)
            cursor = result.nextOffset
            progress(copied, copyBytes)
            if result.data.count < length { break }
        }
        return copied
    }

    private func copyWithPrefetch(sourceHandle: FileHandle,
                                  destHandle: FileHandle,
                                  byteStart: Int64,
                                  copyBytes: Int64,
                                  destStart: Int64,
                                  block: Int,
                                  sector: Int,
                                  options: Options,
                                  progress: (Int64, Int64) -> Void,
                                  log: ((String) -> Void)?) throws -> Int64 {

        var cursor = byteStart
        let end = byteStart + copyBytes
        var copied: Int64 = 0
        var usePrefetch = true
        let prefetch = Prefetch(handle: sourceHandle)

        let firstLength = Int(min(Int64(block), end - cursor))
        if firstLength > 0 { prefetch.start(offset: cursor, length: firstLength) }

        while cursor < end {
            if isCancelled { throw CloneError.cancelled }
            let length = Int(min(Int64(block), end - cursor))

            var prefetched: (data: Data?, error: Error?) = (nil, nil)
            if usePrefetch {
                prefetched = prefetch.take()
                let nextOffset = cursor + Int64(length)
                if nextOffset < end && prefetched.error == nil {
                    // Read the next block while this one is written below.
                    prefetch.start(offset: nextOffset,
                                   length: Int(min(Int64(block), end - nextOffset)))
                } else {
                    usePrefetch = false
                }
            }

            if let data = prefetched.data, prefetched.error == nil {
                try write(data, at: destStart + (cursor - byteStart), handle: destHandle)
                copied += Int64(data.count)
                cursor += Int64(length)
                progress(copied, copyBytes)
                if data.count < length { break }
            } else {
                // A read failed: retry this block sector by sector.
                let result = try readBlock(offset: cursor, length: length, handle: sourceHandle,
                                           sector: sector, options: options, log: log)
                if result.data.isEmpty { break }
                try write(result.data, at: destStart + (cursor - byteStart), handle: destHandle)
                copied += Int64(result.data.count)
                cursor = result.nextOffset
                progress(copied, copyBytes)
                if result.data.count < length { break }
            }
        }
        return copied
    }

    // MARK: - Block reading with bad-sector handling

    private func readBlock(offset: Int64,
                           length: Int,
                           handle: FileHandle,
                           sector: Int,
                           options: Options,
                           log: ((String) -> Void)?) throws -> (data: Data, nextOffset: Int64) {
        do {
            try handle.seek(toOffset: UInt64(offset))
            let data = try Self.readFully(handle, upTo: length)
            return (data, offset + Int64(length))
        } catch {
            guard options.badSectorFill != nil || options.skipBadSectors > 0 else {
                throw error
            }
            log?(L.f("Read error at 0x%@ — switching to sector mode.",
                     String(offset, radix: 16).uppercased()))

            var out = Data()
            var cursor = offset
            let sectors = max(1, length / sector)
            for _ in 0..<sectors {
                if isCancelled { throw CloneError.cancelled }
                do {
                    try handle.seek(toOffset: UInt64(cursor))
                    out.append(try Self.readFully(handle, upTo: sector))
                    cursor += Int64(sector)
                } catch {
                    lock.lock(); badSectorCount += 1; lock.unlock()
                    if !options.quiet {
                        log?(L.f("Bad sector at 0x%@.", String(cursor, radix: 16).uppercased()))
                    }
                    let fill = options.badSectorFill ?? [0x00]
                    out.append(Self.fill(fill, to: sector))
                    cursor += Int64(sector) * Int64(1 + max(0, options.skipBadSectors))
                }
            }
            return (out, cursor)
        }
    }

    // MARK: - Verification

    private func verifyRange(source: URL,
                             destination: URL,
                             sourceStart: Int64,
                             destStart: Int64,
                             length: Int64,
                             blockSize: Int,
                             progress: (Int64, Int64) -> Void) throws {
        guard length > 0 else { return }
        guard let sourceHandle = FileHandle(forReadingAtPath: source.path),
              let destHandle = FileHandle(forReadingAtPath: destination.path) else {
            throw CloneError.sourceUnreadable(source.path)
        }
        defer { try? sourceHandle.close(); try? destHandle.close() }

        var offset: Int64 = 0
        progress(0, length)
        while offset < length {
            if isCancelled { throw CloneError.cancelled }
            let count = Int(min(Int64(blockSize), length - offset))
            try sourceHandle.seek(toOffset: UInt64(sourceStart + offset))
            try destHandle.seek(toOffset: UInt64(destStart + offset))
            let a = try Self.readFully(sourceHandle, upTo: count)
            let b = try Self.readFully(destHandle, upTo: count)
            if a != b {
                throw CloneError.verifyMismatch(offset: sourceStart + offset)
            }
            offset += Int64(count)
            progress(offset, length)
        }
    }

    // MARK: - Helpers

    private func write(_ data: Data, at position: Int64, handle: FileHandle) throws {
        guard !data.isEmpty else { return }
        try handle.seek(toOffset: UInt64(max(0, position)))
        try handle.write(contentsOf: data)
    }

    /// Repeats `pattern` until `size` bytes are produced.
    static func fill(_ pattern: [UInt8], to size: Int) -> Data {
        guard size > 0 else { return Data() }
        guard !pattern.isEmpty else { return Data(repeating: 0, count: size) }
        var out = Data(capacity: size)
        while out.count < size {
            out.append(contentsOf: pattern.prefix(size - out.count))
        }
        return out
    }

    /// Reads up to `count` bytes, looping until the requested amount is available
    /// or EOF is reached. Raw devices frequently return short reads, which would
    /// otherwise desynchronise block-aligned comparisons.
    static func readFully(_ handle: FileHandle, upTo count: Int) throws -> Data {
        var out = Data()
        while out.count < count {
            let chunk = try handle.read(upToCount: count - out.count) ?? Data()
            if chunk.isEmpty { break }
            out.append(chunk)
        }
        return out
    }

    /// Byte size of a path, or 0 when it cannot be determined.
    static func size(of url: URL) -> Int64 {
        if let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
           let size = values.fileSize, size > 0 {
            return Int64(size)
        }
        // Fall back to lseek (covers raw devices that report no size via stat).
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return 0 }
        defer { close(fd) }
        let end = lseek(fd, 0, SEEK_END)
        _ = lseek(fd, 0, SEEK_SET)
        return end > 0 ? Int64(end) : 0
    }

    /// One-block lookahead so reading block N+1 overlaps writing block N.
    /// Only used for forward copies; the semaphore orders the two threads.
    private final class Prefetch {
        private let queue = DispatchQueue(label: "hexforge.clone.prefetch")
        private let semaphore = DispatchSemaphore(value: 0)
        private let handle: FileHandle
        private var result: (data: Data?, error: Error?)?

        init(handle: FileHandle) { self.handle = handle }

        func start(offset: Int64, length: Int) {
            queue.async { [self] in
                do {
                    try handle.seek(toOffset: UInt64(offset))
                    result = (try DiskCloner.readFully(handle, upTo: length), nil)
                } catch {
                    result = (nil, error)
                }
                semaphore.signal()
            }
        }

        func take() -> (data: Data?, error: Error?) {
            semaphore.wait()
            let value = result ?? (nil, CloneError.cancelled)
            result = nil
            return value
        }
    }
}
