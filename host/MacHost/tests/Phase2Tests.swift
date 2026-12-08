// Phase 2 tests: stream-start sync gate and FIFO warm-up, touch sequencing, keyframe request gate,
// audio backlog ledger, voice pre-roll, phone audio commands and the media gain model.
// Entry point: `runPhase2Tests()`, called from tests/main.swift.

import Foundation
import Synchronization

private func inputFrames(_ box: SyntheticOCBMBox) -> [[UInt8]] {
    box.snapshot.received.filter { $0.channel == OCBM.chInput }.map { $0.payload }
}

private func touchFrames(_ box: SyntheticOCBMBox) -> [[UInt8]] {
    inputFrames(box).filter { $0.first == OCBM.inputTouch }
}

/// (phase, finger) of each touch frame the box received.
private func touchPhases(_ box: SyntheticOCBMBox) -> [[UInt8]] {
    touchFrames(box).map { [$0[1], $0[6]] }
}

private func keyframeCount(_ box: SyntheticOCBMBox, alt: Bool = false) -> Int {
    inputFrames(box).filter { $0 == [alt ? OCBM.inputKeyframeAlt : OCBM.inputKeyframe] }.count
}

/// Channel and first payload byte of a framed host->box write.
private func framedOp(_ f: [UInt8]) -> (channel: UInt16, op: UInt8)? {
    guard f.count > OCBM.hdrLen else { return nil }
    return (UInt16(f[8]) | (UInt16(f[9]) << 8), f[OCBM.hdrLen])
}

private func connected(_ box: SyntheticOCBMBox) -> OCBMClient {
    let c = OCBMClient(transport: box)
    c.sessionConfig = Data("name: \"T\"\n".utf8)
    c.connect()
    check(waitUntil(3.0) { box.subscribeCount == 1 && c.pushedConfig != nil }, "synthetic box subscribed")
    return c
}

/// Dry events of a playout node fed `packetMs` packets at the given arrival times, with `prerollMs`
/// staged before the first release (re-primed after every drain), mirroring AudioPlayer.enqueue.
private func dryEvents(arrivalsMs: [Double], packetMs: Double, prerollMs: Double) -> Int {
    var playoutEnd = -1.0      // time the scheduled audio runs out; < 0 = never started
    var staged = 0.0
    var primed = false
    var dry = 0
    for t in arrivalsMs {
        if primed, t >= playoutEnd {            // node drained before this packet
            if t - playoutEnd >= 2 { dry += 1 }
            primed = false
        }
        if !primed {
            staged += packetMs
            guard staged + 1e-6 >= prerollMs else { continue }
            playoutEnd = t + staged
            staged = 0
            primed = true
        } else {
            playoutEnd += packetMs
        }
    }
    return dry
}

