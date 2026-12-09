import Foundation
import GhosttyKit

/// Rows of a core terminal's history, for a load of earlier output (`HerdrCoreEarlierOutput`): an attach of the
/// terminal as an observer, on the connection of the attach on screen, into a terminal of its own that nothing draws.
/// Core never takes an observer's size or keys (`viewers.rs` `attach`, `apply_size`), so the fetch changes nothing for
/// the program or another viewer, and without `resize_notifications` it never paints the terminal again for it
/// (`repaint_pending`): its picture, drawn at the terminal's grid, is the first thing on its stream. The fetch stops at
/// the picture's end and leaves.
enum HerdrCoreHistoryFetch {
    /// Why a fetch brought no picture, for the trace.
    enum Failure: Error, Equatable {
        case refused(String)
        /// Core didn't answer the attach in time; the connection goes on.
        case noReply
        case connectionLost
        /// The picture didn't come whole: core dropped it, cut it short, or took too long, or the stream ended.
        case noPicture(String)
        /// The terminal couldn't be made or fed.
        case undrawable
    }

    /// Fetches `history` rows of `address`'s history into a terminal at core's grid. `marksPictures`: core's pictures
    /// begin with CAN (`HerdrCorePane.Event.pictured`), so a stream starting otherwise brings none, as core sends nothing
    /// of a picture its queue can't hold (`wire.rs` `Outbox::data`, 4 MiB), and the wait is for the picture's first
    /// byte, `firstByteLimit` after core answered. Otherwise the wait for the whole picture ends at `pictureLimit`.
    static func fetch(
        _ address: String,
        history: Int,
        grid: (columns: UInt16, rows: UInt16),
        marksPictures: Bool,
        on connection: HerdrCoreConnection,
        pictureLimit: Duration = HerdrCoreEarlierOutput.pictureLimit,
        firstByteLimit: Duration = HerdrCoreEarlierOutput.firstByteLimit,
        makeProducer: HerdrCorePane.ProducerFactory = HerdrCorePane.defaultProducer
    ) async throws(Failure) -> HerdrRetainedTerminal {
        let attachment: HerdrCoreAttachment<HerdrCoreAttached>
        do {
            let call = try await connection.attach(
                Params(terminal: address, cols: grid.columns, rows: grid.rows, history: history),
                returning: HerdrCoreAttached.self,
                // A fetch that can't be done changes nothing: the subscription's silence still ends a connection whose
                // path has gone.
                failsAlone: true
            )
            attachment = try await call.value
        } catch let refusal as HerdrCoreCallError {
            throw Failure.refused(refusal.message)
        } catch is HerdrCoreNoReply {
            throw Failure.noReply
        } catch {
            throw Failure.connectionLost
        }
        let result = await picture(
            of: attachment, marksPictures: marksPictures, limit: marksPictures ? firstByteLimit : pictureLimit,
            on: connection, makeProducer: makeProducer
        )
        await connection.closeChannel(attachment.reply.channel)
        return try result.get()
    }

    /// Feeds the stream into a new terminal up to the picture's end, and no further. The stream closes at `limit`
    /// unless the picture has ended by then, or, where pictures are marked, begun.
    private static func picture(
        of attachment: HerdrCoreAttachment<HerdrCoreAttached>,
        marksPictures: Bool,
        limit: Duration,
        on connection: HerdrCoreConnection,
        makeProducer: HerdrCorePane.ProducerFactory
    ) async -> Result<HerdrRetainedTerminal, Failure> {
        let reply = attachment.reply
        let channel = reply.channel
        let deadline = Task {
            do { try await Task.sleep(for: limit) } catch { return }
            await connection.closeChannel(channel)
        }
        defer { deadline.cancel() }
        let producer: any HerdrPaneProducing
        let terminal: HerdrRetainedTerminal
        do {
            producer = try makeProducer(reply.terminal.columns, reply.terminal.rows)
            terminal = try producer.retainTerminal()
        } catch {
            return .failure(.undrawable)
        }
        var paintEnd = HerdrCorePaintEnd()
        var fed = 0
        do {
            for try await event in attachment.events {
                switch event {
                case .data(let bytes):
                    if fed == 0, marksPictures {
                        guard bytes.first == 0x18 else { return .failure(.noPicture("noPicture")) }
                        deadline.cancel()
                    }
                    let end = paintEnd.ends(in: bytes)
                    // Core painted the terminal again, without history, over a picture it cut short.
                    if paintEnd.isCut { return .failure(.noPicture("pictureCut")) }
                    let picture = end.map { Array(bytes[..<$0]) } ?? bytes
                    guard producer.feed(picture) == GHOSTTY_TERMINAL_PRODUCER_RESULT_OK else { return .failure(.undrawable) }
                    connection.credit(reply.channel, bytes: bytes.count)
                    fed += bytes.count
                    if end != nil { return .success(terminal) }
                case .resize:
                    // The picture is drawn at the grid core answered with, whatever grid core gives meanwhile; the
                    // load the fetch is for goes with the terminal on screen's new grid (`HerdrCoreScreenModel`).
                    continue
                case .closed:
                    return .failure(.noPicture("closed"))
                }
            }
        } catch {
            return .failure(.connectionLost)
        }
        // The deadline closed the stream, or the fetch was given up.
        return .failure(.noPicture(fed == 0 ? "nothing" : "unfinished"))
    }

    private struct Params: Encodable, Sendable {
        let terminal: String
        let cols: UInt16
        let rows: UInt16
        let history: Int
        let display = HerdrCoreDisplay()
        let observe = true
    }
}
