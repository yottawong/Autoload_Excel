import Foundation
import CryptoKit
import Darwin

struct FileFingerprint: Sendable {
    let stat: FileStability.QuickStat
    let sha256: SHA256.Digest
}

/// Zero-bloat file stat, structural integrity verification, and hardware-accelerated hashing.
enum FileStability {
    struct QuickStat: Equatable, Sendable {
        let size: UInt64
        let mtimeNanoseconds: Int64
        let inode: UInt64
    }

    /// Fast POSIX stat() returning exact nanosecond mtime, file size, and inode without opening the file.
    static func quickStat(path: String) -> QuickStat? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        // Only regular files
        guard (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        let mtimeNs = Int64(st.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(st.st_mtimespec.tv_nsec)
        return QuickStat(
            size: UInt64(max(0, st.st_size)),
            mtimeNanoseconds: mtimeNs,
            inode: UInt64(st.st_ino)
        )
    }

    /// Verifies that the file is structurally complete (not mid-write/truncated).
    /// - For ZIP-based Excel formats (.xlsx/.xlsm/.xlsb/.xltx/.xltm/.ods):
    ///   Checks PK\x03\x04 local header AND scans the tail (<= 65557 bytes) for a valid
    ///   End-Of-Central-Directory (EOCD, PK\x05\x06) whose comment length matches EOF exactly.
    /// - For legacy OLE2 (.xls): checks OLE2 magic header and minimum sector size (512 bytes).
    /// - For text formats (.csv/.tsv): accepts any non-empty readable file (or empty if intentional after quiescence).
    static func isStructurallyComplete(path: String, ext: String, stat st: QuickStat) -> Bool {
        if AppConfig.zipBasedExtensions.contains(ext) {
            return isValidCompleteZip(path: path, fileSize: st.size)
        }

        if ext == "xls" {
            // Note: some tools save CSV/HTML/XML with .xls extension, or OLE2 binary (>= 512 bytes)
            guard st.size > 0 else { return false }
            guard let fh = FileHandle(forReadingAtPath: path) else { return false }
            defer { try? fh.close() }
            guard let head = try? fh.read(upToCount: 8), !head.isEmpty else { return false }
            let oleMagic: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]
            if head.count == 8 && Array(head) == oleMagic {
                return st.size >= 512
            }
            // Non-OLE2 .xls (e.g. SpreadsheetML XML or tab text) — allow if non-empty
            return true
        }

        // CSV / TSV or other formats: file exists and is readable
        return FileManager.default.isReadableFile(atPath: path)
    }

    /// Read 4 header bytes and 22 footer bytes, falling back to a bounded scan for ZIP comments.
    private static func isValidCompleteZip(path: String, fileSize: UInt64) -> Bool {
        // Minimum valid ZIP (empty archive) is 22 bytes; real .xlsx is always > 100 bytes
        guard fileSize >= 22 else { return false }
        guard let fh = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? fh.close() }

        // 1. Check local file header signature: PK\x03\x04 (0x50 0x4B 0x03 0x04)
        //    (or PK\x05\x06 for empty zip)
        guard let header = try? fh.read(upToCount: 4), header.count == 4 else { return false }
        let validHeader =
            (header[0] == 0x50 && header[1] == 0x4B && header[2] == 0x03 && header[3] == 0x04) ||
            (header[0] == 0x50 && header[1] == 0x4B && header[2] == 0x05 && header[3] == 0x06)
        guard validHeader else { return false }

        // Most spreadsheets have no ZIP comment. Try the final record before reading 64 KiB.
        guard (try? fh.seek(toOffset: fileSize - 22)) != nil,
              let record = try? fh.read(upToCount: 22), record.count == 22 else { return false }
        if hasValidEOCD(record, fileSize: fileSize) { return true }
        if fileSize == 22 { return false }

        // 2. Scan backwards in the tail for EOCD signature PK\x05\x06 (0x50 0x4B 0x05 0x06)
        //    Max ZIP comment length is 65535 + 22 bytes EOCD record = 65557 bytes.
        let tailLen = min(fileSize, UInt64(65557))
        let tailOffset = fileSize - tailLen
        do {
            try fh.seek(toOffset: tailOffset)
        } catch {
            return false
        }
        guard let tail = try? fh.read(upToCount: Int(tailLen)), tail.count == Int(tailLen) else { return false }
        return hasValidEOCD(tail, fileSize: fileSize)
    }

    private static func hasValidEOCD(_ tail: Data, fileSize: UInt64) -> Bool {
        tail.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            let count = bytes.count
            var i = count - 22
            while i >= 0 {
                if bytes[i] == 0x50 && bytes[i + 1] == 0x4B && bytes[i + 2] == 0x05 && bytes[i + 3] == 0x06 {
                    // Comment length is uint16 little-endian at offset +20
                    let commentLen = Int(bytes[i + 20]) | (Int(bytes[i + 21]) << 8)
                    if i + 22 + commentLen == count {
                        // Validate central directory offset fits within file (unless ZIP64 0xFFFFFFFF)
                        let cdOffset =
                            UInt32(bytes[i + 16]) |
                            (UInt32(bytes[i + 17]) << 8) |
                            (UInt32(bytes[i + 18]) << 16) |
                            (UInt32(bytes[i + 19]) << 24)
                        if cdOffset == 0xFFFF_FFFF || UInt64(cdOffset) < fileSize {
                            return true
                        }
                    }
                }
                i -= 1
            }
            return false
        }
    }

    /// Reuse one buffer throughout the read and keep the binary digest for comparisons.
    static func fingerprint(
        path: String, expected: QuickStat? = nil, isCancelled: () -> Bool = { false }
    ) -> FileFingerprint? {
        guard let st = expected ?? quickStat(path: path) else { return nil }
        let fd = open(path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var hasher = SHA256()
        // Limit the read to the snapshot size, even if the writer keeps appending.
        var remaining = Int(st.size)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: min(remaining, 64 * 1024), alignment: 16)
        defer { buffer.deallocate() }
        while remaining > 0 {
            guard !isCancelled() else { return nil }
            let n = read(fd, buffer.baseAddress, min(remaining, buffer.count))
            if n == 0 { return nil } // Truncated during the read.
            if n < 0 {
                if errno == EINTR { continue }
                return nil
            }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[..<n]))
            remaining -= n
        }
        guard quickStat(path: path) == st else { return nil }
        return FileFingerprint(stat: st, sha256: hasher.finalize())
    }

    /// Current process physical memory footprint in MB (matches macOS Activity Monitor).
    static func currentMemoryMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size) / 4
        let kerr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return 0.0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }
}
