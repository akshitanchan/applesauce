import AppleSauceCore
import Foundation
import MCP
import Testing

@testable import ModMail

/// A Mail that a tool starts is recorded, so `quit_app` may quit it later. A Mail that was open is not.
@Suite struct MailLaunchTests {
    func store(running: Bool) -> FakeMailStore {
        var state = FakeMailStore.State()
        state.running = running
        state.refs = ["10": MessageRef(id: "10", accountId: "ACC1", mailbox: "INBOX")]
        return FakeMailStore(state)
    }

    @Test func flagMessageWithMailClosedRecordsMail() async throws {
        let launches = AppLaunches()
        let fake = store(running: false)
        _ = try await MailModule(store: fake, launches: launches)
            .call("flag_message", Arguments(["ids": ["10"], "flagged": true]))
        #expect(fake.read(\.launches) == 1)
        #expect(launches.contains(pid: 4242, bundleID: "com.apple.mail"))
        #expect(launches.all.map(\.name) == ["Mail"])
    }

    @Test func flagMessageWithMailOpenRecordsNothing() async throws {
        let launches = AppLaunches()
        let fake = store(running: true)
        _ = try await MailModule(store: fake, launches: launches)
            .call("flag_message", Arguments(["ids": ["10"], "flagged": true]))
        #expect(fake.read(\.launches) == 0)
        #expect(launches.count == 0)
    }
}
