import AppleSauceCore
import Foundation
import Testing

@testable import ModActivity

@Suite struct ActivityParserTests {
    // MARK: nettop

    @Test func nettopSamplesSplitAtTheHeader() {
        let samples = NettopParser.samples(Fixtures.nettop)
        #expect(samples.count == 2)
        #expect(samples[0][420] == NetworkCounters(bytesIn: 15_143_586, bytesOut: 3_774_075))
        #expect(samples[1][420] == NetworkCounters(bytesIn: 15_149_304, bytesOut: 3_774_891))
    }

    @Test func nettopNamesWithDotsAndSpacesGiveThePid() {
        let samples = NettopParser.samples(Fixtures.nettop)
        #expect(samples[0][9299]?.bytesIn == 588_518)  // 2.1.346.9299
        #expect(samples[0][8574]?.bytesOut == 122_364)  // Slack Helper.8574
    }

    @Test func nettopRatesUseTheSecondSampleMinusTheFirst() {
        let rates = NettopParser.rates(Fixtures.nettop, seconds: 2)
        #expect(rates[420]?.bytesIn == Double(15_149_304 - 15_143_586) / 2)
        #expect(rates[420]?.bytesOut == Double(3_774_891 - 3_774_075) / 2)
        #expect(rates[1]?.bytesIn == 0)
        #expect(rates[8574]?.bytesIn == 0)
        // NewProc is only in the last sample. It has no base, so it has no rate.
        #expect(rates[9999] == nil)
    }

    @Test func nettopWithOneSampleOrJunkGivesNoRates() {
        #expect(NettopParser.rates(",bytes_in,bytes_out,\nlaunchd.1,0,0,\n", seconds: 1).isEmpty)
        #expect(NettopParser.rates("", seconds: 1).isEmpty)
        #expect(NettopParser.rates("not csv at all", seconds: 1).isEmpty)
    }

    // MARK: lsof

    @Test func lsofFilesKeepNamesWithSpaces() {
        let result = LsofParser.files(Fixtures.lsofFiles, limit: 200)
        #expect(result.files.count == 5)
        #expect(!result.truncated)
        #expect(result.files[0] == OpenFile(descriptor: "cwd", type: "DIR", name: "/private/tmp/scratch dir"))
        #expect(result.files[3].descriptor == "0r")
    }

    @Test func lsofFilesStopAtTheLimit() {
        let result = LsofParser.files(Fixtures.lsofFiles, limit: 2)
        #expect(result.files.count == 2)
        #expect(result.truncated)
    }

    @Test func lsofKeepsEntriesWithoutSizeColumns() {
        let text = "claude  42905 aki    3u  KQUEUE count=0,state=0xa\n"
        let result = LsofParser.files(text, limit: 10)
        #expect(result.files == [OpenFile(descriptor: "3u", type: "KQUEUE", name: "count=0,state=0xa")])
    }

    @Test func lsofSocketsReadStateAndAddress() {
        let sockets = LsofParser.sockets(Fixtures.lsofSockets)
        #expect(sockets.count == 2)
        #expect(sockets[0].proto == "TCP")
        #expect(sockets[0].address == "192.168.0.185:58028->160.79.104.10:443")
        #expect(sockets[0].state == "ESTABLISHED")
        #expect(sockets[1].state == "LISTEN")
        #expect(sockets[1].pid == 42905)
    }

    @Test func lsofListeningRowsCarryTheCommand() {
        let sockets = LsofParser.sockets(Fixtures.lsofListening)
        #expect(sockets.count == 4)
        #expect(sockets.map(\.command).contains("tunnel-cl"))
        #expect(sockets.allSatisfy { $0.state == "LISTEN" })
    }

