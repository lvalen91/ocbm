// SPDX-License-Identifier: GPL-3.0-or-later
//! CRC-32 (IEEE 802.3, the zlib/gzip one) and a gzip (RFC 1952) + DEFLATE (RFC 1951) decoder.
//! The decoder follows the structure of zlib's contrib/puff (canonical Huffman decode one bit at a time):
//! small and slow, which is fine for the 64 KiB update environment it exists for.

pub fn crc32(data: &[u8]) -> u32 {
    crc32_update(0, data)
}

pub fn crc32_update(crc: u32, data: &[u8]) -> u32 {
    let mut c = !crc;
    for &b in data {
        c ^= b as u32;
        for _ in 0..8 {
            c = if c & 1 != 0 { (c >> 1) ^ 0xEDB8_8320 } else { c >> 1 };
        }
    }
    !c
}

struct Bits<'a> {
    data: &'a [u8],
    pos: usize,
    buf: u32,
    cnt: u32,
}

impl<'a> Bits<'a> {
    fn need(&mut self, n: u32) -> Result<u32, String> {
        while self.cnt < n {
            let b = *self.data.get(self.pos).ok_or("deflate stream ends early")?;
            self.pos += 1;
            self.buf |= (b as u32) << self.cnt;
            self.cnt += 8;
        }
        let v = if n == 0 { 0 } else { self.buf & ((1u32 << n) - 1) };
        self.buf = if n >= 32 { 0 } else { self.buf >> n };
        self.cnt -= n;
        Ok(v)
    }
    fn align(&mut self) {
        self.buf = 0;
        self.cnt = 0;
    }
}

struct Huff {
    count: [i32; 16],
    symbol: Vec<u16>,
}

/// Returns the code and the number of unused codes (0 complete, >0 incomplete, <0 over-subscribed).
fn construct(lengths: &[u8]) -> (Huff, i32) {
    let mut h = Huff { count: [0; 16], symbol: vec![0; lengths.len()] };
    for &l in lengths {
        h.count[l as usize] += 1;
    }
    if h.count[0] as usize == lengths.len() {
        return (h, 0);
    }
    let mut left: i32 = 1;
    for len in 1..16 {
        left <<= 1;
        left -= h.count[len];
        if left < 0 {
            return (h, left);
        }
    }
    let mut offs = [0i32; 16];
    for len in 1..15 {
        offs[len + 1] = offs[len] + h.count[len];
    }
    for (sym, &l) in lengths.iter().enumerate() {
        if l != 0 {
            h.symbol[offs[l as usize] as usize] = sym as u16;
            offs[l as usize] += 1;
        }
    }
    (h, left)
}

fn decode(b: &mut Bits, h: &Huff) -> Result<usize, String> {
    let (mut code, mut first, mut index) = (0i32, 0i32, 0i32);
    for len in 1..16 {
        code |= b.need(1)? as i32;
        let count = h.count[len];
        if code - count < first {
            return Ok(h.symbol[(index + (code - first)) as usize] as usize);
        }
        index += count;
        first += count;
        first <<= 1;
        code <<= 1;
    }
    Err("invalid Huffman code".into())
}

const LBASE: [u16; 29] = [3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59, 67, 83, 99, 115, 131, 163, 195, 227, 258];
const LEXT: [u8; 29] = [0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0];
const DBASE: [u16; 30] = [1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769, 1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577];
const DEXT: [u8; 30] = [0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13];

fn codes(b: &mut Bits, out: &mut Vec<u8>, limit: usize, lc: &Huff, dc: &Huff) -> Result<(), String> {
    loop {
        let sym = decode(b, lc)?;
        if sym < 256 {
            if out.len() >= limit {
                return Err(format!("inflated data exceeds {} bytes", limit));
            }
            out.push(sym as u8);
        } else if sym == 256 {
            return Ok(());
        } else {
            let s = sym - 257;
            if s >= 29 {
                return Err("invalid length symbol".into());
            }
            let len = LBASE[s] as usize + b.need(LEXT[s] as u32)? as usize;
            let ds = decode(b, dc)?;
            if ds >= 30 {
                return Err("invalid distance symbol".into());
            }
            let dist = DBASE[ds] as usize + b.need(DEXT[ds] as u32)? as usize;
            if dist > out.len() {
                return Err("distance too far back".into());
            }
            if out.len() + len > limit {
                return Err(format!("inflated data exceeds {} bytes", limit));
            }
            let start = out.len() - dist;
            for i in 0..len {
                let c = out[start + i];
                out.push(c);
            }
        }
    }
}

