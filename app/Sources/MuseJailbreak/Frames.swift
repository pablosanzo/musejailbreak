import Foundation

/// Codec del protocolo de multiplexado (idéntico en app, relay y cliente).
///
///     frame = [stream_id: u32 big-endian][flags: u8][payload]
///
/// flags: 0x01 = open, 0x02 = data, 0x04 = close
/// Cada mensaje binario del WebSocket contiene exactamente un frame.
/// El relay reenvía los frames opacos sin interpretarlos.
enum FrameFlags {
    static let open: UInt8 = 0x01
    static let data: UInt8 = 0x02
    static let close: UInt8 = 0x04
}

struct Frame {
    let streamID: UInt32
    let flags: UInt8
    let payload: Data

    static func encode(streamID: UInt32, flags: UInt8, payload: Data = Data()) -> Data {
        var out = Data(capacity: 5 + payload.count)
        // big-endian manual: Data no garantiza alineación para load(as:)
        out.append(UInt8((streamID >> 24) & 0xFF))
        out.append(UInt8((streamID >> 16) & 0xFF))
        out.append(UInt8((streamID >> 8) & 0xFF))
        out.append(UInt8(streamID & 0xFF))
        out.append(flags)
        out.append(payload)
        return out
    }

    static func decode(_ data: Data) -> Frame? {
        guard data.count >= 5 else { return nil }
        let b = [UInt8](data.prefix(4))
        let sid = (UInt32(b[0]) << 24) | (UInt32(b[1]) << 16)
                | (UInt32(b[2]) << 8) | UInt32(b[3])
        return Frame(streamID: sid, flags: data[4], payload: data.dropFirst(5))
    }
}