    @Test func lsofFilesIgnoreOtherLines() {
        #expect(
            LsofParser.files(
                "lsof: WARNING: can't stat() hfs file system\n  Output information may be incomplete.\n", limit: 5
            ).files.isEmpty)
        #expect(LsofParser.sockets("").isEmpty)
    }

    // MARK: pmset

    @Test func pmsetSchedReadsScheduledEvents() {
        let zone = TimeZone(identifier: "Europe/Berlin")!
        let events = PmsetParser.events(Fixtures.pmsetSched, timeZone: zone)
        #expect(events.count == 2)
        #expect(events[0].kind == "wake")
        #expect(events[0].owner == "com.apple.alarm.user-invisible-com.apple.calaccessd.alarmEngine.alarm.name")
        #expect(events[0].repeating == false)
        #expect(ISODate.string(events[0].date!, timeZone: zone) == "2026-07-03T09:45:00+02:00")
        #expect(ISODate.string(events[1].date!, timeZone: zone) == "2026-07-03T22:45:55+02:00")
    }

    @Test func pmsetSchedReadsRepeatingEventsAsText() {
        let events = PmsetParser.events(Fixtures.pmsetRepeating)
        #expect(events.count == 2)
        #expect(events[0].repeating)
        #expect(events[0].kind == "wakepoweron")
        #expect(events[0].detail == "at 8:00AM weekdays")
        #expect(events[0].date == nil)
        #expect(events[1].repeating == false)
    }

    @Test func pmsetSchedWithNoEventsIsEmpty() {
        #expect(PmsetParser.events("No scheduled events.\n").isEmpty)
        #expect(PmsetParser.events("").isEmpty)
    }

    @Test func pmsetAssertionsKeepOnlyTheOnesThatKeepTheMacAwake() {
        let held = PmsetParser.assertions(Fixtures.pmsetAssertions)
        #expect(held.map(\.pid) == [8831, 8831, 79259])
        #expect(held.map(\.type) == ["PreventUserIdleSystemSleep", "PreventSystemSleep", "NoIdleSleepAssertion"])
        #expect(held[0].process == "caffeinate")
        #expect(held[0].held == "49:13:02")
        #expect(held[0].name == "caffeinate command-line tool")
    }

    // MARK: sample

    @Test func sampleReturnsTheCallTree() {
        let tree = SampleParser.callTree(Fixtures.sample, limit: 150)
        #expect(tree?.lines.count == 4)
        #expect(tree?.lines.first?.contains("Thread_6412331") == true)
        #expect(tree?.truncated == false)
    }

    @Test func sampleCapsTheTree() {
        let tree = SampleParser.callTree(Fixtures.sample, limit: 2)
        #expect(tree?.lines.count == 2)
        #expect(tree?.truncated == true)
    }

    @Test func sampleWithoutACallGraphIsUnavailable() {
        #expect(SampleParser.callTree("sample: process does not exist\n", limit: 150) == nil)
    }

    // MARK: process arguments and environment

    private func procArgs(_ executable: String, _ arguments: [String], _ environment: [String], apple: [String] = [])
        -> Data
    {
        var bytes: [UInt8] = withUnsafeBytes(of: Int32(arguments.count).littleEndian) { Array($0) }
        bytes += Array(executable.utf8) + [0, 0, 0]
        for item in arguments + environment { bytes += Array(item.utf8) + [0] }
        bytes += [0]
        for item in apple { bytes += Array(item.utf8) + [0] }
        return Data(bytes)
    }

    @Test func procArgsSplitArgumentsAndEnvironment() {
        let data = procArgs(
            "/bin/sh", ["sh", "-c", "echo hi"], ["HOME=/Users/aki", "A=b=c"], apple: ["executable_path=/bin/sh"])
        let parsed = ProcArgsParser.parse(data)
        #expect(parsed?.executable == "/bin/sh")
        #expect(parsed?.arguments == ["sh", "-c", "echo hi"])
        #expect(
            parsed?.environment == [
                EnvironmentVariable(name: "HOME", value: "/Users/aki"), EnvironmentVariable(name: "A", value: "b=c"),
            ])
    }

    @Test func procArgsRejectShortOrBrokenData() {
        #expect(ProcArgsParser.parse(Data()) == nil)
        #expect(ProcArgsParser.parse(Data([1, 0])) == nil)
        #expect(ProcArgsParser.parse(Data([0xff, 0xff, 0xff, 0x7f, 0x41, 0])) == nil)
    }

    // MARK: env redaction

    @Test func redactionHidesTheValueOfSecretNamesIgnoringCase() {
        let names = [
            "API_KEY", "github_token", "MY_SECRET", "DB_PASSWORD", "PASSPHRASE", "SSH_AUTH_SOCK", "Cookie",
            "AWS_CREDENTIALS",
        ]
        for name in names { #expect(EnvironmentRedaction.isSecretName(name), "\(name)") }
        for name in ["HOME", "PATH", "LANG", "SHELL"] { #expect(!EnvironmentRedaction.isSecretName(name), "\(name)") }
        let lines = EnvironmentRedaction.lines([
            EnvironmentVariable(name: "HOME", value: "/Users/aki"),
            EnvironmentVariable(name: "API_KEY", value: "abc123"),
        ])
        #expect(lines == ["HOME=/Users/aki", "API_KEY=<redacted>"])
    }

    // MARK: memory pressure

    @Test func pressureLevelsMapToNames() {
        #expect(MemoryPressure.name(level: 1) == "normal")
        #expect(MemoryPressure.name(level: 2) == "warning")
        #expect(MemoryPressure.name(level: 4) == "critical")
        #expect(MemoryPressure.name(level: 3).hasPrefix("unknown"))
    }

    // MARK: commands

    @Test func commandsUseFixedArgumentsAndOnlyFormatThePid() {
        #expect(ExternalCommand.lsofFiles(pid: 42).arguments == ["-p", "42"])
        #expect(ExternalCommand.lsofSockets(pid: 42).arguments == ["-nP", "-i", "-a", "-p", "42"])
        #expect(ExternalCommand.lsofListening.arguments == ["-nP", "-iTCP", "-sTCP:LISTEN"])
        #expect(ExternalCommand.sample(pid: 42).arguments == ["42", "1", "-file", "/dev/stdout"])
        #expect(
            ExternalCommand.nettop(seconds: 1).arguments == [
                "-P", "-L", "2", "-s", "1", "-J", "bytes_in,bytes_out", "-x",
            ])
        #expect(ExternalCommand.nettop(seconds: 0).arguments.contains("1"))
        #expect(ExternalCommand.pmsetSched.arguments == ["-g", "sched"])
        #expect(ExternalCommand.pmsetAssertions.arguments == ["-g", "assertions"])
        for command in [ExternalCommand.nettop(seconds: 3), .lsofFiles(pid: 1), .sample(pid: 1), .pmsetSched] {
            #expect(command.executable.hasPrefix("/"))
            #expect(command.timeout > 0)
        }
    }
}
