import Foundation
import XCTest
@testable import Remux

/// The terminal record and the list kept from a subscription, applied as Herdr's desktop applies each event (app
/// `hc.rs` `EventLines::push`, `apply`), against core 0.1.22's recorded subscription and made-up events.
final class HerdrCoreTerminalsTests: XCTestCase {
    private let decoder = JSONDecoder()

    // MARK: - The record

    func testDecodesTheRecordedSnapshotAndAppliesItsEvents() throws {
        let recording = try CoreRecording.load()
        let server = try CoreRecording.split(recording.server, inChunksOf: recording.server.count)
        let subscribed = try XCTUnwrap(server.frames.first { $0.channel == 0 && String(decoding: $0.payload, as: UTF8.self).contains(#""seq":5"#) })
        let snapshot = try decoder.decode(Reply.self, from: Data(subscribed.payload)).result.snapshot
        XCTAssertEqual(snapshot.seq, 5)
        let terminal = try XCTUnwrap(snapshot.terminals.first)
        XCTAssertEqual(snapshot.terminals.count, 1)
        XCTAssertEqual(terminal.address, "t1")
        XCTAssertEqual(terminal.name, "demo")
        XCTAssertEqual(terminal.labels, [:])
        XCTAssertEqual(terminal.cwd, "/Users/example/remux/.local/herdr-core-study-20261127")
        XCTAssertEqual(terminal.state, "live")
        XCTAssertEqual([terminal.columns, terminal.rows], [60, 12])
        XCTAssertNil(terminal.reason)
        XCTAssertNil(terminal.exitCode)
        XCTAssertNil(terminal.signal)
        XCTAssertNil(terminal.status)
        XCTAssertNil(terminal.statusChanged, "core 0.1.22 writes null for a program that never said")
        XCTAssertEqual(terminal.turn, 0)
        XCTAssertEqual(terminal.title, "")
        XCTAssertEqual(terminal.foreground, .init(name: "bash", cwd: "/Users/example/remux/.local/herdr-core-study-20261127"))

        var reader = HerdrCoreEventReader<HerdrCoreTerminalSnapshot, HerdrCoreEvent>(after: snapshot)
        var terminals = HerdrCoreTerminals(snapshot)
        for frame in server.frames where frame.channel == 3 {
            for notification in try reader.notifications(in: frame.payload, using: decoder) {
                XCTAssertTrue(terminals.apply(notification))
            }
        }
        XCTAssertEqual(terminals["t1"].map { [$0.columns, $0.rows] }, [200, 120])
    }

    /// Core leaves out what it hasn't: a name, a status, a title, a foreground, and a status's empty words.
    /// A machine core added passes on records its own core wrote: what one lacks, or writes as another type, takes its
    /// default, and a record without a state isn't taken for a live one.
    func testAnotherCoresRecordTakesDefaultsForWhatItLacks() throws {
        let record = #"{"address":"rohan/t2","cwd":"/","rows":"tall","title":5,"status":{"app":"claude"}}"#
        let terminal = try decoder.decode(HerdrCoreTerminal.self, from: Data(record.utf8))
        XCTAssertEqual(terminal.address, "rohan/t2")
        XCTAssertEqual(terminal.labels, [:])
        XCTAssertEqual(terminal.state, "")
        XCTAssertFalse(terminal.isLive)
        XCTAssertEqual([terminal.columns, terminal.rows], [0, 0])
        XCTAssertEqual(terminal.title, "")
        XCTAssertEqual(terminal.status, .init(state: "", app: "claude"))
        XCTAssertThrowsError(try decoder.decode(HerdrCoreTerminal.self, from: Data(#"{"cwd":"/","state":"live"}"#.utf8)))
    }

    /// When the status's word last changed comes as core writes it, milliseconds since the epoch; a record without it,
    /// with null, or with another type has none, and decodes otherwise as before.
    func testTheRecordSaysWhenItsStatusWordLastChanged() throws {
        func changed(_ value: String?) throws -> HerdrCoreTerminal {
            try decoder.decode(HerdrCoreTerminal.self, from: Data(Self.record("t1", title: "kept", statusChanged: value).utf8))
        }
        XCTAssertEqual(try changed("1796386821086").statusChanged, Date(timeIntervalSince1970: 1_796_386_821.086))
        for value in [nil, "null", #""soon""#, "-5", "1.5"] {
            let terminal = try changed(value)
            XCTAssertNil(terminal.statusChanged, value ?? "absent")
            XCTAssertEqual(terminal.title, "kept", value ?? "absent")
        }
    }

    /// A record without an address is left out of a snapshot, and the others kept.
    func testASnapshotLeavesOutARecordWithoutAnAddress() throws {
        let records = [Self.record("t1"), #"{"cwd":"/","state":"live"}"#, Self.record("rohan/t3")]
        let snapshot = #"{"seq":5,"terminals":[\#(records.joined(separator: ","))]}"#
        let terminals = try decoder.decode(HerdrCoreTerminalSnapshot.self, from: Data(snapshot.utf8)).terminals
        XCTAssertEqual(terminals.map(\.address), ["t1", "rohan/t3"])
    }

    // MARK: - Events

    func testCreatedJoinsTheEndAndReplacesARecordAtItsAddress() throws {
        var terminals = try Self.terminals()
        XCTAssertTrue(terminals.apply(try Self.event("created", "t4", Self.record("t4", title: "new"))))
        XCTAssertEqual(terminals.all.map(\.address), ["t1", "t2", "t3", "t4"])
        XCTAssertTrue(terminals.apply(try Self.event("created", "t1", Self.record("t1", title: "again"))))
        XCTAssertEqual(terminals.all.map(\.address), ["t1", "t2", "t3", "t4"])
        XCTAssertEqual(terminals["t1"]?.title, "again")
    }

    /// A kept terminal's new shell brings its whole record, in its place: the old program's end goes with it.
    func testRestartedReplacesTheWholeRecordInPlace() throws {
        var terminals = try Self.terminals()
        _ = terminals.apply(try Self.event("lost", "t2", #"{"exit_code":null,"finished_ms":null,"reason":"signaled","signal":9}"#))
        XCTAssertTrue(terminals.apply(try Self.event("restarted", "t2", Self.record("t2", title: "fresh", pid: 77))))
        XCTAssertEqual(terminals.all.map(\.address), ["t1", "t2", "t3"])
        let restarted = try XCTUnwrap(terminals["t2"])
        XCTAssertEqual(restarted.title, "fresh")
        XCTAssertEqual(restarted.pid, 77)
        XCTAssertNil(restarted.reason)
        XCTAssertNil(restarted.signal)
    }

    func testRemovedDropsTheTerminal() throws {
        var terminals = try Self.terminals()
        XCTAssertTrue(terminals.apply(try Self.event("removed", "t2", "{}")))
        XCTAssertEqual(terminals.all.map(\.address), ["t1", "t3"])
    }

    func testFinishedEndsTheTerminalAndDropsWhatRunsInIt() throws {
        var terminals = try Self.terminals()
        XCTAssertTrue(terminals.apply(try Self.event("finished", "t1", #"{"exit_code":2,"finished_ms":5,"reason":"exited","signal":null}"#)))
        let finished = try XCTUnwrap(terminals["t1"])
        XCTAssertEqual(finished.state, "finished")
        XCTAssertEqual(finished.reason, "exited")
        XCTAssertEqual(finished.exitCode, 2)
        XCTAssertNil(finished.signal)
        XCTAssertNil(finished.foreground)
        XCTAssertEqual(finished.title, "t1 title", "the rest of the record stays")
        XCTAssertEqual(terminals.live.map(\.address), ["t2"])
    }

    /// An end written another way, as another core version may write it for a machine core added, still ends the
    /// terminal, as the desktop sets the state whatever the data holds.
    func testAnEndWhoseDataDoesntFitStillEndsTheTerminal() throws {
        var terminals = try Self.terminals()
        XCTAssertTrue(terminals.apply(try Self.event("finished", "t1", #"{"exit_code":"two","reason":"exited"}"#)))
        XCTAssertTrue(terminals.apply(try Self.event("finished", "t2", "null")))
        XCTAssertEqual(terminals["t1"]?.state, "finished")
        XCTAssertEqual(terminals["t1"]?.reason, "exited")
        XCTAssertNil(terminals["t1"]?.exitCode)
        XCTAssertEqual(terminals["t2"]?.state, "finished")
        XCTAssertEqual(terminals.live.map(\.address), [])
    }

    /// A kept terminal that lost its program stays live, waiting for a new shell, and has no process until then.
    func testLostKeepsTheTerminalLiveAndDropsWhatRunsInIt() throws {
        var terminals = try Self.terminals()
        XCTAssertEqual(terminals["t1"]?.pid, 41)
        XCTAssertTrue(terminals.apply(try Self.event("lost", "t1", #"{"exit_code":null,"finished_ms":null,"reason":"holder_lost","signal":null}"#)))
        let lost = try XCTUnwrap(terminals["t1"])
        XCTAssertEqual(lost.state, "live")
        XCTAssertEqual(lost.reason, "holder_lost")
        XCTAssertNil(lost.foreground)
        XCTAssertNil(lost.pid)
        XCTAssertEqual(terminals.live.map(\.address), ["t1", "t2"])
    }

    func testStatusIsSetAndCleared() throws {
        var terminals = try Self.terminals()
        let blocked = #"{"records":{},"reported":true,"status":{"app":"claude","kind":"permission","msg":"run rm?","state":"blocked"}}"#
        XCTAssertTrue(terminals.apply(try Self.event("status", "t1", blocked)))
        XCTAssertEqual(terminals["t1"]?.status, .init(state: "blocked", kind: "permission", app: "claude", msg: "run rm?"))
        let progressed = #"{"records":{},"reported":true,"status":{"app":"claude","kind":"permission","msg":"run rm?","progress":40,"state":"blocked"}}"#
        XCTAssertFalse(terminals.apply(try Self.event("status", "t1", progressed)), "only a progress Remux doesn't hold changed")
        XCTAssertTrue(terminals.apply(try Self.event("status", "t1", #"{"records":{},"reported":true,"status":null}"#)))
        XCTAssertNil(terminals["t1"]?.status)
    }

    /// A status event sets when the word last changed. One that doesn't say, as an older core's on a machine core added
    /// doesn't, or says it as another type, still sets the status and keeps the last time known.
    func testAStatusEventSetsWhenTheWordLastChangedAndOneThatDoesntSayKeepsIt() throws {
        var terminals = try Self.terminals()
        XCTAssertNil(terminals["t1"]?.statusChanged)
        let working = #"{"records":{},"reported":true,"status":{"app":"claude","state":"working"},"status_ms":1796386821086}"#
        XCTAssertTrue(terminals.apply(try Self.event("status", "t1", working)))
        XCTAssertEqual(terminals["t1"]?.statusChanged, Date(timeIntervalSince1970: 1_796_386_821.086))
        let idle = #"{"records":{},"reported":true,"status":{"app":"claude","state":"idle"},"status_ms":1796386830000}"#
        XCTAssertTrue(terminals.apply(try Self.event("status", "t1", idle)))
        XCTAssertEqual(terminals["t1"]?.statusChanged, Date(timeIntervalSince1970: 1_796_386_830))
        let sameWord = #"{"records":{},"reported":true,"status":{"app":"claude","msg":"ok","state":"idle"},"status_ms":1796386830000}"#
        XCTAssertTrue(terminals.apply(try Self.event("status", "t1", sameWord)), "the message changed")
        XCTAssertEqual(terminals["t1"]?.statusChanged, Date(timeIntervalSince1970: 1_796_386_830), "the word didn't")

        let unsaid: [(word: String, statusChanged: String?)] = [("blocked", nil), ("working", "null"), ("done", #""later""#)]
        for (word, statusChanged) in unsaid {
            let data = #"{"records":{},"reported":true,"status":{"app":"claude","state":"\#(word)"}"#
                + (statusChanged.map { #","status_ms":\#($0)"# } ?? "") + "}"
            XCTAssertTrue(terminals.apply(try Self.event("status", "t1", data)), word)
            XCTAssertEqual(terminals["t1"]?.status?.state, word)
            XCTAssertEqual(terminals["t1"]?.statusChanged, Date(timeIntervalSince1970: 1_796_386_830), word)
        }
    }

    func testTurnTitleAndSizeAreSet() throws {
        var terminals = try Self.terminals()
        XCTAssertTrue(terminals.apply(try Self.event("turn", "t2", #"{"state":"done","turn":4}"#)))
        XCTAssertTrue(terminals.apply(try Self.event("title", "t2", #"{"title":"vim notes"}"#)))
        XCTAssertTrue(terminals.apply(try Self.event("size", "t2", #"{"cols":132,"rows":40}"#)))
        let terminal = try XCTUnwrap(terminals["t2"])
        XCTAssertEqual(terminal.turn, 4)
        XCTAssertEqual(terminal.title, "vim notes")
        XCTAssertEqual([terminal.columns, terminal.rows], [132, 40])
    }

    func testForegroundIsSetAndDropped() throws {
        var terminals = try Self.terminals()
        XCTAssertTrue(terminals.apply(try Self.event("foreground", "t2", #"{"argv":["vim"],"cwd":"/src","name":"vim","pid":7}"#)))
        XCTAssertEqual(terminals["t2"]?.foreground, .init(name: "vim", cwd: "/src"))
        XCTAssertTrue(terminals.apply(try Self.event("foreground", "t2", "null")))
        XCTAssertNil(terminals["t2"]?.foreground)
    }

    /// Labels replace all of a terminal's labels.
    func testLabelsReplaceTheLabels() throws {
        var terminals = try Self.terminals()
        XCTAssertTrue(terminals.apply(try Self.event("labels", "t1", #"{"labels":{"herdr.space":"s1"}}"#)))
        XCTAssertEqual(terminals["t1"]?.labels, ["herdr.space": "s1"])
        XCTAssertEqual(terminals["t1"]?.title, "t1 title")
    }

    func testMissedReplacesEveryTerminal() throws {
        var terminals = try Self.terminals()
        let snapshot = try decoder.decode(HerdrCoreTerminalSnapshot.self, from: Data(#"{"seq":9,"terminals":[\#(Self.record("t7"))]}"#.utf8))
        XCTAssertTrue(terminals.apply(.missed(snapshot)))
        XCTAssertEqual(terminals.all.map(\.address), ["t7"])
    }

    /// What isn't a terminal's change, names one the list doesn't hold, or brings data that doesn't fit its type,
    /// changes nothing, and a type Remux doesn't know decodes whatever its data.
    func testOtherEventsChangeNothing() throws {
        let held = try Self.terminals()
        var terminals = held
        let unchanged = [
            try Self.event("keep", "t1", #"{"keep":true}"#),
            try Self.event("doc", nil, #"{"name":"herdr-app","version":3}"#),
            try Self.event("bell", "t1", #"[1,"two"]"#),
            try Self.event("title", "t9", #"{"title":"elsewhere"}"#),
            try Self.event("removed", "t9", "{}"),
            try Self.event("size", "t1", #"{"cols":"wide","rows":24}"#),
            try Self.event("created", "t4", #"{"cwd":"/"}"#),
        ]
        for notification in unchanged {
            XCTAssertFalse(terminals.apply(notification), "\(notification)")
        }
        XCTAssertEqual(terminals, held)
    }

    /// A document's event names the document and, for one on a machine core added, the machine (core `events.rs`
    /// `doc_event`); one whose data doesn't fit is still a document's change.
    func testADocumentsEventNamesItsDocumentAndMachine() throws {
        let own = try JSONDecoder().decode(HerdrCoreEvent.self, from: Data(#"{"data":{"name":"herdr-app","version":3},"seq":6,"type":"doc"}"#.utf8))
        XCTAssertEqual(own.change, .document(name: "herdr-app", machine: nil))
        let afar = try JSONDecoder().decode(
            HerdrCoreEvent.self,
            from: Data(#"{"data":{"name":"notes","version":1},"machine":"rohan","seq":7,"type":"doc"}"#.utf8)
        )
        XCTAssertEqual(afar.change, .document(name: "notes", machine: "rohan"))
        let odd = try JSONDecoder().decode(HerdrCoreEvent.self, from: Data(#"{"data":[1],"seq":8,"type":"doc"}"#.utf8))
        XCTAssertEqual(odd.change, .document(name: "", machine: nil))
    }

    // MARK: - Helpers

    private struct Reply: Decodable {
        let result: HerdrCoreSubscribed<HerdrCoreTerminalSnapshot>
    }

    /// t1 and t2 live, t3 finished: each with a title, t1 with a foreground.
    private static func terminals() throws -> HerdrCoreTerminals {
        let records = [
            record("t1", title: "t1 title", foreground: #"{"argv":["sh"],"cwd":"/","name":"sh","pid":3}"#, pid: 41),
            record("t2", title: "t2 title"),
            record("t3", state: "finished", title: "t3 title"),
        ]
        let snapshot = #"{"seq":5,"terminals":[\#(records.joined(separator: ","))]}"#
        return HerdrCoreTerminals(try JSONDecoder().decode(HerdrCoreTerminalSnapshot.self, from: Data(snapshot.utf8)))
    }

    /// A record as core writes it, with what the schema requires and what is given; `statusChanged` is `status_ms` as
    /// JSON.
    static func record(
        _ address: String,
        state: String = "live",
        title: String? = nil,
        foreground: String? = nil,
        pid: UInt32? = nil,
        statusChanged: String? = nil
    ) -> String {
        var fields = [
            #""address":"\#(address)""#, #""argv":["sh"]"#, #""cols":80"#, #""created_ms":1"#, #""cwd":"/""#,
            #""labels":{}"#, #""rows":24"#, #""screen":"exact""#, #""state":"\#(state)""#,
        ]
        if let title { fields.append(#""title":"\#(title)""#) }
        if let foreground { fields.append(#""foreground":\#(foreground)"#) }
        if let pid { fields.append(#""pid":\#(pid)"#) }
        if let statusChanged { fields.append(#""status_ms":\#(statusChanged)"#) }
        return "{" + fields.joined(separator: ",") + "}"
    }

    /// An event as a subscription delivers it, after the snapshot's.
    private static func event(_ type: String, _ terminal: String?, _ data: String) throws -> HerdrCoreTerminalNotification {
        let named = terminal.map { #""terminal":"\#($0)","# } ?? ""
        let params = #"{"data":\#(data),"seq":6,\#(named)"type":"\#(type)"}"#
        return .event(try JSONDecoder().decode(HerdrCoreEvent.self, from: Data(params.utf8)))
    }
}
