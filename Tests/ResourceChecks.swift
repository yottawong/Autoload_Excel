import Foundation
import AppKit
import CryptoKit

@main
struct ResourceChecks {
    static func main() throws {
        let url = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("chunks.csv")
        let data = Data(repeating: 65, count: 1024 * 1024)
        try data.write(to: url)
        var checks = 0
        let cancelled = FileStability.fingerprint(path: url.path) {
            checks += 1
            return checks == 3
        }
        precondition(cancelled == nil && checks == 3)
        precondition(FileStability.fingerprint(path: url.path)?.sha256 == SHA256.hash(data: data))
        print("✅ PASS: In-flight hash canceled between chunks and fresh hash verified")

        let bridge = ExcelBridge()
        let paths = ["/private/tmp/a.csv", "/Users/test/报表.xlsx", "/a/b.csv", "/c/b.csv"]
        let list = NSAppleEventDescriptor.list()
        precondition(bridge.closedPaths(paths, snapshot: list) == Set(paths))
        list.insert(NSAppleEventDescriptor(string: "/tmp/A.csv"), at: 1)
        list.insert(NSAppleEventDescriptor(string: "cloud:报表.xlsx"), at: 2)
        list.insert(NSAppleEventDescriptor(string: "/a/b.csv"), at: 3)
        precondition(bridge.closedPaths(paths, snapshot: list) == ["/c/b.csv"])
        list.insert(NSAppleEventDescriptor(string: ""), at: 4)
        precondition(bridge.closedPaths(paths, snapshot: list).isEmpty)
        precondition(bridge.closedPaths(paths, snapshot: NSAppleEventDescriptor.null()).isEmpty)
        print("✅ PASS: Batched workbook matching and incomplete replies handled safely")
    }
}
