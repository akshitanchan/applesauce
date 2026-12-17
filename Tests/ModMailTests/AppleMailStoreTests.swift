import AppleSauceCore
import Foundation
import Testing

@testable import ModMail

@Suite struct AppleMailStoreTests {
    func folder(_ names: [String], index: [String] = []) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(
            "applesauce-root-\(UUID().uuidString)", isDirectory: true)
        for name in names {
            try FileManager.default.createDirectory(
                at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        for name in index {
            let data = root.appendingPathComponent("\(name)/MailData")
            try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
            try Data().write(to: data.appendingPathComponent("Envelope Index"))
        }
        return root
    }

    @Test func picksTheHighestVersionWithAnIndex() throws {
        let root = try folder(["V9", "V10", "V11", "Other", "V2x"], index: ["V9", "V10"])
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try AppleMailStore.latestVersionFolder(in: root).lastPathComponent == "V10")
    }

    @Test func versionsCompareAsNumbers() throws {
        let root = try folder(["V9", "V10"], index: ["V9", "V10"])
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(try AppleMailStore.latestVersionFolder(in: root).lastPathComponent == "V10")
    }

    @Test func missingFolderOrIndexIsAClearError() throws {
        let none = FileManager.default.temporaryDirectory.appendingPathComponent("applesauce-no-\(UUID())")
        do {
            _ = try AppleMailStore.latestVersionFolder(in: none)
            Issue.record("expected an error")
        } catch let error as ToolError {
            #expect(error.code == .permissionDenied)
            #expect(error.fix == Permission.fullDiskAccess.fix(for: .denied))
        }
        let empty = try folder(["V10"])
        defer { try? FileManager.default.removeItem(at: empty) }
        do {
            _ = try AppleMailStore.latestVersionFolder(in: empty)
            Issue.record("expected an error")
        } catch let error as ToolError {
            #expect(error.code == .notFound)
        }
    }

    @Test func fullDiskAccessIsFalseWhenTheFolderCannotBeListed() {
        let none = FileManager.default.temporaryDirectory.appendingPathComponent("applesauce-no-\(UUID())")
        #expect(AppleMailStore(mailRoot: none).hasFullDiskAccess() == false)
    }

    // MARK: waiting for Mail

    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int {
            lock.lock()
            defer { lock.unlock() }
            value += 1
            return value
        }
    }

    @Test func waitUntilStopsWhenTheProbeSaysTrue() async throws {
        let counter = Counter()
        let answered = try await AppleMailStore.waitUntil(seconds: 5, interval: 0.01) { counter.next() >= 3 }
        #expect(answered && counter.next() == 4)
    }

    @Test func waitUntilGivesUpAfterTheLimit() async throws {
        // Counts probes, not wall-clock time: a busy CI runner can sleep longer than asked.
        let counter = Counter()
        let answered = try await AppleMailStore.waitUntil(seconds: 0.2, interval: 0.05) {
            _ = counter.next()
            return false
        }
        #expect(answered == false)
        let probes = counter.next() - 1
        #expect(probes >= 2 && probes <= 5)
    }

    @Test func waitUntilPassesOnAnErrorFromTheProbe() async {
        do {
            _ = try await AppleMailStore.waitUntil(seconds: 5, interval: 0.01) {
                throw ToolError.macOSOnly
            }
            Issue.record("expected an error")
        } catch let error as ToolError {
            #expect(error == ToolError.macOSOnly)
        } catch {
            Issue.record("wrong error")
        }
    }
}