func runPhase2Tests() {

    // ── Item 1: stream start ───────────────────────────────────────────────────────────────────

    section("StreamSyncGate — P frames ahead of the sync keyframe are discarded")
    do {
        var g = AVCCFastPath.StreamSyncGate()
        check(g.awaitingKeyframe, "a new lane awaits a keyframe")
        check(g.offer(keyframe: false) == .discardPreSync, "P before the first IDR is discarded")
        check(g.offer(keyframe: false) == .discardPreSync, "second P before the first IDR is discarded")
        check(g.preSyncDiscards == 2, "discards are counted separately")
        check(g.offer(keyframe: true) == .admit, "IDR is admitted")
        check(!g.awaitingKeyframe, "lane is in sync after the IDR")
        check(g.offer(keyframe: false) == .admit, "P after the IDR is admitted")
        g.resync()
        check(g.offer(keyframe: false) == .discardPreSync, "after resync P frames are discarded again")
        check(g.offer(keyframe: true) == .admit, "the next IDR re-syncs")
        check(g.preSyncDiscards == 3, "discard count is cumulative")
    }

    section("FrameFIFO warm-up — the P chain behind the first IDR survives a slow first hand-off")
    do {
        // Device sequence: the IDR's hand-off blocks the consumer while 6 P frames arrive.
        // Steady depth 3 (no warm-up): the fault.
        var cold = AVCCFastPath.FrameFIFO<Int>(depth: 3)
        _ = cold.push(0, keyframe: true)
        _ = cold.pop()                                   // IDR in flight at the renderer
        var holes = 0
        for i in 1...6 where cold.push(i, keyframe: false).requestKeyframe { holes += 1 }
        check(holes > 0, "without warm-up the same burst punches a P-chain hole")

        var q = AVCCFastPath.FrameFIFO<Int>(depth: 3)
        q.beginWarmup()
        let first = q.push(0, keyframe: true)
        check(first.wasEmpty && first.outcome == .queued, "IDR queued, drain owed")
        check(q.pop() == 0, "consumer takes the IDR")
        var shed = 0
        for i in 1...6 {
            let a = q.push(i, keyframe: false)
            if a.outcome.shedAFrame || a.requestKeyframe { shed += 1 }
        }
        check(shed == 0, "no frame shed and no keyframe requested during warm-up")
        check(q.count == 6, "all six P frames are queued")
        check(q.consumerFinishedOne(), "IDR hand-off done, frames remain → warm-up continues")
        check(q.warmup, "still warming up while the backlog is not drained")
        var order: [Int] = []
        while let v = q.pop() { order.append(v); _ = q.consumerFinishedOne() }
        check(order == [1, 2, 3, 4, 5, 6], "the chain is presented complete and in order")
        check(!q.warmup, "warm-up ends when the consumer has caught up")
        // Steady state again: the depth-3 policy applies.
        for i in 10...12 { _ = q.push(i, keyframe: false) }
        let over = q.push(13, keyframe: false)
        check(over.outcome == .evictedOldest(index: 0) && over.requestKeyframe,
              "after warm-up the steady depth-3 drop policy is back")
    }

    section("FrameFIFO warm-up — bounded; a stalled consumer returns to the steady policy")
    do {
        var q = AVCCFastPath.FrameFIFO<Int>(depth: 3)
        q.beginWarmup()
        _ = q.push(0, keyframe: true)
        for i in 1..<AVCCFastPath.warmupQueueDepth { check(q.push(i, keyframe: false).outcome == .queued, "queued \(i)") }
        check(q.count == AVCCFastPath.warmupQueueDepth, "queue filled to the warm-up allowance")
        let a = q.push(99, keyframe: false)
        check(a.outcome.shedAFrame, "at the allowance a frame is shed")
        check(!q.warmup, "and warm-up is over")
        q.beginWarmup()
        q.removeAll()
        check(!q.warmup && q.isEmpty, "removeAll ends warm-up")
    }

    section("Post-sync burst — a forced-keyframe IDR pair with a slow hand-off sheds nothing at the default depth")
    do {
        // Device sequence (steady state, consumer blocked in the IDR hand-off): IDR, IDR, then P
        // frames at 30 fps for the ~150 ms the hand-off takes.
        func run(depth: Int) -> (shed: Int, requests: Int) {
            var q = AVCCFastPath.FrameFIFO<Int>(depth: depth)
            var shed = 0, requests = 0
            for (i, kf) in [true, true, false, false, false, false, false].enumerated() {
                let a = q.push(i, keyframe: kf)
                if a.outcome.shedAFrame { shed += 1 }
                if a.requestKeyframe { requests += 1 }
            }
            return (shed, requests)
        }
        let old = run(depth: 3)
        check(old.shed > 0 && old.requests > 0, "depth 3: the burst sheds a P frame and raises a keyframe request")
        let now = run(depth: AVCCFastPath.warmupQueueDepth)
        check(now.shed == 0 && now.requests == 0, "depth \(AVCCFastPath.warmupQueueDepth): nothing shed, no request")
        // The bound still holds for a consumer that never runs.
        var q = AVCCFastPath.FrameFIFO<Int>(depth: AVCCFastPath.warmupQueueDepth)
        var shed = 0
        for i in 0..<100 where q.push(i, keyframe: i == 0).outcome.shedAFrame { shed += 1 }
        check(q.count == AVCCFastPath.warmupQueueDepth && shed == 100 - AVCCFastPath.warmupQueueDepth,
              "a stalled consumer: the queue stays at its bound")
    }

    section("KeyframeNeedTracker — one request stands until a keyframe arrives; no request storm")
    do {
        let ms: UInt64 = 1_000_000
        var t = AVCCFastPath.KeyframeNeedTracker()
        check(t.need(.frameLost, nowNs: 1000 * ms), "first need raises a request")
        check(!t.need(.frameLost, nowNs: 1010 * ms), "a second drop before the keyframe raises none")
        check(!t.need(.decodeFailure, nowNs: 1100 * ms), "decode failures before the keyframe raise none")
        check(!t.need(.decodeFailure, nowNs: 1999 * ms), "still held at +999 ms")
        check(t.need(.decodeFailure, nowNs: 2000 * ms), "no keyframe after 1 s: the request is repeated")
        t.keyframeArrived(nowNs: 2100 * ms)
        check(!t.need(.decodeFailure, nowNs: 2150 * ms), "failures reported just after the keyframe belong to frames ahead of it")
        check(!t.need(.decodeFailure, nowNs: 2349 * ms), "grace holds for 250 ms")
        check(t.need(.frameLost, nowNs: 2200 * ms), "a frame lost after the keyframe is a new hole: requested at once")
        t.keyframeArrived(nowNs: 2300 * ms)
        check(t.need(.decodeFailure, nowNs: 2600 * ms), "failures persisting past the grace raise a request")

        // Device sequence of session 221626: a drop, then decode failures on every frame at 30 fps
        // for 3 s while each requested keyframe arrives 150 ms after its request. Requests issued:
        var s = AVCCFastPath.KeyframeNeedTracker()
        var requests = 0
        var keyframeDue: UInt64?
        var now: UInt64 = 0
        var repaired = false
        while now < 3000 * ms {
            if let due = keyframeDue, now >= due { s.keyframeArrived(nowNs: now); keyframeDue = nil; repaired = true }
            // Failures stop one frame after the repairing keyframe is decoded.
            let failing = !repaired || (now < 200 * ms)
            if failing, s.need(now == 0 ? .frameLost : .decodeFailure, nowNs: now) {
                requests += 1
                keyframeDue = now + 150 * ms
            }
            now += 33 * ms
        }
        check(requests == 1, "one hole → one keyframe request (\(requests)); the T4 build issued one per 500 ms")
    }

    section("Repeated identical hvcC — no reconfigure")
    do {
        let hvcC: [UInt8] = [1, 1, 0x60, 0, 0, 0, 0x90, 0, 0, 0, 0, 0, 0x5D, 0xF0, 0, 0xFC, 0xFD, 0xF8, 0xF8, 0, 0, 0x0F, 3]
        var latch = AVCCFastPath.VideoConfigLatch()
        check(!latch.isRepeat(hvcC), "first record is new")
        var repeats = 0
        for _ in 0..<20 where latch.isRepeat(hvcC) { repeats += 1 }
        check(repeats == 20, "20 identical records with 20 keyframes: all repeats")
        var changed = hvcC; changed[12] = 0x5A
        check(!latch.isRepeat(changed), "a changed record is new")
        check(latch.isRepeat(changed) && !latch.isRepeat(hvcC), "the latch follows the latest record")
        latch.invalidate()
        check(!latch.isRepeat(hvcC), "after invalidate the same record is new again")

        check(!AVCCFastPath.formatRebuildNeeded(codecChanged: false, parameterSetsChanged: false, hasFormat: true),
              "same codec, same VPS/SPS/PPS, format present: no new format description")
        check(AVCCFastPath.formatRebuildNeeded(codecChanged: false, parameterSetsChanged: false, hasFormat: false),
              "format dropped by renderer recovery: rebuilt")
        check(AVCCFastPath.formatRebuildNeeded(codecChanged: false, parameterSetsChanged: true, hasFormat: true),
              "changed parameter set: rebuilt")
        check(AVCCFastPath.formatRebuildNeeded(codecChanged: true, parameterSetsChanged: false, hasFormat: true),
              "codec change: rebuilt")
    }

    // ── Items 5/6: touch ───────────────────────────────────────────────────────────────────────

    section("TouchSequencer — well-formed sequences, two fingers, MOVE coalescing, releaseAll")
    do {
        typealias E = TouchSequencer.Event
        let D = OCBM.touchDown, M = OCBM.touchMove, U = OCBM.touchUp
        let ms: UInt64 = 1_000_000
        var s = TouchSequencer()
        check(s.submit(phase: M, x: 1, y: 1, finger: 0, nowNs: 0).isEmpty, "MOVE without DOWN is discarded")
        check(s.submit(phase: U, x: 1, y: 1, finger: 0, nowNs: 0).isEmpty, "UP without DOWN is discarded")
        check(s.submit(phase: D, x: 10, y: 20, finger: 2, nowNs: 0).isEmpty, "finger id 2 is discarded")
        check(s.submit(phase: D, x: 10, y: 20, finger: 0, nowNs: 100 * ms) == [E(phase: D, x: 10, y: 20, finger: 0)], "DOWN f0")
        check(s.submit(phase: D, x: 30, y: 20, finger: 1, nowNs: 100 * ms) == [E(phase: D, x: 30, y: 20, finger: 1)], "DOWN f1")
        check(s.activeFingers == [0, 1], "both fingers down")
        check(s.submit(phase: D, x: 11, y: 20, finger: 0, nowNs: 100 * ms) == [E(phase: M, x: 11, y: 20, finger: 0)],
              "DOWN on a finger already down becomes MOVE")
        // 5 moves inside the 8 ms window: none emitted, the newest is held.
        for k in 1...5 {
            check(s.submit(phase: M, x: UInt16(11 + k), y: 20, finger: 0, nowNs: 100 * ms + UInt64(k) * ms).isEmpty,
                  "MOVE \(k) inside the window is held")
        }
        check(s.nextDeadlineNs == 108 * ms, "held MOVE is due 8 ms after the last emitted MOVE")
        check(s.flushDue(nowNs: 107 * ms).isEmpty, "not due yet")
        check(s.flushDue(nowNs: 108 * ms) == [E(phase: M, x: 16, y: 20, finger: 0)], "the newest position is emitted when due")
        check(s.nextDeadlineNs == nil, "nothing held afterwards")
        check(s.submit(phase: M, x: 31, y: 21, finger: 1, nowNs: 108 * ms) == [E(phase: M, x: 31, y: 21, finger: 1)],
              "the other finger's first MOVE is not delayed")
        _ = s.submit(phase: M, x: 40, y: 40, finger: 1, nowNs: 109 * ms)   // held
        check(s.submit(phase: U, x: 41, y: 41, finger: 1, nowNs: 110 * ms) == [E(phase: U, x: 41, y: 41, finger: 1)],
              "UP is immediate and supersedes the held MOVE")
        check(s.flushDue(nowNs: 200 * ms).isEmpty, "no MOVE after UP")
        check(s.releaseAll() == [E(phase: U, x: 16, y: 20, finger: 0)], "releaseAll lifts the finger still down at its last position")
        check(s.activeFingers.isEmpty && s.releaseAll().isEmpty, "nothing left down")
        check(E(phase: U, x: 0x1234, y: 0xABCD, finger: 1).payload == [OCBM.inputTouch, U, 0x34, 0x12, 0xCD, 0xAB, 1],
              "wire payload [op][phase][x LE][y LE][finger]")

        // 60 s of 1 kHz MOVE input: at most one MOVE per 8 ms reaches the wire.
        var r = TouchSequencer()
        var emitted = r.submit(phase: D, x: 0, y: 0, finger: 0, nowNs: 0).count
        var lastMove: UInt64?
        var minGap = UInt64.max
        for t in 1...1000 {
            let now = UInt64(t) * ms
            for e in r.flushDue(nowNs: now) + r.submit(phase: M, x: UInt16(t), y: 0, finger: 0, nowNs: now) where e.phase == M {
                if let l = lastMove { minGap = min(minGap, now - l) }
                lastMove = now
                emitted += 1
            }
        }
        check(minGap >= TouchSequencer.moveIntervalNs, "MOVE spacing ≥ 8 ms (min \(minGap / ms) ms)")
        check(emitted <= 1 + 1000 / 8 + 1, "1000 MOVEs in 1 s → ≤ 126 writes (\(emitted))")
    }

    section("F-07/F-20 — touch over the synthetic box: finger ids, coalescing, UP on disconnect")
    do {
        let box = SyntheticOCBMBox()
        let c = connected(box)
        let D = OCBM.touchDown, M = OCBM.touchMove, U = OCBM.touchUp
        c.sendTouch(phase: D, nx: 0.25, ny: 0.5, finger: 0)
        c.sendTouch(phase: D, nx: 0.30, ny: 0.5, finger: 1)
        for k in 0..<200 {   // a burst far above 1 per 8 ms
            c.sendTouch(phase: M, nx: 0.25 + Float32(k) * 0.001, ny: 0.5, finger: 0)
            c.sendTouch(phase: M, nx: 0.30 + Float32(k) * 0.001, ny: 0.5, finger: 1)
        }
        c.sendTouch(phase: U, nx: 0.5, ny: 0.5, finger: 0)
        check(waitUntil(2.0) { touchPhases(box).contains([U, 0]) }, "UP f0 reached the box")
        pump(0.05)
        let seq = touchPhases(box)
        check(Array(seq.prefix(2)) == [[D, 0], [D, 1]], "DOWN f0 then DOWN f1, each with its finger id")
        let moves = seq.filter { $0[0] == M }.count
        check(moves >= 2 && moves < 40, "400 MOVEs coalesced (\(moves) written)")
        check(seq.filter { $0 == [U, 0] }.count == 1, "exactly one UP for f0")
        check(!seq.contains([U, 1]), "f1 is still down")
        let down0 = touchFrames(box)[0]
        check(down0 == [OCBM.inputTouch, D, 0xFF, 0x3F, 0x00, 0x80, 0] || down0 == [OCBM.inputTouch, D, 0x00, 0x40, 0x00, 0x80, 0],
              "DOWN payload: x=0.25, y=0.5 as u16 LE, finger 0")
        c.disconnect()
        let rx = box.snapshot.received
        let upIdx = rx.firstIndex { $0.channel == OCBM.chInput && $0.payload.count == 7 && $0.payload[1] == U && $0.payload[6] == 1 }
        let stopIdx = rx.firstIndex { $0.channel == OCBM.chCtrl && $0.payload.first == OCBM.ctStop }
        check(upIdx != nil, "disconnect synthesised UP for the finger still down")
        check(stopIdx != nil && (upIdx ?? Int.max) < (stopIdx ?? -1), "the UP precedes CT_STOP")
    }

    section("F-20 — a failed UP write is retried once; UP synthesised on phone ABSENT")
    do {
        let box = SyntheticOCBMBox()
        let failUps = Mutex<Int>(0)        // number of UP writes still to fail
        let upAttempts = Mutex<Int>(0)
        box.writeDecider = { f in
            guard let (ch, op) = framedOp(f), ch == OCBM.chInput, op == OCBM.inputTouch,
                  f[OCBM.hdrLen + 1] == OCBM.touchUp else { return true }
            upAttempts.withLock { $0 += 1 }
            return failUps.withLock { n in if n > 0 { n -= 1; return false }; return true }
        }
        let c = connected(box)
        c.sendTouch(phase: OCBM.touchDown, nx: 0.1, ny: 0.1, finger: 0)
        failUps.withLock { $0 = 1 }
        c.sendTouch(phase: OCBM.touchUp, nx: 0.1, ny: 0.1, finger: 0)
        check(waitUntil(2.0) { touchPhases(box).contains([OCBM.touchUp, 0]) }, "UP delivered by the retry")
        check(upAttempts.withLock { $0 } == 2, "one failed attempt + one retry")
        check(touchPhases(box).filter { $0[0] == OCBM.touchUp }.count == 1, "the box saw the UP once")

        c.sendTouch(phase: OCBM.touchMove, nx: 0.2, ny: 0.2, finger: 0)
        pump(0.05)
        check(touchPhases(box).filter { $0[0] == OCBM.touchMove }.isEmpty, "MOVE after UP is not sent")

        c.sendTouch(phase: OCBM.touchDown, nx: 0.3, ny: 0.3, finger: 1)
        check(waitUntil(2.0) { touchPhases(box).contains([OCBM.touchDown, 1]) }, "DOWN f1 sent")
        box.playCtrl([OCBM.ctSessionEvent, OCBM.sevPhoneAbsent])
        check(waitUntil(2.0) { touchPhases(box).contains([OCBM.touchUp, 1]) }, "phone ABSENT → UP synthesised for f1")
        c.releaseAllTouches(reason: "test")
        pump(0.05)
        check(touchPhases(box).filter { $0[0] == OCBM.touchUp }.count == 2, "no second UP once nothing is down")
        c.disconnect()
    }

    // ── Item 2: keyframe requests ──────────────────────────────────────────────────────────────

    section("KeyframeRequestGate — deferred inside the window, stamped by a successful write, retried")
    do {
        let ms: UInt64 = 1_000_000
        var g = KeyframeRequestGate()
        check(g.request(nowNs: 1000 * ms) == .sendNow, "first request is written at once")
        check(g.sent(ok: true, nowNs: 1000 * ms) == nil, "success: no retry")
        check(g.request(nowNs: 1300 * ms) == .deferred(atNs: 1500 * ms), "request at +300 ms is deferred to +500 ms, not dropped")
        check(g.request(nowNs: 1400 * ms) == .alreadyPending, "further requests fold into the deferred one")
        check(!g.due(nowNs: 1499 * ms) && g.due(nowNs: 1500 * ms), "due exactly at the end of the window")
        check(g.sent(ok: false, nowNs: 1500 * ms) == 1600 * ms, "a failed write is retried after 100 ms")
        check(g.pending && g.due(nowNs: 1600 * ms), "the retry is pending and due")
        check(g.sent(ok: true, nowNs: 1600 * ms) == nil && !g.pending, "retry succeeded")
        check(g.request(nowNs: 1700 * ms) == .deferred(atNs: 2100 * ms), "the window is stamped by the successful write, not the failed one")
        g.cancelPending()
        check(!g.pending, "cancelPending drops the deferred request")

        var f = KeyframeRequestGate()
        _ = f.request(nowNs: 0)
        var t: UInt64 = 0
        var retries = 0
        while let next = f.sent(ok: false, nowNs: t) { retries += 1; t = next }
        check(retries == KeyframeRequestGate.maxRetries, "a dead link is retried \(KeyframeRequestGate.maxRetries) times, then abandoned")
        check(!f.pending && f.request(nowNs: t) == .sendNow, "after giving up a new request is written at once")
    }

    section("F-09 — keyframe request inside the 500 ms window is deferred and delivered (synthetic box)")
    do {
        let box = SyntheticOCBMBox()
        let stamps = Mutex<[UInt64]>([])          // uptime of each delivered main-lane keyframe write
        let failNext = Mutex<Bool>(false)
        let attempts = Mutex<Int>(0)
        box.writeDecider = { f in
            guard let (ch, op) = framedOp(f), ch == OCBM.chInput, op == OCBM.inputKeyframe else { return true }
            attempts.withLock { $0 += 1 }
            if failNext.withLock({ v in let was = v; v = false; return was }) { return false }
            stamps.withLock { $0.append(DispatchTime.now().uptimeNanoseconds) }
            return true
        }
        let c = connected(box)
        check(waitUntil(1.0) { keyframeCount(box) == 1 && keyframeCount(box, alt: true) == 1 },
              "SUBSCRIBE requests a keyframe on both lanes")
        for _ in 0..<5 { c.requestKeyframe() }     // all inside the window
        pump(0.1)
        check(keyframeCount(box) == 1, "nothing written inside the window")
        check(waitUntil(1.5) { keyframeCount(box) == 2 }, "the deferred request is written when the window ends")
        let s = stamps.withLock { $0 }
        let gapMs = s.count >= 2 ? Double(s[1] - s[0]) / 1e6 : 0
        check(gapMs >= 495 && gapMs < 900, "deferred write lands ~500 ms after the previous one (\(Int(gapMs)) ms)")
        pump(0.7)
        check(keyframeCount(box) == 2, "five requests produced one deferred write")

        // Window elapsed: the next request is immediate; its write fails and is retried.
        failNext.withLock { $0 = true }
        let before = attempts.withLock { $0 }
        c.requestKeyframe()
        check(waitUntil(1.5) { keyframeCount(box) == 3 }, "failed keyframe write was retried and delivered")
        check(attempts.withLock { $0 } == before + 2, "one failed attempt + one retry")
        c.requestAltKeyframe()
        check(waitUntil(1.5) { keyframeCount(box, alt: true) == 2 }, "the alt lane has its own gate")
        c.disconnect()
    }

    // ── Item 5: multi-touch arming ─────────────────────────────────────────────────────────────

    section("OCBM.configArmsMultiTouch")
    do {
        func cfg(_ s: String) -> [UInt8] { OCBM.subscribeConfig(Data(s.utf8), hostEld: false) }
        check(OCBM.configArmsMultiTouch(cfg("hidConfig:\n      touchScreenSupportsMultiTouch: true\n")), "true → armed")
        check(!OCBM.configArmsMultiTouch(cfg("hidConfig:\n      touchScreenSupportsMultiTouch: false\n")), "false → not armed")
        check(!OCBM.configArmsMultiTouch(cfg("name: \"x\"\n")), "absent → not armed")
        check(OCBM.configArmsMultiTouch(Array("  touchScreenSupportsMultiTouch:   true\r\n".utf8)), "tolerates spacing and CR")
    }

    // ── Items 7/8: audio ───────────────────────────────────────────────────────────────────────

    section("F-26 — restarting one node leaves the other nodes' accounting intact")
    do {
        var l = AudioBacklogLedger<Int>()
        let a1 = l.admit(1, seconds: 0.5, cap: 1.0, nowNs: 0)
        let b1 = l.admit(2, seconds: 0.5, cap: 1.0, nowNs: 0)
        let b2 = l.admit(2, seconds: 0.5, cap: 1.0, nowNs: 0)
        check(a1.admitted && b1.admitted && b2.admitted, "three buffers admitted")
        check(!l.admit(2, seconds: 0.1, cap: 1.0, nowNs: 0).admitted, "node 2 at its cap drops the next packet")
        l.markPrimed(1); l.markPrimed(2)
        l.restart(1)                                  // watchdog restarts node 1 only
        check(l.queuedSeconds(1) == 0 && !l.isPrimed(1), "node 1 cleared")
        check(l.queuedSeconds(2) == 1.0 && l.isPrimed(2), "node 2 untouched")
        check(l.consumed(2, seconds: 0.5, token: b1.token, nowNs: 10), "node 2's in-flight buffer still decrements")
        check(abs(l.queuedSeconds(2) - 0.5) < 1e-9, "node 2 backlog 1.0 → 0.5 (no phantom backlog)")
        check(l.admit(2, seconds: 0.1, cap: 1.0, nowNs: 10).admitted, "node 2 accepts packets again")
        check(!l.consumed(1, seconds: 0.5, token: a1.token, nowNs: 10), "node 1's flushed buffer is ignored")
        let a2 = l.admit(1, seconds: 0.2, cap: 1.0, nowNs: 20)
        check(l.consumed(1, seconds: 0.2, token: a2.token, nowNs: 30), "node 1's new buffers count")
        l.resetAll()
        check(!l.consumed(2, seconds: 0.5, token: b2.token, nowNs: 40), "engine restart invalidates every node")
        check(l.queuedSeconds(2) == 0, "all counters cleared")
    }

    section("AudioBacklogLedger — underrun window and drain")
    do {
        let ms: UInt64 = 1_000_000
        var l = AudioBacklogLedger<Int>()
        let a = l.admit(7, seconds: 0.03, cap: 0.25, nowNs: 0)
        check(a.underrunDryNs == nil, "first packet is not an underrun")
        l.markPrimed(7)
        l.consumed(7, seconds: 0.03, token: a.token, nowNs: 30 * ms)
        check(!l.isPrimed(7), "a drained node is no longer primed")
        check(l.admit(7, seconds: 0.03, cap: 0.25, nowNs: 31 * ms).underrunDryNs == nil, "1 ms empty: back-to-back")
        let b = l.admit(8, seconds: 0.03, cap: 0.25, nowNs: 0)
        l.consumed(8, seconds: 0.03, token: b.token, nowNs: 30 * ms)
        check(l.admit(8, seconds: 0.03, cap: 0.25, nowNs: 50 * ms).underrunDryNs == 20 * ms, "20 ms empty: underrun")
        let c = l.admit(9, seconds: 0.03, cap: 0.25, nowNs: 0)
        l.consumed(9, seconds: 0.03, token: c.token, nowNs: 30 * ms)
        check(l.admit(9, seconds: 0.03, cap: 0.25, nowNs: 400 * ms).underrunDryNs == nil, "370 ms empty: idle stream")
    }

    section("Voice pre-roll — compressed (Wi-Fi) voice gets a jitter cushion")
    do {
        let eld16k = 480.0 / 16000.0
        check(abs(AudioPreroll.voiceSeconds(compressed: true, packetSeconds: eld16k) - 0.09) < 1e-9,
              "AAC-ELD 16 kHz (30 ms packets): 90 ms")
        check(AudioPreroll.voiceSeconds(compressed: true, packetSeconds: 480.0 / 48000.0) == 0.08,
              "AAC-ELD 48 kHz (10 ms packets): 80 ms floor")
        check(AudioPreroll.voiceSeconds(compressed: false, packetSeconds: 0.02) == 0, "PCM voice stays arrival-paced")
        check(AudioPreroll.telephonySeconds == 0.06 && AudioPreroll.mediaSeconds == 0.4, "telephony and media values unchanged")

        // 4 s of 30 ms packets (≈33 pps) whose inter-arrival alternates around 30 ms with up to
        // ±25 ms of jitter and no net drift.
        var arrivals: [Double] = []
        let pattern: [Double] = [30, 55, 5, 30, 50, 10, 45, 15, 30, 30]
        var t = 0.0
        for i in 0..<133 { arrivals.append(t); t += pattern[i % pattern.count] }
        let paced = dryEvents(arrivalsMs: arrivals, packetMs: 30, prerollMs: 0)
        let cushioned = dryEvents(arrivalsMs: arrivals, packetMs: 30,
                                  prerollMs: AudioPreroll.voiceSeconds(compressed: true, packetSeconds: eld16k) * 1000)
        check(paced >= 1, "arrival-paced: the node runs dry on a late packet (\(paced) time(s))")
        check(cushioned == 0, "with the cushion: no dry event (\(cushioned))")
    }

    // ── Item 9: phone audio commands ───────────────────────────────────────────────────────────

    section("F-22 — PhoneAudioCommand.parse")
    do {
        func plistDict(_ d: [String: Any]) -> [String: Any] {
            // Round-trip through a binary plist, as the command arrives on CH_METADATA.
            let data = try! PropertyListSerialization.data(fromPropertyList: d, format: .binary, options: 0)
            return (try! PropertyListSerialization.propertyList(from: data, format: nil)) as! [String: Any]
        }
        check(PhoneAudioCommand.parse(plistDict(["type": "duckAudio", "params": ["durationMs": 250, "volume": -20.0]]))
                == .duck(level: 0.1, durationMs: 250), "duckAudio: volume -20 dB → 0.1, durationMs from params")
        check(PhoneAudioCommand.parse(plistDict(["type": "duckAudio"]))
                == .duck(level: 0.2, durationMs: 500), "duckAudio without params: level 0.2, 500 ms")
        check(PhoneAudioCommand.parse(plistDict(["type": "duckAudio", "volume": 0.0, "durationMs": 100.0]))
                == .duck(level: 1.0, durationMs: 100), "top-level keys are read when params is absent")
        check(PhoneAudioCommand.parse(plistDict(["type": "duckAudio", "params": ["volume": 12.0]]))
                == .duck(level: 1.0, durationMs: 500), "gain above 0 dB clamps to 1")
        check(PhoneAudioCommand.parse(plistDict(["type": "unduckAudio", "params": ["durationMs": 1000]]))
                == .unduck(durationMs: 1000), "unduckAudio")
        check(PhoneAudioCommand.parse(plistDict(["type": "flushAudio"])) == .flush, "flushAudio")
        check(PhoneAudioCommand.parse(plistDict(["type": "setVolume", "params": ["volume": -144.0]]))
                == .setVolume(level: 0), "setVolume -144 dB → 0")
        check(PhoneAudioCommand.parse(plistDict(["type": "setVolume"])) == nil, "setVolume without a volume is ignored")
        check(PhoneAudioCommand.parse(plistDict(["type": "modesChanged"])) == nil, "other commands are not audio commands")
        check(abs(PhoneAudioCommand.linear(fromDB: -6.0206) - 0.5) < 1e-4, "dB → linear")
    }

    section("F-22 — MediaGainModel: phone duck drives the gain; heuristic is fallback only")
    do {
        var m = MediaGainModel()
        check(m.gain == 1 && m.heuristicAllowed, "start: unity, heuristic allowed")
        m.setHeuristicDucked(true)
        check(m.gain == 0.2, "no phone command yet: voice activity ducks to 0.2")
        m.setHeuristicDucked(false)
        check(m.gain == 1, "heuristic restore")
        m.apply(.duck(level: 0.35, durationMs: 500))
        check(m.gain == 0.35 && !m.heuristicAllowed, "phone duck: commanded level, heuristic retired")
        m.setHeuristicDucked(true)
        check(m.gain == 0.35 && !m.heuristicDucked, "voice activity no longer changes the gain")
        m.apply(.unduck(durationMs: 500))
        check(m.gain == 1, "phone unduck restores")
        m.setHeuristicDucked(true)
        check(m.gain == 1, "heuristic stays off for the rest of the session")
        m.apply(.setVolume(level: 0.5))
        check(m.gain == 0.5, "setVolume scales media")
        m.apply(.duck(level: 0.2, durationMs: 0))
        check(abs(m.gain - 0.1) < 1e-6, "duck multiplies the commanded volume")
        m.apply(.flush)
        check(abs(m.gain - 0.1) < 1e-6, "flush does not change the gain")
        m.reset()
        check(m == MediaGainModel(), "session end: unity, heuristic allowed again")

        var u = MediaGainModel()
        u.apply(.unduck(durationMs: 0))
        check(!u.heuristicAllowed, "an unduck alone also marks the phone as driving the duck")
    }
}
