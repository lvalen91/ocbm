// NowPlayingArtwork.swift — which cover image belongs to the current now-playing track.
//
// Foundation-only (compiled by tests/run_tests.sh); generic over the image type.
//
// Inputs (CH_METADATA):
//   nowPlaying JSON   `artworkId` (iAP2 0x5001 MediaItemArtworkFileTransferIdentifier) = the id the
//                     track's cover will be transferred under; `title` change = track change
//   META_ARTWORK      `[id u8][image]` = one completed transfer
//
// Rules:
//   1. An announced id selects only an image received under exactly that id.
//   2. An announced id different from the shown image's id removes the shown image.
//   3. A title change in a record without `artworkId` removes the shown image and the announced id.
//   4. With no announced id, a received image is shown (the transfer is the only statement about it).
//   5. Images received under an id other than the announced one are held until that id is announced
//      or the title changes.

import Foundation

struct NowPlayingArtwork<Image> {
    /// Images held under ids that are not the announced one (rule 5).
    static var maxHeld: Int { 4 }

    /// Id announced by the last `nowPlaying` that carried one; nil after rule 3 and after `reset`.
    private(set) var announcedId: Int?
    private(set) var image: Image?
    /// Id the shown `image` was received under.
    private(set) var imageId: Int?
    private var held: [(id: Int, image: Image)] = []

    var heldIds: [Int] { held.map(\.id) }

    init() {}

    /// One `nowPlaying` record. `titleChanged`: the record carries a title different from the one
    /// shown. `artworkId`: the record's value, nil when the key is absent.
    mutating func nowPlaying(titleChanged: Bool, artworkId: Int?) {
        if let v = artworkId {
            announcedId = v
            if titleChanged {
                // Held images predate this track unless they carry the id announced with it.
                held.removeAll { $0.id != v }
            }
            guard imageId != v else { return }
            if let i = held.firstIndex(where: { $0.id == v }) {
                image = held.remove(at: i).image
                imageId = v
            } else {
                image = nil
                imageId = nil
            }
        } else if titleChanged {
            announcedId = nil
            image = nil
            imageId = nil
            held.removeAll()
        }
    }

    /// One completed artwork transfer.
    mutating func received(id: Int, image img: Image) {
        if announcedId == nil || announcedId == id {
            image = img
            imageId = id
            held.removeAll { $0.id == id }
            return
        }
        held.removeAll { $0.id == id }
        held.append((id, img))
        if held.count > Self.maxHeld { held.removeFirst(held.count - Self.maxHeld) }
    }

    /// Playback ended or the phone session changed.
    mutating func reset() { self = NowPlayingArtwork() }
}