fn stored(b: &mut Bits, out: &mut Vec<u8>, limit: usize) -> Result<(), String> {
    b.align();
    let d = b.data;
    if b.pos + 4 > d.len() {
        return Err("stored block header truncated".into());
    }
    let len = u16::from_le_bytes([d[b.pos], d[b.pos + 1]]) as usize;
    let nlen = u16::from_le_bytes([d[b.pos + 2], d[b.pos + 3]]) as usize;
    if len != (!nlen & 0xFFFF) {
        return Err("stored block length check fails".into());
    }
    b.pos += 4;
    if b.pos + len > d.len() {
        return Err("stored block truncated".into());
    }
    if out.len() + len > limit {
        return Err(format!("inflated data exceeds {} bytes", limit));
    }
    out.extend_from_slice(&d[b.pos..b.pos + len]);
    b.pos += len;
    Ok(())
}

fn fixed(b: &mut Bits, out: &mut Vec<u8>, limit: usize) -> Result<(), String> {
    let mut l = [0u8; 288];
    for (i, x) in l.iter_mut().enumerate() {
        *x = match i {
            0..=143 => 8,
            144..=255 => 9,
            256..=279 => 7,
            _ => 8,
        };
    }
    let (lc, _) = construct(&l);
    let (dc, _) = construct(&[5u8; 30]);
    codes(b, out, limit, &lc, &dc)
}

fn dynamic(b: &mut Bits, out: &mut Vec<u8>, limit: usize) -> Result<(), String> {
    const ORDER: [usize; 19] = [16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15];
    let nlen = b.need(5)? as usize + 257;
    let ndist = b.need(5)? as usize + 1;
    let ncode = b.need(4)? as usize + 4;
    if nlen > 286 || ndist > 30 {
        return Err("bad dynamic block counts".into());
    }
    let mut lengths = [0u8; 320];
    for &o in ORDER.iter().take(ncode) {
        lengths[o] = b.need(3)? as u8;
    }
    let (cl, err) = construct(&lengths[..19]);
    if err != 0 {
        return Err("incomplete code-length code".into());
    }
    let mut i = 0;
    while i < nlen + ndist {
        let sym = decode(b, &cl)?;
        if sym < 16 {
            lengths[i] = sym as u8;
            i += 1;
        } else {
            let (val, rep) = match sym {
                16 => {
                    if i == 0 {
                        return Err("repeat with no first length".into());
                    }
                    (lengths[i - 1], 3 + b.need(2)? as usize)
                }
                17 => (0, 3 + b.need(3)? as usize),
                _ => (0, 11 + b.need(7)? as usize),
            };
            if i + rep > nlen + ndist {
                return Err("too many lengths".into());
            }
            for _ in 0..rep {
                lengths[i] = val;
                i += 1;
            }
        }
    }
    if lengths[256] == 0 {
        return Err("no end-of-block code".into());
    }
    let (lc, err) = construct(&lengths[..nlen]);
    if err < 0 || (err > 0 && nlen as i32 - lc.count[0] != 1) {
        return Err("bad literal/length code".into());
    }
    let (dc, err) = construct(&lengths[nlen..nlen + ndist]);
    if err < 0 || (err > 0 && ndist as i32 - dc.count[0] != 1) {
        return Err("bad distance code".into());
    }
    codes(b, out, limit, &lc, &dc)
}

/// Raw DEFLATE from the start of `data`; returns the output and the number of input bytes used
/// (the stream ends on a byte boundary after the final block).
pub fn inflate(data: &[u8], limit: usize) -> Result<(Vec<u8>, usize), String> {
    let mut b = Bits { data, pos: 0, buf: 0, cnt: 0 };
    let mut out = Vec::new();
    loop {
        let last = b.need(1)?;
        match b.need(2)? {
            0 => stored(&mut b, &mut out, limit)?,
            1 => fixed(&mut b, &mut out, limit)?,
            2 => dynamic(&mut b, &mut out, limit)?,
            _ => return Err("invalid block type".into()),
        }
        if last == 1 {
            break;
        }
    }
    Ok((out, b.pos))
}

