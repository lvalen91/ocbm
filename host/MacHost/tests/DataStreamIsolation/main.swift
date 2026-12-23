// Swift 6 language mode regression check (tests/run_tests.sh): DataStreamRelay callbacks formed
// inside a main-actor method, as AppDelegate.setupDevice forms them, are called on a background
// queue (the OCBM read queue in the app). With non-`@Sendable` callback types such closures
// inherit main-actor isolation and trap in `dispatch_assert_queue` (build 22 crash, stream open).
import Foundation

@MainActor final class Wiring {
    nonisolated static let lock = NSLock()
    nonisolated(unsafe) static var events: [String] = []
    nonisolated static func note(_ e: String) { lock.lock(); events.append(e); lock.unlock() }

    func wire(_ relay: DataStreamRelay) {
        relay.log = { l in Self.note("log " + [l].joined()) }
        relay.onOpen = { s in Self.note([s.clientType].map { "open \(s.id) \($0)" }.joined()) }
        relay.onData = { s, d in Self.note([d.payload.count].map { "data \(s.id) \($0)" }.joined()) }
        relay.onClose = { s, r in Self.note([r].map { "close \(s.id) \($0)" }.joined()) }
        relay.onError = { id, code in Self.note([code].map { "error \(id) \($0)" }.joined()) }
    }
}

let relay = DataStreamRelay(transmit: { _ in })
MainActor.assumeIsolated { Wiring().wire(relay) }
let done = DispatchSemaphore(value: 0)
DispatchQueue(label: "ocbm.read.test").async {
    relay.feed(DSFrameBuf.frame([OCBM.dsOpen, 0, 0, 0, 7, 0, 0, 0, 1] + Array("09A8AA2D".utf8)))
    relay.feed(DSFrameBuf.frame(DSData(stream: 7, kind: DSData.kindAsyn, type: DSData.typeComm, payload: [1, 2, 3]).message))
    relay.feed(DSFrameBuf.frame([OCBM.dsErr, 0, 0, 0, 7, 1]))
    relay.feed(DSFrameBuf.frame([OCBM.dsClose, 0, 0, 0, 7, 0]))
    done.signal()
}
while done.wait(timeout: .now()) == .timedOut { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
let got = Wiring.lock.withLock { Wiring.events.filter { !$0.hasPrefix("log ") } }
let want = ["open 7 09A8AA2D", "data 7 3", "error 7 1", "close 7 0"]
if got == want {
    print("DataStreamRelay callbacks off the main actor (Swift 6): ok")
} else {
    print("FAIL DataStreamRelay callbacks off the main actor: \(got)")
    exit(1)
}
