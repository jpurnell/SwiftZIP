import Foundation
import Testing
@testable import SwiftZIP

@Suite("ZIPArchive")
struct ZIPArchiveTests {
    private func contents(_ data: Data, limits: ZIPLimits = .default) async throws -> [Data] {
        let archive = try await ZIPArchive(source: ZIPDataSource(data), limits: limits)
        var all: [Data] = []
        for entry in archive.entries { all.append(try await collect(archive.body(of: entry))) }
        return all
    }

    @Test("Pipe-written archives open", arguments: ZIPStreamReaderTests.pipes)
    func pipeArchives(name: String) async throws {
        let all = try await contents(try fixtureData(name, in: "streaming"))
        #expect(all.first == (try fixtureData("a.txt", in: "streaming")))
    }

    @Test("A large entry arrives in pieces no larger than one pass")
    func pieces() async throws {
        let original = Data(count: 3_000_000)
        let data = try ZIPWriter.write(entries: [
            ZIPEntry(path: "zeros", data: original, method: .deflated)])
        let archive = try await ZIPArchive(source: ZIPDataSource(data))
        var total = 0
        var largest = 0
        for try await piece in archive.body(of: try #require(archive.entries.first)) {
            total += piece.count
            largest = max(largest, piece.count)
        }
        #expect(total == original.count)
        #expect(largest <= 256 * 1024)
    }

    @Test("Limits, truncation and damage are reported")
    func hostile() async throws {
        let data = try ZIPWriter.write(entries: [
            ZIPEntry(path: "a", data: Data(repeating: 1, count: 5000), method: .deflated),
            ZIPEntry(path: "b", data: Data("bee".utf8)),
        ])
        await #expect(throws: ZIPError.self) {
            _ = try await contents(data, limits: ZIPLimits(maxEntryCount: 1))
        }
        await #expect(throws: ZIPError.self) {
            _ = try await contents(data, limits: ZIPLimits(maxEntryUncompressedSize: 100))
        }
        for length in 0..<data.count {
            await #expect(throws: ZIPError.self, "length \(length)") {
                _ = try await contents(data.prefix(length))
            }
        }
        var damaged = [UInt8](data)
        let at = try #require(data.range(of: Data("bee".utf8))).lowerBound
        damaged[at] ^= 1
        await #expect(throws: ZIPError.self) { _ = try await contents(Data(damaged)) }
    }
}