/// One gzip member from the start of `data` (trailing bytes after it are ignored, as zlib's
/// decompressobj leaves them in unused_data). Header CRC (if flagged), trailer CRC-32 and ISIZE are checked.
pub fn gunzip(data: &[u8], limit: usize) -> Result<Vec<u8>, String> {
    if data.len() < 18 || data[0] != 0x1f || data[1] != 0x8b {
        return Err("not gzip (no 1f 8b magic)".into());
    }
    if data[2] != 8 {
        return Err("gzip method is not deflate".into());
    }
    let flg = data[3];
    if flg & 0xE0 != 0 {
        return Err("gzip reserved flags set".into());
    }
    let mut p = 10usize;
    if flg & 4 != 0 {
        if p + 2 > data.len() {
            return Err("gzip header truncated".into());
        }
        let xlen = u16::from_le_bytes([data[p], data[p + 1]]) as usize;
        p += 2 + xlen;
    }
    for bit in [8u8, 16u8] {
        if flg & bit != 0 {
            while p < data.len() && data[p] != 0 {
                p += 1;
            }
            p += 1;
        }
    }
    if flg & 2 != 0 {
        if p + 2 > data.len() {
            return Err("gzip header truncated".into());
        }
        let want = u16::from_le_bytes([data[p], data[p + 1]]);
        if (crc32(&data[..p]) & 0xFFFF) as u16 != want {
            return Err("gzip header CRC fails".into());
        }
        p += 2;
    }
    if p >= data.len() {
        return Err("gzip header truncated".into());
    }
    let (out, used) = inflate(&data[p..], limit)?;
    let t = p + used;
    if t + 8 > data.len() {
        return Err("gzip trailer missing (truncated gzip)".into());
    }
    let crc = u32::from_le_bytes(data[t..t + 4].try_into().unwrap());
    let isize = u32::from_le_bytes(data[t + 4..t + 8].try_into().unwrap());
    if crc != crc32(&out) {
        return Err("gzip CRC-32 fails".into());
    }
    if isize != out.len() as u32 {
        return Err("gzip ISIZE fails".into());
    }
    Ok(out)
}

/// A gzip member holding `data` in stored blocks (tests).
#[cfg(test)]
pub fn gzip_stored(data: &[u8]) -> Vec<u8> {
    let mut g = vec![0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3];
    let chunks: Vec<&[u8]> = if data.is_empty() { vec![&[][..]] } else { data.chunks(0xFFFF).collect() };
    for (i, c) in chunks.iter().enumerate() {
        g.push(if i + 1 == chunks.len() { 1 } else { 0 });
        let l = c.len() as u16;
        g.extend_from_slice(&l.to_le_bytes());
        g.extend_from_slice(&(!l).to_le_bytes());
        g.extend_from_slice(c);
    }
    g.extend_from_slice(&crc32(data).to_le_bytes());
    g.extend_from_slice(&(data.len() as u32).to_le_bytes());
    g
}

struct BitW {
    out: Vec<u8>,
    buf: u32,
    cnt: u32,
}

impl BitW {
    fn put(&mut self, v: u32, n: u32) {
        for i in 0..n {
            self.buf |= ((v >> i) & 1) << self.cnt;
            self.cnt += 1;
            if self.cnt == 8 {
                self.out.push(self.buf as u8);
                self.buf = 0;
                self.cnt = 0;
            }
        }
    }
    /// Huffman codes go most-significant bit first.
    fn code(&mut self, c: u32, n: u32) {
        for i in (0..n).rev() {
            self.put((c >> i) & 1, 1);
        }
    }
    fn lit(&mut self, sym: u32) {
        match sym {
            0..=143 => self.code(0x30 + sym, 8),
            144..=255 => self.code(0x190 + sym - 144, 9),
            256..=279 => self.code(sym - 256, 7),
            _ => self.code(0xC0 + sym - 280, 8),
        }
    }
}

