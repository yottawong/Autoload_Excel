import Foundation
import CryptoKit
import Darwin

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
    static func isStructurallyComplete(path: String) -> Bool {
        guard let st = quickStat(path: path) else { return false }
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()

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

    /// O(1) I/O ZIP completeness check: reads 4 header bytes + up to 65,557 tail bytes.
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

        // 2. Scan backwards in the tail for EOCD signature PK\x05\x06 (0x50 0x4B 0x05 0x06)
        //    Max ZIP comment length is 65535 + 22 bytes EOCD record = 65557 bytes.
        let tailLen = min(fileSize, UInt64(65557))
        let tailOffset = fileSize - tailLen
        do {
            try fh.seek(toOffset: tailOffset)
        } catch {
            return false
        }
        guard let tail = try? fh.read(upToCount: Int(tailLen)), tail.count >= 22 else { return false }

        let bytes = [UInt8](tail)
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

    /// Computes streaming SHA-256 using Apple CryptoKit with a fixed 64 KB buffer.
    static func sha256(path: String) -> String? {
        guard let fh = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? fh.close() }

        var hasher = SHA256()
        let chunkSize = 64 * 1024
        var failed = false
        while true {
            let done: Bool = autoreleasepool {
                do {
                    guard let chunk = try fh.read(upToCount: chunkSize), !chunk.isEmpty else {
                        return true // EOF reached cleanly
                    }
                    hasher.update(data: chunk)
                    return false
                } catch {
                    failed = true
                    return true
                }
            }
            if failed { return nil }
            if done { break }
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Computes full fingerprint (quick stat + streaming SHA-256).
    static func fingerprint(path: String) -> FileFingerprint? {
        guard let st = quickStat(path: path) else { return nil }
        let hash = sha256(path: path)
        return FileFingerprint(
            size: st.size,
            mtimeNanoseconds: st.mtimeNanoseconds,
            inode: st.inode,
            sha256: hash
        )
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