/// A gzip member of `data` in one fixed-Huffman block using only distance-1 matches (run-length coding).
/// Used by the self-test to build synthetic update envs small enough for the 64 KiB update block.
pub fn gzip_rle(data: &[u8]) -> Vec<u8> {
    let mut w = BitW { out: vec![0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 3], buf: 0, cnt: 0 };
    w.put(1, 1);
    w.put(1, 2);
    let mut i = 0;
    while i < data.len() {
        w.lit(data[i] as u32);
        let mut run = 0;
        while i + 1 + run < data.len() && data[i + 1 + run] == data[i] && run < 258 {
            run += 1;
        }
        if run >= 3 {
            let s = (0..29).rev().find(|&s| LBASE[s] as usize <= run).unwrap();
            w.lit(257 + s as u32);
            w.put((run - LBASE[s] as usize) as u32, LEXT[s] as u32);
            w.code(0, 5);
            i += 1 + run;
        } else {
            i += 1;
        }
    }
    w.lit(256);
    if w.cnt > 0 {
        w.out.push(w.buf as u8);
    }
    let mut g = w.out;
    g.extend_from_slice(&crc32(data).to_le_bytes());
    g.extend_from_slice(&(data.len() as u32).to_le_bytes());
    g
}

fn unhex(s: &str) -> Vec<u8> {
    (0..s.len()).step_by(2).map(|i| u8::from_str_radix(&s[i..i + 2], 16).unwrap()).collect()
}

/// (name, gzip hex, expected output generator) — produced by CPython zlib (levels 9 / 0) on the build host.
pub fn vectors() -> Vec<(&'static str, Vec<u8>, Vec<u8>)> {
    let mut v = Vec::new();
    v.push(("gzip: empty input (fixed block)", unhex("1f8b080000000000021303000000000000000000"), Vec::new()));
    v.push((
        "gzip: 'hello world' (fixed Huffman)",
        unhex("1f8b0800000000000213cb48cdc9c95728cf2fca49010085114a0d0b000000"),
        b"hello world".to_vec(),
    ));
    let alphabet = b"aaaabbbcccdde fgh";
    let mut st: u32 = 1;
    let dyn_src: Vec<u8> = (0..3000)
        .map(|_| {
            st = st.wrapping_mul(1103515245).wrapping_add(12345);
            alphabet[((st >> 16) % 17) as usize]
        })
        .collect();
    v.push(("gzip: 3000 B LCG text (dynamic Huffman)", unhex(DYN_HEX.trim()), dyn_src));
    v
}

// CPython zlib.compressobj(9, DEFLATED, 31) of the 3000-byte LCG text above (one dynamic-Huffman block).
const DYN_HEX: &str = include_str!("dyn_vector.hex");

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn crc_check_value() {
        assert_eq!(crc32(b"123456789"), 0xCBF4_3926);
    }
    #[test]
    fn vectors_decode() {
        for (name, gz, want) in vectors() {
            assert_eq!(gunzip(&gz, 1 << 20).unwrap(), want, "{}", name);
        }
    }
    #[test]
    fn stored_roundtrip_and_trailing_garbage() {
        let data: Vec<u8> = (0..70000u32).map(|i| (i * 31) as u8).collect();
        let mut g = gzip_stored(&data);
        g.extend_from_slice(&[0u8; 100]);
        assert_eq!(gunzip(&g, 1 << 20).unwrap(), data);
        let mut bad = gzip_stored(&data);
        let n = bad.len();
        bad[n - 6] ^= 1;
        assert!(gunzip(&bad, 1 << 20).is_err());
        assert!(gunzip(&gzip_stored(&data), 1000).is_err());
    }
    #[test]
    fn rle_roundtrip() {
        let mut d = vec![0u8; 5000];
        d.extend(std::iter::repeat(0xFF).take(60000));
        d.extend((0..3000u32).map(|i| (i % 7) as u8));
        d.extend(std::iter::repeat(9).take(259));
        d.extend(std::iter::repeat(8).take(4));
        let g = gzip_rle(&d);
        assert!(g.len() < 4000, "{}", g.len());
        assert_eq!(gunzip(&g, 1 << 20).unwrap(), d);
    }
}
