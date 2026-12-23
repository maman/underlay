//! Convert the Mac's `Apple Color Emoji.ttc` into the CBDT/CBLC TrueType
//! font Linux font stacks render (run as `underlay-agent apple-emoji`,
//! from the guest's `/usr/lib/underlay/mount-fonts`).
//!
//! macOS stores its emoji as PNGs in the `sbix` table at 800 units per em;
//! FreeType and the desktops' toolkits expect `CBDT`/`CBLC` at 2048. This
//! mirrors `configs/linux.yaml` from samuelngs/apple-emoji-ttf (MIT): the
//! same eight strikes are packed into CBDT/CBLC Format 17, outlines and
//! `sbix` are dropped, a Windows Unicode UCS-4 and BMP cmap are added, and
//! metrics are rescaled to 2048 units per em. Apple leaves some glyphs out
//! of the smaller strikes and references directional variants with the
//! undocumented `flip` graphic type; those glyphs are backfilled from the
//! 160 px strike and `flip` images are mirrored horizontally. No fontTools
//! or other tools are needed in the guest.

use anyhow::{Context, Result, bail, ensure};
use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::{Cursor, Write};
use std::path::Path;

const TARGET_UPEM: u16 = 2048;
const STRIKES: [u16; 8] = [20, 26, 32, 40, 48, 52, 64, 96];
const PNG_SIGNATURE: [u8; 8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
const ALLOWED_PNG_CHUNKS: [&[u8; 4]; 6] = [b"IHDR", b"PLTE", b"tRNS", b"sRGB", b"IDAT", b"IEND"];
const DROP_TABLES: [&[u8; 4]; 9] = [
    b"sbix", b"glyf", b"loca", b"cvt ", b"fpgm", b"prep", b"CFF ", b"CFF2", b"VORG",
];

/// `underlay-agent apple-emoji INPUT.ttc OUTPUT.ttf`.
pub fn main(args: &[String]) -> Result<()> {
    let [input, output] = args else {
        bail!("usage: underlay-agent apple-emoji INPUT.ttc OUTPUT.ttf");
    };
    let data = fs::read(input).with_context(|| format!("reading {input}"))?;
    let font = Font::parse(&data).with_context(|| format!("reading the font in {input}"))?;
    let converted = convert(&font).with_context(|| format!("converting {input}"))?;
    let mut file = fs::File::create(Path::new(output)).with_context(|| format!("creating {output}"))?;
    file.write_all(&converted)
        .with_context(|| format!("writing {output}"))?;
    Ok(())
}

fn u16_at(data: &[u8], offset: usize) -> Result<u16> {
    let end = offset.checked_add(2).context("offset overflow")?;
    let bytes = data
        .get(offset..end)
        .with_context(|| format!("truncated at {offset}"))?;
    Ok(u16::from_be_bytes([bytes[0], bytes[1]]))
}

fn i16_at(data: &[u8], offset: usize) -> Result<i16> {
    let end = offset.checked_add(2).context("offset overflow")?;
    let bytes = data
        .get(offset..end)
        .with_context(|| format!("truncated at {offset}"))?;
    Ok(i16::from_be_bytes([bytes[0], bytes[1]]))
}

fn u32_at(data: &[u8], offset: usize) -> Result<u32> {
    let end = offset.checked_add(4).context("offset overflow")?;
    let bytes = data
        .get(offset..end)
        .with_context(|| format!("truncated at {offset}"))?;
    Ok(u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]))
}

fn set_u16(data: &mut [u8], offset: usize, value: u16) -> Result<()> {
    let end = offset.checked_add(2).context("offset overflow")?;
    let slot = data
        .get_mut(offset..end)
        .with_context(|| format!("truncated at {offset}"))?;
    slot.copy_from_slice(&value.to_be_bytes());
    Ok(())
}

fn set_i16(data: &mut [u8], offset: usize, value: i16) -> Result<()> {
    let end = offset.checked_add(2).context("offset overflow")?;
    let slot = data
        .get_mut(offset..end)
        .with_context(|| format!("truncated at {offset}"))?;
    slot.copy_from_slice(&value.to_be_bytes());
    Ok(())
}

fn set_u32(data: &mut [u8], offset: usize, value: u32) -> Result<()> {
    let end = offset.checked_add(4).context("offset overflow")?;
    let slot = data
        .get_mut(offset..end)
        .with_context(|| format!("truncated at {offset}"))?;
    slot.copy_from_slice(&value.to_be_bytes());
    Ok(())
}

fn tag_name(tag: &[u8; 4]) -> String {
    String::from_utf8_lossy(tag).into_owned()
}

struct Font<'a> {
    sfnt_version: [u8; 4],
    tables: BTreeMap<[u8; 4], &'a [u8]>,
    num_glyphs: usize,
    upem: u16,
}

impl<'a> Font<'a> {
    fn parse(data: &'a [u8]) -> Result<Self> {
        let base = if data.starts_with(b"ttcf") {
            let count = u32_at(data, 8).context("truncated TTC header")?;
            ensure!(count > 0, "the TTC has no fonts");
            u32_at(data, 12).context("truncated TTC header")? as usize
        } else {
            0
        };
        let header = data
            .get(base..base.checked_add(12).context("offset overflow")?)
            .context("missing SFNT header")?;
        let sfnt_version = [header[0], header[1], header[2], header[3]];
        let num_tables = u16_at(data, base + 4)? as usize;
        ensure!(num_tables > 0, "the font has no tables");
        let mut tables = BTreeMap::new();
        let directory = base.checked_add(12).context("offset overflow")?;
        for i in 0..num_tables {
            let record = directory.checked_add(i * 16).context("offset overflow")?;
            let tag = data.get(record..record + 4).context("truncated table directory")?;
            let tag = [tag[0], tag[1], tag[2], tag[3]];
            let offset = u32_at(data, record + 8)? as usize;
            let length = u32_at(data, record + 12)? as usize;
            let end = offset.checked_add(length).context("table offset overflow")?;
            let bytes = data
                .get(offset..end)
                .with_context(|| format!("truncated table {}", tag_name(&tag)))?;
            tables.insert(tag, bytes);
        }
        let head = tables.get(b"head").context("the font has no head table")?;
        let maxp = tables.get(b"maxp").context("the font has no maxp table")?;
        let hhea = tables.get(b"hhea").context("the font has no hhea table")?;
        ensure!(head.len() >= 54, "the head table is too short");
        ensure!(maxp.len() >= 6, "the maxp table is too short");
        ensure!(hhea.len() >= 36, "the hhea table is too short");
        ensure!(tables.contains_key(b"sbix"), "the font has no sbix table");
        ensure!(tables.contains_key(b"cmap"), "the font has no cmap table");
        ensure!(tables.contains_key(b"hmtx"), "the font has no hmtx table");
        let num_glyphs = u16_at(maxp, 4)? as usize;
        let upem = u16_at(head, 18)?;
        ensure!(num_glyphs > 0, "the font has no glyphs");
        ensure!(upem > 0, "the font has no units per em");
        Ok(Self {
            sfnt_version,
            tables,
            num_glyphs,
            upem,
        })
    }

    fn table(&self, tag: &[u8; 4]) -> Result<&'a [u8]> {
        self.tables
            .get(tag)
            .copied()
            .with_context(|| format!("the font has no {} table", tag_name(tag)))
    }
}

fn convert(font: &Font) -> Result<Vec<u8>> {
    let mut tables: BTreeMap<[u8; 4], Vec<u8>> = font.tables.iter().map(|(tag, data)| (*tag, data.to_vec())).collect();
    for tag in DROP_TABLES {
        tables.remove(tag);
    }
    scale_metrics(font, &mut tables)?;
    let cmap = tables.get(b"cmap").context("the font has no cmap table")?;
    let cmap = rewrite_cmap(cmap)?;
    tables.insert(*b"cmap", cmap);
    let (cbdt, cblc) = build_bitmaps(font)?;
    tables.insert(*b"CBDT", cbdt);
    tables.insert(*b"CBLC", cblc);
    let head = tables.get_mut(b"head").context("the font has no head table")?;
    ensure!(head.len() >= 12, "the head table is too short");
    head[8..12].fill(0); // checkSumAdjustment, set again after writing the tables
    build_sfnt(font.sfnt_version, &tables)
}

fn ot_round(value: f64) -> i32 {
    (value + 0.5).floor() as i32
}

fn py_round(value: f64) -> i32 {
    let floor = value.floor();
    let frac = value - floor;
    if frac > 0.5 || (frac == 0.5 && (floor as i64).rem_euclid(2) != 0) {
        (floor + 1.0) as i32
    } else {
        floor as i32
    }
}

fn put_scaled_i16(data: &mut [u8], offset: usize, factor: f64) -> Result<()> {
    let value = i16_at(data, offset)? as i32;
    let scaled = ot_round(value as f64 * factor).clamp(i16::MIN as i32, i16::MAX as i32) as i16;
    set_i16(data, offset, scaled)
}

fn put_scaled_u16(data: &mut [u8], offset: usize, factor: f64) -> Result<()> {
    let value = u16_at(data, offset)? as i32;
    let scaled = ot_round(value as f64 * factor).clamp(0, u16::MAX as i32) as u16;
    set_u16(data, offset, scaled)
}

fn scale_metrics(font: &Font, tables: &mut BTreeMap<[u8; 4], Vec<u8>>) -> Result<()> {
    let factor = TARGET_UPEM as f64 / font.upem as f64;
    let rescale = font.upem != TARGET_UPEM;

    let head = tables.get_mut(b"head").context("the font has no head table")?;
    ensure!(head.len() >= 54, "the head table is too short");
    if rescale {
        for offset in [36, 38, 40, 42] {
            put_scaled_i16(head, offset, factor)?;
        }
    }
    set_u16(head, 18, TARGET_UPEM)?;
    set_u16(head, 44, 0)?; // macStyle: regular, like the Linux recipe

    if rescale {
        let hhea = tables.get_mut(b"hhea").context("the font has no hhea table")?;
        ensure!(hhea.len() >= 36, "the hhea table is too short");
        for offset in [4, 6, 8, 12, 14, 16, 22] {
            put_scaled_i16(hhea, offset, factor)?;
        }
        put_scaled_u16(hhea, 10, factor)?;

        if let Some(vhea) = tables.get_mut(b"vhea")
            && vhea.len() >= 36
        {
            for offset in [4, 6, 8, 12, 14, 16, 22] {
                put_scaled_i16(vhea, offset, factor)?;
            }
            put_scaled_u16(vhea, 10, factor)?;
        }

        if let Some(os2) = tables.get_mut(b"OS/2") {
            let version = u16_at(os2, 0).unwrap_or(0);
            if os2.len() >= 30 {
                for offset in [2, 10, 12, 14, 16, 18, 20, 22, 24, 26, 28] {
                    put_scaled_i16(os2, offset, factor)?;
                }
            }
            if os2.len() >= 78 {
                for offset in [68, 70, 72] {
                    put_scaled_i16(os2, offset, factor)?;
                }
                put_scaled_u16(os2, 74, factor)?;
                put_scaled_u16(os2, 76, factor)?;
            }
            if version >= 2 && os2.len() >= 90 {
                for offset in [86, 88] {
                    put_scaled_i16(os2, offset, factor)?;
                }
            }
        }

        if let Some(post) = tables.get_mut(b"post")
            && post.len() >= 12
        {
            put_scaled_i16(post, 8, factor)?;
            put_scaled_i16(post, 10, factor)?;
        }

        let hmtx_len = metric_length(font, tables, b"hhea", b"hmtx")?;
        scale_metrics_table(
            tables.get_mut(b"hmtx").context("the font has no hmtx table")?,
            hmtx_len.0,
            hmtx_len.1,
            factor,
        )?;
        if tables.contains_key(b"vhea") && tables.contains_key(b"vmtx") {
            let vm = metric_length(font, tables, b"vhea", b"vmtx")?;
            scale_metrics_table(
                tables.get_mut(b"vmtx").context("the font has no vmtx table")?,
                vm.0,
                vm.1,
                factor,
            )?;
        }

        if let Some(gpos) = tables.get_mut(b"GPOS") {
            scale_gpos_anchors(gpos, factor)?;
        }
    }
    Ok(())
}

/// The number of long metrics and glyphs for hmtx or vmtx, from the
/// corresponding header table in the source font.
fn metric_length(
    font: &Font,
    tables: &BTreeMap<[u8; 4], Vec<u8>>,
    header: &[u8; 4],
    metrics: &[u8; 4],
) -> Result<(usize, usize)> {
    let h = if tables.contains_key(header) {
        font.table(header)?
    } else {
        bail!("the font has no {} table", tag_name(header));
    };
    ensure!(h.len() >= 36, "the {} table is too short", tag_name(header));
    let long = u16_at(h, 34)? as usize;
    let glyphs = font.num_glyphs;
    ensure!(
        long > 0 && long <= glyphs,
        "invalid long metric count in {}",
        tag_name(header)
    );
    let needed = long
        .checked_mul(4)
        .and_then(|v| v.checked_add((glyphs - long) * 2))
        .context("metric table size overflow")?;
    ensure!(
        font.table(metrics)?.len() >= needed,
        "the {} table is too short",
        tag_name(metrics)
    );
    Ok((long, glyphs))
}

fn scale_metrics_table(data: &mut [u8], long: usize, glyphs: usize, factor: f64) -> Result<()> {
    for i in 0..long {
        put_scaled_u16(data, i * 4, factor)?;
        put_scaled_i16(data, i * 4 + 2, factor)?;
    }
    for i in long..glyphs {
        put_scaled_i16(data, long * 4 + (i - long) * 2, factor)?;
    }
    Ok(())
}

fn scale_gpos_anchors(gpos: &mut [u8], factor: f64) -> Result<()> {
    if gpos.len() < 10 || u32_at(gpos, 0)? != 0x0001_0000 {
        return Ok(());
    }
    let lookup_list = u16_at(gpos, 8)? as usize;
    let lookup_count = u16_at(gpos, lookup_list)? as usize;
    let mut anchors = BTreeSet::new();
    for i in 0..lookup_count {
        let lookup = lookup_list + u16_at(gpos, lookup_list + 2 + i * 2)? as usize;
        if u16_at(gpos, lookup)? != 4 {
            continue;
        }
        let subtables = u16_at(gpos, lookup + 4)? as usize;
        for j in 0..subtables {
            let subtable = lookup + u16_at(gpos, lookup + 6 + j * 2)? as usize;
            if u16_at(gpos, subtable)? != 1 {
                continue;
            }
            let class_count = u16_at(gpos, subtable + 6)? as usize;
            let mark_array = subtable + u16_at(gpos, subtable + 8)? as usize;
            let base_array = subtable + u16_at(gpos, subtable + 10)? as usize;
            let marks = u16_at(gpos, mark_array)? as usize;
            for m in 0..marks {
                let offset = u16_at(gpos, mark_array + 2 + m * 4 + 2)? as usize;
                if offset != 0 {
                    anchors.insert(mark_array + offset);
                }
            }
            let bases = u16_at(gpos, base_array)? as usize;
            for b in 0..bases {
                for c in 0..class_count {
                    let offset = u16_at(gpos, base_array + 2 + (b * class_count + c) * 2)? as usize;
                    if offset != 0 {
                        anchors.insert(base_array + offset);
                    }
                }
            }
        }
    }
    for anchor in anchors {
        if anchor + 6 > gpos.len() {
            continue;
        }
        let format = u16_at(gpos, anchor)?;
        if !(1..=3).contains(&format) {
            continue;
        }
        put_scaled_i16(gpos, anchor + 2, factor)?;
        put_scaled_i16(gpos, anchor + 4, factor)?;
    }
    Ok(())
}

struct CmapRecord {
    platform: u16,
    encoding: u16,
    bytes: Vec<u8>,
}

fn subtable_length(format: u16, data: &[u8], offset: usize) -> Result<usize> {
    let length = match format {
        0 | 2 | 4 | 6 => u16_at(data, offset + 2)? as usize,
        8 | 10 | 12 | 13 => u32_at(data, offset + 4)? as usize,
        14 => u32_at(data, offset + 2)? as usize,
        other => bail!("unsupported cmap subtable format {other}"),
    };
    Ok(length)
}

fn rewrite_cmap(cmap: &[u8]) -> Result<Vec<u8>> {
    ensure!(cmap.len() >= 4, "the cmap table is too short");
    let count = u16_at(cmap, 2)? as usize;
    let mut records = Vec::with_capacity(count + 2);
    for i in 0..count {
        let record = 4 + i * 8;
        let platform = u16_at(cmap, record)?;
        let encoding = u16_at(cmap, record + 2)?;
        let offset = u32_at(cmap, record + 4)? as usize;
        let format = u16_at(cmap, offset)?;
        let length = subtable_length(format, cmap, offset)?;
        let end = offset.checked_add(length).context("cmap subtable offset overflow")?;
        let bytes = cmap.get(offset..end).context("truncated cmap subtable")?.to_vec();
        records.push(CmapRecord {
            platform,
            encoding,
            bytes,
        });
    }
    let has = |records: &[CmapRecord], platform: u16, encoding: u16| {
        records.iter().any(|r| r.platform == platform && r.encoding == encoding)
    };
    let need_ucs4 = !has(&records, 3, 10);
    let need_bmp = !has(&records, 3, 1);
    if need_ucs4 || need_bmp {
        let map = full_unicode_map(&records)?;
        if need_ucs4 && !map.is_empty() {
            records.push(CmapRecord {
                platform: 3,
                encoding: 10,
                bytes: build_format12(&map),
            });
        }
        if need_bmp {
            let bmp: BTreeMap<u32, u16> = map
                .iter()
                .filter(|(code, _)| **code <= 0xFFFF)
                .map(|(code, gid)| (*code, *gid))
                .collect();
            if !bmp.is_empty() {
                records.push(CmapRecord {
                    platform: 3,
                    encoding: 1,
                    bytes: build_format4(&bmp)?,
                });
            }
        }
    }
    // OpenType requires encoding records sorted by platform and encoding.
    // Qt's cmap lookup misses every non-BMP code point in an unsorted table.
    records.sort_by_key(|record| (record.platform, record.encoding));
    let header_len = 4 + records.len() * 8;
    let mut out = vec![0u8; header_len];
    set_u16(&mut out, 0, 0)?;
    set_u16(&mut out, 2, records.len() as u16)?;
    for (i, record) in records.iter().enumerate() {
        while out.len() % 4 != 0 {
            out.push(0);
        }
        let offset = u32::try_from(out.len()).context("cmap table too large")?;
        let at = 4 + i * 8;
        set_u16(&mut out, at, record.platform)?;
        set_u16(&mut out, at + 2, record.encoding)?;
        set_u32(&mut out, at + 4, offset)?;
        out.extend_from_slice(&record.bytes);
    }
    Ok(out)
}

fn full_unicode_map(records: &[CmapRecord]) -> Result<BTreeMap<u32, u16>> {
    for (platform, encoding) in [(3, 10), (3, 4), (0, 4), (0, 6)] {
        for record in records {
            if record.platform == platform && record.encoding == encoding && u16_at(&record.bytes, 0)? == 12 {
                return parse_format12(&record.bytes);
            }
        }
    }
    for record in records {
        if u16_at(&record.bytes, 0)? == 12 {
            return parse_format12(&record.bytes);
        }
    }
    for (platform, encoding) in [(3, 1), (0, 3), (0, 0)] {
        for record in records {
            if record.platform == platform && record.encoding == encoding && u16_at(&record.bytes, 0)? == 4 {
                return parse_format4(&record.bytes);
            }
        }
    }
    for record in records {
        if u16_at(&record.bytes, 0)? == 4 {
            return parse_format4(&record.bytes);
        }
    }
    Ok(BTreeMap::new())
}

fn parse_format12(data: &[u8]) -> Result<BTreeMap<u32, u16>> {
    ensure!(data.len() >= 16, "truncated cmap format 12");
    let groups = u32_at(data, 12)? as usize;
    ensure!(data.len() >= 16 + groups * 12, "truncated cmap format 12 groups");
    let mut map = BTreeMap::new();
    for g in 0..groups {
        let pos = 16 + g * 12;
        let start = u32_at(data, pos)?;
        let end = u32_at(data, pos + 4)?;
        let start_gid = u32_at(data, pos + 8)?;
        ensure!(start <= end, "invalid cmap format 12 group");
        ensure!(
            end <= 0x10FFFF && end - start <= 0x110000,
            "cmap format 12 group too large"
        );
        for code in start..=end {
            let gid = start_gid.saturating_add(code - start);
            if gid > 0 && gid <= u16::MAX as u32 {
                map.insert(code, gid as u16);
            }
        }
    }
    Ok(map)
}

fn parse_format4(data: &[u8]) -> Result<BTreeMap<u32, u16>> {
    ensure!(data.len() >= 14, "truncated cmap format 4");
    let seg_count_x2 = u16_at(data, 6)? as usize;
    ensure!(seg_count_x2.is_multiple_of(2), "invalid cmap format 4 segment count");
    let seg_count = seg_count_x2 / 2;
    let end_codes = 14;
    let start_codes = end_codes + seg_count * 2 + 2;
    let deltas = start_codes + seg_count * 2;
    let range_offsets = deltas + seg_count * 2;
    ensure!(
        data.len() >= range_offsets + seg_count * 2,
        "truncated cmap format 4 arrays"
    );
    let mut map = BTreeMap::new();
    for i in 0..seg_count {
        let start = u16_at(data, start_codes + i * 2)? as u32;
        let end = u16_at(data, end_codes + i * 2)? as u32;
        let delta = i16_at(data, deltas + i * 2)? as i32;
        let range_offset = u16_at(data, range_offsets + i * 2)? as usize;
        if start == 0xFFFF && end == 0xFFFF {
            continue;
        }
        ensure!(start <= end, "invalid cmap format 4 segment");
        for code in start..=end {
            let gid = if range_offset == 0 {
                ((code as i32 + delta) & 0xFFFF) as u16
            } else {
                let pos = range_offsets + i * 2 + range_offset + 2 * (code - start) as usize;
                let raw = u16_at(data, pos).unwrap_or(0);
                if raw == 0 {
                    0
                } else {
                    ((raw as i32 + delta) & 0xFFFF) as u16
                }
            };
            if gid != 0 {
                map.insert(code, gid);
            }
        }
    }
    Ok(map)
}

fn build_format12(map: &BTreeMap<u32, u16>) -> Vec<u8> {
    let entries: Vec<(u32, u16)> = map
        .iter()
        .filter(|(_, gid)| **gid != 0)
        .map(|(code, gid)| (*code, *gid))
        .collect();
    let mut groups: Vec<(u32, u32, u32)> = Vec::new();
    for (code, gid) in entries {
        if let Some(last) = groups.last_mut() {
            let expected = last.2 + (code - last.0);
            if code == last.1 + 1 && expected == gid as u32 {
                last.1 = code;
                continue;
            }
        }
        groups.push((code, code, gid as u32));
    }
    let mut out = Vec::with_capacity(16 + groups.len() * 12);
    out.extend_from_slice(&12u16.to_be_bytes());
    out.extend_from_slice(&0u16.to_be_bytes());
    out.extend_from_slice(&((16 + groups.len() * 12) as u32).to_be_bytes());
    out.extend_from_slice(&0u32.to_be_bytes());
    out.extend_from_slice(&(groups.len() as u32).to_be_bytes());
    for (start, end, gid) in groups {
        out.extend_from_slice(&start.to_be_bytes());
        out.extend_from_slice(&end.to_be_bytes());
        out.extend_from_slice(&gid.to_be_bytes());
    }
    out
}

struct Segment {
    start: u16,
    end: u16,
    delta: i16,
}

fn build_format4(map: &BTreeMap<u32, u16>) -> Result<Vec<u8>> {
    let mut segments: Vec<Segment> = Vec::new();
    for (&code, &gid) in map {
        if code > 0xFFFF || gid == 0 || code == 0xFFFF {
            continue;
        }
        let code = code as u16;
        let delta = (gid as i32 - code as i32) as i16;
        if let Some(last) = segments.last_mut()
            && last.end != 0xFFFF
            && code == last.end + 1
            && delta == last.delta
        {
            last.end = code;
            continue;
        }
        segments.push(Segment {
            start: code,
            end: code,
            delta,
        });
    }
    segments.push(Segment {
        start: 0xFFFF,
        end: 0xFFFF,
        delta: 1,
    });
    let seg_count = segments.len();
    let seg_count_x2 = u16::try_from(seg_count * 2).context("too many cmap format 4 segments")?;
    let length = u16::try_from(16 + seg_count * 8).context("cmap format 4 too large")?;
    let mut power = 1usize;
    while power * 2 <= seg_count {
        power *= 2;
    }
    let search_range = u16::try_from(power * 2).context("cmap format 4 search range")?;
    let entry_selector = power.trailing_zeros() as u16;
    let range_shift = seg_count_x2 - search_range;
    let mut out = vec![0u8; length as usize];
    set_u16(&mut out, 0, 4)?;
    set_u16(&mut out, 2, length)?;
    set_u16(&mut out, 4, 0)?;
    set_u16(&mut out, 6, seg_count_x2)?;
    set_u16(&mut out, 8, search_range)?;
    set_u16(&mut out, 10, entry_selector)?;
    set_u16(&mut out, 12, range_shift)?;
    let end_codes = 14;
    let start_codes = end_codes + seg_count * 2 + 2;
    let deltas = start_codes + seg_count * 2;
    let range_offsets = deltas + seg_count * 2;
    for (i, segment) in segments.iter().enumerate() {
        set_u16(&mut out, end_codes + i * 2, segment.end)?;
        set_u16(&mut out, start_codes + i * 2, segment.start)?;
        set_i16(&mut out, deltas + i * 2, segment.delta)?;
        set_u16(&mut out, range_offsets + i * 2, 0)?;
    }
    Ok(out)
}

struct FontMetrics {
    upem: i32,
    ascent: i32,
    descent: i32,
}

impl FontMetrics {
    fn read(font: &Font) -> Result<Self> {
        let hhea = font.table(b"hhea")?;
        Ok(Self {
            upem: font.upem as i32,
            ascent: i16_at(hhea, 4)? as i32,
            descent: (i16_at(hhea, 6)? as i32).abs(),
        })
    }
}

struct SbixStrike<'a> {
    data: &'a [u8],
    offsets: Vec<u32>,
}

fn parse_sbix<'a>(sbix: &'a [u8], num_glyphs: usize) -> Result<BTreeMap<u16, SbixStrike<'a>>> {
    ensure!(sbix.len() >= 8, "the sbix table is too short");
    let count = u32_at(sbix, 4)? as usize;
    ensure!(count > 0, "the sbix table has no strikes");
    ensure!(sbix.len() >= 8 + count * 4, "truncated sbix strike offsets");
    let mut strikes = BTreeMap::new();
    for i in 0..count {
        let base = u32_at(sbix, 8 + i * 4)? as usize;
        let data = sbix.get(base..).context("invalid sbix strike offset")?;
        ensure!(data.len() >= 4, "truncated sbix strike");
        let ppem = u16_at(data, 0)?;
        let offsets_bytes = (num_glyphs + 1).checked_mul(4).context("too many glyphs for sbix")?;
        ensure!(data.len() >= 4 + offsets_bytes, "truncated sbix glyph offsets");
        let mut offsets = Vec::with_capacity(num_glyphs + 1);
        for gid in 0..=num_glyphs {
            let offset = u32_at(data, 4 + gid * 4)?;
            ensure!(offset as usize <= data.len(), "sbix glyph offset out of range");
            offsets.push(offset);
        }
        ensure!(!strikes.contains_key(&ppem), "duplicate sbix strike ppem {ppem}");
        strikes.insert(ppem, SbixStrike { data, offsets });
    }
    Ok(strikes)
}

struct SbixImage<'a> {
    png: &'a [u8],
    flip: bool,
}

fn sbix_glyph<'a>(strike: &SbixStrike<'a>, gid: usize, depth: u8, flip: bool) -> Result<Option<SbixImage<'a>>> {
    ensure!(depth < 8, "sbix reference loop at glyph {gid}");
    let start = *strike.offsets.get(gid).context("sbix glyph index out of range")? as usize;
    let end = *strike.offsets.get(gid + 1).context("sbix glyph index out of range")? as usize;
    ensure!(start <= end && end <= strike.data.len(), "invalid sbix glyph offsets");
    let record = &strike.data[start..end];
    if record.is_empty() {
        return Ok(None);
    }
    ensure!(record.len() >= 8, "sbix glyph {gid} header is too short");
    let kind = &record[4..8];
    let payload = &record[8..];
    match kind {
        b"png " => Ok(Some(SbixImage { png: payload, flip })),
        b"dupe" | b"flip" => {
            ensure!(payload.len() >= 2, "sbix glyph {gid} reference is too short");
            let target = u16::from_be_bytes([payload[0], payload[1]]) as usize;
            ensure!(
                target < strike.offsets.len() - 1,
                "sbix glyph {gid} reference is out of range"
            );
            let mirrored = flip ^ (kind == b"flip".as_slice());
            sbix_glyph(strike, target, depth + 1, mirrored)
        }
        _ => Ok(None),
    }
}

fn decode_rgba(data: &[u8]) -> Result<(u32, u32, Vec<u8>)> {
    let mut decoder = png::Decoder::new(Cursor::new(data));
    decoder.set_transformations(png::Transformations::normalize_to_color8() | png::Transformations::ALPHA);
    let mut reader = decoder.read_info().context("invalid PNG header")?;
    let size = reader.output_buffer_size().context("PNG is too large")?;
    let mut buf = vec![0u8; size];
    let info = reader.next_frame(&mut buf).context("invalid PNG image")?;
    ensure!(
        info.bit_depth == png::BitDepth::Eight,
        "unsupported PNG bit depth {:?}",
        info.bit_depth
    );
    let pixels = &buf[..info.buffer_size()];
    let count = (info.width as usize)
        .checked_mul(info.height as usize)
        .context("PNG dimensions are too large")?;
    let rgba = match info.color_type {
        png::ColorType::Rgba => {
            ensure!(pixels.len() == count * 4, "unexpected RGBA PNG buffer size");
            pixels.to_vec()
        }
        png::ColorType::Rgb => {
            ensure!(pixels.len() == count * 3, "unexpected RGB PNG buffer size");
            let mut out = Vec::with_capacity(count * 4);
            for pixel in pixels.as_chunks::<3>().0 {
                out.extend_from_slice(&[pixel[0], pixel[1], pixel[2], 255]);
            }
            out
        }
        png::ColorType::GrayscaleAlpha => {
            ensure!(pixels.len() == count * 2, "unexpected grayscale PNG buffer size");
            let mut out = Vec::with_capacity(count * 4);
            for pixel in pixels.as_chunks::<2>().0 {
                out.extend_from_slice(&[pixel[0], pixel[0], pixel[0], pixel[1]]);
            }
            out
        }
        png::ColorType::Grayscale => {
            ensure!(pixels.len() == count, "unexpected grayscale PNG buffer size");
            let mut out = Vec::with_capacity(count * 4);
            for &pixel in pixels {
                out.extend_from_slice(&[pixel, pixel, pixel, 255]);
            }
            out
        }
        other => bail!("unsupported PNG color type {other:?}"),
    };
    Ok((info.width, info.height, rgba))
}

fn encode_png(width: u32, height: u32, rgba: &[u8]) -> Result<Vec<u8>> {
    let mut out = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut out, width, height);
        encoder.set_color(png::ColorType::Rgba);
        encoder.set_depth(png::BitDepth::Eight);
        let mut writer = encoder.write_header().context("writing PNG header")?;
        writer.write_image_data(rgba).context("writing PNG pixels")?;
        writer.finish().context("finishing PNG")?;
    }
    Ok(out)
}

fn flip_rgba(rgba: &[u8], width: u32, height: u32) -> Vec<u8> {
    let row = width as usize * 4;
    let mut out = vec![0u8; rgba.len()];
    for y in 0..height as usize {
        let src = &rgba[y * row..(y + 1) * row];
        let dst = &mut out[y * row..(y + 1) * row];
        for x in 0..width as usize {
            let from = (width as usize - 1 - x) * 4;
            dst[x * 4..x * 4 + 4].copy_from_slice(&src[from..from + 4]);
        }
    }
    out
}

fn lanczos(x: f32) -> f32 {
    if x == 0.0 {
        1.0
    } else if x.abs() >= 3.0 {
        0.0
    } else {
        let pi_x = std::f32::consts::PI * x;
        3.0 * pi_x.sin() * (pi_x / 3.0).sin() / (pi_x * pi_x)
    }
}

fn resize_weights(src: usize, dst: usize) -> Vec<Vec<(usize, f32)>> {
    let scale = src as f32 / dst as f32;
    let filter_scale = scale.max(1.0);
    let mut weights = Vec::with_capacity(dst);
    for i in 0..dst {
        let center = (i as f32 + 0.5) * scale - 0.5;
        let radius = 3.0 * filter_scale;
        let lo = (center - radius).floor().max(0.0) as usize;
        let hi = (center + radius).ceil().min(src as f32 - 1.0) as usize;
        let mut row = Vec::new();
        let mut sum = 0.0f32;
        for j in lo..=hi {
            let weight = lanczos((j as f32 - center) / filter_scale);
            if weight != 0.0 {
                row.push((j, weight));
                sum += weight;
            }
        }
        if sum.abs() < 1e-6 {
            row.clear();
            let j = center.round().clamp(0.0, (src - 1) as f32) as usize;
            row.push((j, 1.0));
            sum = 1.0;
        }
        for (_, weight) in &mut row {
            *weight /= sum;
        }
        weights.push(row);
    }
    weights
}

/// Lanczos3 resize on premultiplied RGBA, like the upstream Pillow build.
fn resize_rgba(rgba: &[u8], src_w: u32, src_h: u32, dst_w: u32, dst_h: u32) -> Vec<u8> {
    let (sw, sh, dw, dh) = (src_w as usize, src_h as usize, dst_w as usize, dst_h as usize);
    let mut source = vec![0f32; sw * sh * 4];
    for i in 0..sw * sh {
        let alpha = rgba[i * 4 + 3] as f32;
        let factor = alpha / 255.0;
        source[i * 4] = rgba[i * 4] as f32 * factor;
        source[i * 4 + 1] = rgba[i * 4 + 1] as f32 * factor;
        source[i * 4 + 2] = rgba[i * 4 + 2] as f32 * factor;
        source[i * 4 + 3] = alpha;
    }
    let xw = resize_weights(sw, dw);
    let mut middle = vec![0f32; dw * sh * 4];
    if sw == dw {
        middle.copy_from_slice(&source);
    } else {
        for y in 0..sh {
            for (x, weights) in xw.iter().enumerate() {
                let mut out = [0f32; 4];
                for &(sx, weight) in weights {
                    let at = (y * sw + sx) * 4;
                    for c in 0..4 {
                        out[c] += source[at + c] * weight;
                    }
                }
                middle[(y * dw + x) * 4..(y * dw + x) * 4 + 4].copy_from_slice(&out);
            }
        }
    }
    let yw = resize_weights(sh, dh);
    let mut result = vec![0u8; dw * dh * 4];
    for (y, weights) in yw.iter().enumerate() {
        for x in 0..dw {
            let mut out = [0f32; 4];
            for &(sy, weight) in weights {
                let at = (sy * dw + x) * 4;
                for c in 0..4 {
                    out[c] += middle[at + c] * weight;
                }
            }
            let alpha = out[3].clamp(0.0, 255.0);
            let at = (y * dw + x) * 4;
            if alpha > 0.001 {
                for c in 0..3 {
                    result[at + c] = (out[c] * 255.0 / alpha).round().clamp(0.0, 255.0) as u8;
                }
                result[at + 3] = alpha.round() as u8;
            }
        }
    }
    result
}

fn prepare_png(image: &SbixImage<'_>, resize_to: Option<u16>) -> Result<Vec<u8>> {
    if !image.flip && resize_to.is_none() {
        return Ok(filter_png(image.png));
    }
    let (width, height, rgba) = decode_rgba(image.png)?;
    let rgba = if image.flip {
        flip_rgba(&rgba, width, height)
    } else {
        rgba
    };
    let (width, height, rgba) = match resize_to {
        Some(ppem) => {
            let target = ppem as u32;
            if width == target && height == target {
                (width, height, rgba)
            } else {
                let resized = resize_rgba(&rgba, width, height, target, target);
                (target, target, resized)
            }
        }
        None => (width, height, rgba),
    };
    encode_png(width, height, &rgba)
}

fn filter_png(data: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(data.len());
    out.extend_from_slice(&PNG_SIGNATURE);
    let mut offset = 8usize;
    while offset + 12 <= data.len() {
        let Some(len) = data.get(offset..offset + 4) else { break };
        let len = u32::from_be_bytes([len[0], len[1], len[2], len[3]]) as usize;
        let Some(end) = offset.checked_add(12).and_then(|v| v.checked_add(len)) else {
            break;
        };
        if end > data.len() {
            break;
        }
        let kind = &data[offset + 4..offset + 8];
        if ALLOWED_PNG_CHUNKS.iter().any(|allowed| allowed.as_slice() == kind) {
            out.extend_from_slice(&data[offset..end]);
        }
        if kind == b"IEND" {
            break;
        }
        offset = end;
    }
    out
}

fn png_size(data: &[u8]) -> Option<(u32, u32)> {
    if data.len() < 8 + 4 + 4 + 13 || data.get(0..8)? != PNG_SIGNATURE {
        return None;
    }
    let length = u32::from_be_bytes([data[8], data[9], data[10], data[11]]);
    if data.get(12..16)? != b"IHDR" || length < 8 {
        return None;
    }
    Some((
        u32::from_be_bytes([data[16], data[17], data[18], data[19]]),
        u32::from_be_bytes([data[20], data[21], data[22], data[23]]),
    ))
}

struct GlyphLocation {
    gid: u16,
    offset: u32,
    length: u32,
}

struct StrikeInfo {
    ppem: u16,
    locations: Vec<GlyphLocation>,
    width_max: u16,
    first_gid: u16,
    last_gid: u16,
}

fn build_bitmaps(font: &Font) -> Result<(Vec<u8>, Vec<u8>)> {
    let sbix = font.table(b"sbix")?;
    let strikes = parse_sbix(sbix, font.num_glyphs)?;
    let mut selected: Vec<u16> = STRIKES
        .iter()
        .copied()
        .filter(|ppem| strikes.contains_key(ppem))
        .collect();
    if selected.is_empty() {
        selected = strikes
            .keys()
            .copied()
            .filter(|&ppem| ppem > 0 && ppem <= 160)
            .collect();
    }
    ensure!(!selected.is_empty(), "the font has no usable sbix strikes");
    let backfill = if let Some(strike) = strikes.get(&160) {
        Some(strike)
    } else {
        let highest = selected.iter().copied().max().unwrap_or(0);
        strikes
            .iter()
            .rev()
            .find(|(ppem, _)| **ppem > highest)
            .map(|(_, strike)| strike)
    };
    let metrics = FontMetrics::read(font)?;
    let mut cbdt = Vec::new();
    cbdt.extend_from_slice(&3u16.to_be_bytes());
    cbdt.extend_from_slice(&0u16.to_be_bytes());
    let mut infos = Vec::with_capacity(selected.len());
    for ppem in selected {
        let strike = &strikes[&ppem];
        let mut locations = Vec::new();
        let mut width_max = 0u16;
        for gid in 0..font.num_glyphs {
            let (image, resize_to) = if let Some(image) = sbix_glyph(strike, gid, 0, false)? {
                (image, None)
            } else if let Some(source) = backfill {
                // Apple leaves some glyphs out of the smaller strikes; fill
                // them from the 160 px strike, as the upstream Linux recipe
                // does.
                match sbix_glyph(source, gid, 0, false)? {
                    Some(image) => (image, Some(ppem)),
                    None => continue,
                }
            } else {
                continue;
            };
            if !image.png.starts_with(&PNG_SIGNATURE) {
                continue;
            }
            let png = prepare_png(&image, resize_to).with_context(|| format!("preparing glyph {gid} at {ppem} px"))?;
            let (width, height) =
                png_size(&png).with_context(|| format!("invalid PNG for glyph {gid} at {ppem} px"))?;
            ensure!(
                width > 0 && height > 0 && width <= 255 && height <= 255,
                "unsupported PNG size for glyph {gid}"
            );
            let width = width as u16;
            let height = height as u16;
            let bearing_y = py_round(height as f64 * 5.0 / 6.0).clamp(0, 127) as u8;
            let offset = u32::try_from(cbdt.len()).context("CBDT table too large")?;
            cbdt.push(height as u8);
            cbdt.push(width as u8);
            cbdt.push(0); // bearingX
            cbdt.push(bearing_y);
            cbdt.push(width as u8); // advance
            let len = u32::try_from(png.len()).context("PNG too large")?;
            cbdt.extend_from_slice(&len.to_be_bytes());
            cbdt.extend_from_slice(&png);
            let length = len.checked_add(9).context("glyph record too large")?;
            locations.push(GlyphLocation {
                gid: gid as u16,
                offset,
                length,
            });
            width_max = width_max.max(width);
        }
        ensure!(!locations.is_empty(), "sbix strike {ppem} has no PNG glyphs");
        let first_gid = locations.iter().map(|l| l.gid).min().context("empty strike")?;
        let last_gid = locations.iter().map(|l| l.gid).max().context("empty strike")?;
        infos.push(StrikeInfo {
            ppem,
            locations,
            width_max,
            first_gid,
            last_gid,
        });
    }
    let cblc = build_cblc(&infos, &metrics)?;
    Ok((cbdt, cblc))
}

fn sbit_line_metrics(ppem: u16, metrics: &FontMetrics, width_max: u16) -> [u8; 12] {
    let line_height = py_round((metrics.ascent + metrics.descent) as f64 * ppem as f64 / metrics.upem as f64);
    let ascender = py_round(metrics.ascent as f64 * ppem as f64 / metrics.upem as f64).clamp(-128, 127);
    let descender = (-(line_height - ascender)).clamp(-128, 127);
    let mut out = [0u8; 12];
    out[0] = ascender as i8 as u8;
    out[1] = descender as i8 as u8;
    out[2] = width_max.min(255) as u8;
    out
}

fn runs_from_locations(locations: &[GlyphLocation]) -> Vec<Vec<&GlyphLocation>> {
    let mut sorted: Vec<&GlyphLocation> = locations.iter().collect();
    sorted.sort_by_key(|loc| loc.gid);
    let mut runs: Vec<Vec<&GlyphLocation>> = Vec::new();
    for loc in sorted {
        match runs.last_mut() {
            Some(run) if run.len() < 256 && run.last().is_some_and(|last| last.gid + 1 == loc.gid) => run.push(loc),
            _ => runs.push(vec![loc]),
        }
    }
    runs
}

fn index_subtable_list(locations: &[GlyphLocation]) -> Result<Vec<u8>> {
    let runs = runs_from_locations(locations);
    let mut chunks = Vec::with_capacity(runs.len());
    for run in &runs {
        let base = run[0].offset;
        let last = run[run.len() - 1];
        let end = last.offset.checked_add(last.length).context("CBDT offset overflow")?;
        let mut chunk = Vec::with_capacity(8 + 4 * (run.len() + 1));
        chunk.extend_from_slice(&1u16.to_be_bytes());
        chunk.extend_from_slice(&17u16.to_be_bytes());
        chunk.extend_from_slice(&base.to_be_bytes());
        for loc in run {
            chunk.extend_from_slice(&(loc.offset - base).to_be_bytes());
        }
        chunk.extend_from_slice(&(end - base).to_be_bytes());
        chunks.push(chunk);
    }
    let array_size = runs.len() * 8;
    let mut out = Vec::new();
    let mut offset = u32::try_from(array_size).context("index subtable list too large")?;
    for (run, chunk) in runs.iter().zip(&chunks) {
        out.extend_from_slice(&run[0].gid.to_be_bytes());
        out.extend_from_slice(&run[run.len() - 1].gid.to_be_bytes());
        out.extend_from_slice(&offset.to_be_bytes());
        offset = offset
            .checked_add(chunk.len() as u32)
            .context("index subtable list too large")?;
    }
    for chunk in chunks {
        out.extend_from_slice(&chunk);
    }
    Ok(out)
}

fn build_cblc(strikes: &[StrikeInfo], metrics: &FontMetrics) -> Result<Vec<u8>> {
    ensure!(!strikes.is_empty(), "no bitmap strikes for CBLC");
    let lists: Vec<Vec<u8>> = strikes
        .iter()
        .map(|strike| index_subtable_list(&strike.locations))
        .collect::<Result<_>>()?;
    let mut out = Vec::new();
    out.extend_from_slice(&3u16.to_be_bytes());
    out.extend_from_slice(&0u16.to_be_bytes());
    out.extend_from_slice(&(strikes.len() as u32).to_be_bytes());
    let mut list_offset = 8 + 48 * strikes.len();
    for (strike, list) in strikes.iter().zip(&lists) {
        let runs = runs_from_locations(&strike.locations);
        out.extend_from_slice(&u32::try_from(list_offset).context("CBLC too large")?.to_be_bytes());
        out.extend_from_slice(&u32::try_from(list.len()).context("CBLC too large")?.to_be_bytes());
        out.extend_from_slice(&u32::try_from(runs.len()).context("CBLC too large")?.to_be_bytes());
        out.extend_from_slice(&0u32.to_be_bytes()); // colorRef
        let line = sbit_line_metrics(strike.ppem, metrics, strike.width_max);
        out.extend_from_slice(&line);
        out.extend_from_slice(&line);
        out.extend_from_slice(&strike.first_gid.to_be_bytes());
        out.extend_from_slice(&strike.last_gid.to_be_bytes());
        out.push(strike.ppem as u8);
        out.push(strike.ppem as u8);
        out.push(32);
        out.push(1);
        list_offset = list_offset.checked_add(list.len()).context("CBLC too large")?;
    }
    for list in lists {
        out.extend_from_slice(&list);
    }
    Ok(out)
}

fn checksum(data: &[u8]) -> u32 {
    let (chunks, rest) = data.as_chunks::<4>();
    let mut sum = 0u32;
    for chunk in chunks {
        sum = sum.wrapping_add(u32::from_be_bytes(*chunk));
    }
    if !rest.is_empty() {
        let mut tail = [0u8; 4];
        tail[..rest.len()].copy_from_slice(rest);
        sum = sum.wrapping_add(u32::from_be_bytes(tail));
    }
    sum
}

fn build_sfnt(version: [u8; 4], tables: &BTreeMap<[u8; 4], Vec<u8>>) -> Result<Vec<u8>> {
    let count = tables.len();
    ensure!(count > 0 && count <= 0xFFF, "unsupported table count {count}");
    let mut power = 1usize;
    while power * 2 <= count {
        power *= 2;
    }
    let entry_selector = power.trailing_zeros() as u16;
    let search_range = u16::try_from(power * 16).context("too many tables")?;
    let range_shift = u16::try_from(count * 16 - power * 16).context("too many tables")?;
    let header_len = 12 + count * 16;
    let mut header = Vec::with_capacity(header_len);
    header.extend_from_slice(&version);
    header.extend_from_slice(&(count as u16).to_be_bytes());
    header.extend_from_slice(&search_range.to_be_bytes());
    header.extend_from_slice(&entry_selector.to_be_bytes());
    header.extend_from_slice(&range_shift.to_be_bytes());
    let mut offset = header_len;
    let mut records = Vec::with_capacity(count * 16);
    let mut layout = Vec::with_capacity(count);
    let mut head_offset = None;
    for (tag, data) in tables {
        while !offset.is_multiple_of(4) {
            offset += 1;
        }
        let table_offset = u32::try_from(offset).context("font too large")?;
        let sum = checksum(data);
        records.extend_from_slice(tag);
        records.extend_from_slice(&sum.to_be_bytes());
        records.extend_from_slice(&table_offset.to_be_bytes());
        records.extend_from_slice(&u32::try_from(data.len()).context("table too large")?.to_be_bytes());
        if tag == b"head" {
            head_offset = Some(table_offset as usize);
        }
        layout.push((table_offset as usize, data));
        offset = offset.checked_add(data.len()).context("font too large")?;
    }
    let mut out = Vec::with_capacity(offset + 3);
    out.extend_from_slice(&header);
    out.extend_from_slice(&records);
    for (table_offset, data) in layout {
        out.resize(table_offset, 0);
        out.extend_from_slice(data);
    }
    while out.len() % 4 != 0 {
        out.push(0);
    }
    let head_offset = head_offset.context("the font has no head table")?;
    ensure!(head_offset + 12 <= out.len(), "the head table is too short");
    out[head_offset + 8..head_offset + 12].fill(0);
    let adjustment = 0xB1B0_AFBAu32.wrapping_sub(checksum(&out));
    out[head_offset + 8..head_offset + 12].copy_from_slice(&adjustment.to_be_bytes());
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn rgba_png(width: u32, height: u32, gradient: bool) -> Vec<u8> {
        let mut pixels = Vec::with_capacity((width * height * 4) as usize);
        for y in 0..height {
            for x in 0..width {
                if gradient {
                    let red = (x * 255 / (width - 1).max(1)) as u8;
                    let green = (y * 255 / (height - 1).max(1)) as u8;
                    pixels.extend_from_slice(&[red, green, 0, 255]);
                } else {
                    pixels.extend_from_slice(&[10, 20, 30, 255]);
                }
            }
        }
        encode_png(width, height, &pixels).unwrap()
    }

    enum TestGlyph {
        Empty,
        Png(Vec<u8>),
        Ref(&'static [u8; 4], u16),
    }

    fn make_sbix(num_glyphs: usize, strikes: &[(u16, Vec<TestGlyph>)]) -> Vec<u8> {
        let mut built = Vec::new();
        for (ppem, glyphs) in strikes {
            assert_eq!(glyphs.len(), num_glyphs);
            let start = 4 + 4 * (num_glyphs + 1);
            let mut offsets = Vec::with_capacity(num_glyphs + 1);
            let mut body = Vec::new();
            for glyph in glyphs {
                offsets.push((start + body.len()) as u32);
                match glyph {
                    TestGlyph::Empty => {}
                    TestGlyph::Png(png) => {
                        body.extend_from_slice(&0i16.to_be_bytes());
                        body.extend_from_slice(&0i16.to_be_bytes());
                        body.extend_from_slice(b"png ");
                        body.extend_from_slice(png);
                    }
                    TestGlyph::Ref(kind, target) => {
                        body.extend_from_slice(&0i16.to_be_bytes());
                        body.extend_from_slice(&0i16.to_be_bytes());
                        body.extend_from_slice(*kind);
                        body.extend_from_slice(&target.to_be_bytes());
                    }
                }
            }
            offsets.push((start + body.len()) as u32);
            let mut strike = Vec::new();
            strike.extend_from_slice(&ppem.to_be_bytes());
            strike.extend_from_slice(&72u16.to_be_bytes());
            for offset in offsets {
                strike.extend_from_slice(&offset.to_be_bytes());
            }
            strike.extend_from_slice(&body);
            built.push((*ppem, strike));
        }
        let mut out = Vec::new();
        out.extend_from_slice(&1u16.to_be_bytes());
        out.extend_from_slice(&1u16.to_be_bytes());
        out.extend_from_slice(&(built.len() as u32).to_be_bytes());
        let mut offset = 8 + built.len() * 4;
        for (_, strike) in &built {
            out.extend_from_slice(&(offset as u32).to_be_bytes());
            offset += strike.len();
        }
        for (_, strike) in &built {
            out.extend_from_slice(strike);
        }
        out
    }

    fn make_cmap(records: &[(u16, u16, Vec<u8>)]) -> Vec<u8> {
        let header_len = 4 + records.len() * 8;
        let mut out = vec![0u8; header_len];
        set_u16(&mut out, 0, 0).unwrap();
        set_u16(&mut out, 2, records.len() as u16).unwrap();
        for (i, (platform, encoding, bytes)) in records.iter().enumerate() {
            while !out.len().is_multiple_of(4) {
                out.push(0);
            }
            let offset = out.len() as u32;
            set_u16(&mut out, 4 + i * 8, *platform).unwrap();
            set_u16(&mut out, 4 + i * 8 + 2, *encoding).unwrap();
            set_u32(&mut out, 4 + i * 8 + 4, offset).unwrap();
            out.extend_from_slice(bytes);
        }
        out
    }

    fn make_gpos() -> Vec<u8> {
        let mut gpos = vec![0u8; 10];
        gpos[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        set_u16(&mut gpos, 8, 10).unwrap();
        // LookupList at 10: one lookup at offset 4.
        gpos.extend_from_slice(&1u16.to_be_bytes());
        gpos.extend_from_slice(&4u16.to_be_bytes());
        // Lookup at 14: type 4, flag 0, one subtable at offset 8.
        gpos.extend_from_slice(&4u16.to_be_bytes());
        gpos.extend_from_slice(&0u16.to_be_bytes());
        gpos.extend_from_slice(&1u16.to_be_bytes());
        gpos.extend_from_slice(&8u16.to_be_bytes());
        // MarkBasePos format 1 at 22.
        let mut subtable = Vec::new();
        subtable.extend_from_slice(&1u16.to_be_bytes()); // format
        subtable.extend_from_slice(&0u16.to_be_bytes()); // mark coverage
        subtable.extend_from_slice(&0u16.to_be_bytes()); // base coverage
        subtable.extend_from_slice(&1u16.to_be_bytes()); // class count
        subtable.extend_from_slice(&12u16.to_be_bytes()); // MarkArray offset
        subtable.extend_from_slice(&24u16.to_be_bytes()); // BaseArray offset
        // MarkArray: one mark whose anchor is at offset 6.
        subtable.extend_from_slice(&1u16.to_be_bytes());
        subtable.extend_from_slice(&0u16.to_be_bytes());
        subtable.extend_from_slice(&6u16.to_be_bytes());
        subtable.extend_from_slice(&1u16.to_be_bytes());
        subtable.extend_from_slice(&100i16.to_be_bytes());
        subtable.extend_from_slice(&(-50i16).to_be_bytes());
        // BaseArray: one base whose anchor is at offset 4.
        subtable.extend_from_slice(&1u16.to_be_bytes());
        subtable.extend_from_slice(&4u16.to_be_bytes());
        subtable.extend_from_slice(&1u16.to_be_bytes());
        subtable.extend_from_slice(&200i16.to_be_bytes());
        subtable.extend_from_slice(&300i16.to_be_bytes());
        gpos.extend_from_slice(&subtable);
        gpos
    }

    fn test_tables() -> BTreeMap<[u8; 4], Vec<u8>> {
        let mut tables = BTreeMap::new();
        let mut head = vec![0u8; 54];
        set_u16(&mut head, 18, 800).unwrap();
        set_i16(&mut head, 36, -10).unwrap();
        set_i16(&mut head, 38, -20).unwrap();
        set_i16(&mut head, 40, 900).unwrap();
        set_i16(&mut head, 42, 800).unwrap();
        set_u16(&mut head, 44, 2).unwrap();
        tables.insert(*b"head", head);

        let mut hhea = vec![0u8; 36];
        set_i16(&mut hhea, 4, 800).unwrap();
        set_i16(&mut hhea, 6, -200).unwrap();
        set_u16(&mut hhea, 10, 800).unwrap();
        set_i16(&mut hhea, 14, -100).unwrap();
        set_i16(&mut hhea, 16, 900).unwrap();
        set_i16(&mut hhea, 22, -10).unwrap();
        set_u16(&mut hhea, 34, 2).unwrap();
        tables.insert(*b"hhea", hhea);

        let mut maxp = vec![0u8; 32];
        maxp[0..4].copy_from_slice(&0x0001_0000u32.to_be_bytes());
        set_u16(&mut maxp, 4, 4).unwrap();
        tables.insert(*b"maxp", maxp);

        let mut hmtx = Vec::new();
        for (advance, lsb) in [(800u16, 0i16), (800, 100)] {
            hmtx.extend_from_slice(&advance.to_be_bytes());
            hmtx.extend_from_slice(&lsb.to_be_bytes());
        }
        hmtx.extend_from_slice(&50i16.to_be_bytes());
        hmtx.extend_from_slice(&60i16.to_be_bytes());
        tables.insert(*b"hmtx", hmtx);

        let mut os2 = vec![0u8; 96];
        set_u16(&mut os2, 0, 3).unwrap();
        set_i16(&mut os2, 2, 800).unwrap();
        set_i16(&mut os2, 10, 100).unwrap();
        set_i16(&mut os2, 26, 20).unwrap();
        set_i16(&mut os2, 68, 800).unwrap();
        set_i16(&mut os2, 70, -200).unwrap();
        set_u16(&mut os2, 74, 800).unwrap();
        set_u16(&mut os2, 76, 200).unwrap();
        set_i16(&mut os2, 86, 500).unwrap();
        set_i16(&mut os2, 88, 800).unwrap();
        tables.insert(*b"OS/2", os2);

        let mut post = vec![0u8; 32];
        post[0..4].copy_from_slice(&0x0003_0000u32.to_be_bytes());
        set_i16(&mut post, 8, -20).unwrap();
        set_i16(&mut post, 10, 10).unwrap();
        tables.insert(*b"post", post);

        let map: BTreeMap<u32, u16> = [(0x41, 2), (0x2600, 1), (0x1F600, 3)].into_iter().collect();
        let bmp: BTreeMap<u32, u16> = map
            .iter()
            .filter(|(code, _)| **code <= 0xFFFF)
            .map(|(c, g)| (*c, *g))
            .collect();
        let cmap = make_cmap(&[(3, 1, build_format4(&bmp).unwrap()), (0, 4, build_format12(&map))]);
        tables.insert(*b"cmap", cmap);
        tables.insert(*b"name", b"test".to_vec());
        tables.insert(*b"morx", b"untouched".to_vec());
        tables.insert(*b"GPOS", make_gpos());
        let glyph20 = rgba_png(20, 20, true);
        let glyph96 = rgba_png(96, 96, true);
        let glyph160 = rgba_png(160, 160, false);
        tables.insert(
            *b"sbix",
            make_sbix(
                4,
                &[
                    (
                        20,
                        vec![
                            TestGlyph::Empty,
                            TestGlyph::Png(glyph20),
                            TestGlyph::Ref(b"flip", 1),
                            TestGlyph::Empty,
                        ],
                    ),
                    (
                        96,
                        vec![
                            TestGlyph::Empty,
                            TestGlyph::Png(glyph96),
                            TestGlyph::Ref(b"flip", 1),
                            TestGlyph::Empty,
                        ],
                    ),
                    (
                        160,
                        vec![
                            TestGlyph::Empty,
                            TestGlyph::Png(glyph160.clone()),
                            TestGlyph::Png(glyph160.clone()),
                            TestGlyph::Png(glyph160),
                        ],
                    ),
                ],
            ),
        );
        for tag in [
            *b"glyf", *b"loca", *b"cvt ", *b"fpgm", *b"prep", *b"CFF ", *b"CFF2", *b"VORG",
        ] {
            tables.insert(tag, vec![1, 2, 3]);
        }
        tables
    }

    fn make_ttc(tables: &BTreeMap<[u8; 4], Vec<u8>>) -> Vec<u8> {
        let mut out = Vec::new();
        out.extend_from_slice(b"ttcf");
        out.extend_from_slice(&0x0001_0000u32.to_be_bytes());
        out.extend_from_slice(&1u32.to_be_bytes());
        out.extend_from_slice(&16u32.to_be_bytes());
        out.extend_from_slice(&0x0001_0000u32.to_be_bytes());
        out.extend_from_slice(&(tables.len() as u16).to_be_bytes());
        out.extend_from_slice(&[0u8; 6]);
        let header_len = 16 + 12 + 16 * tables.len();
        let mut offset = header_len;
        let mut records = Vec::new();
        let mut data = Vec::new();
        for (tag, bytes) in tables {
            while !(header_len + data.len()).is_multiple_of(4) {
                data.push(0);
            }
            offset = header_len + data.len();
            records.extend_from_slice(tag);
            records.extend_from_slice(&0u32.to_be_bytes());
            records.extend_from_slice(&(offset as u32).to_be_bytes());
            records.extend_from_slice(&(bytes.len() as u32).to_be_bytes());
            data.extend_from_slice(bytes);
        }
        let _ = offset;
        out.extend_from_slice(&records);
        out.extend_from_slice(&data);
        out
    }

    fn output_tables(data: &[u8]) -> BTreeMap<[u8; 4], Vec<u8>> {
        let count = u16_at(data, 4).unwrap() as usize;
        let mut tables = BTreeMap::new();
        for i in 0..count {
            let record = 12 + i * 16;
            let tag: [u8; 4] = data[record..record + 4].try_into().unwrap();
            let offset = u32_at(data, record + 8).unwrap() as usize;
            let length = u32_at(data, record + 12).unwrap() as usize;
            tables.insert(tag, data[offset..offset + length].to_vec());
        }
        tables
    }

    #[test]
    fn converts_apple_style_sbix_ttc() {
        let source = make_ttc(&test_tables());
        let font = Font::parse(&source).unwrap();
        let out = convert(&font).unwrap();
        assert_eq!(checksum(&out), 0xB1B0_AFBA);
        let tables = output_tables(&out);
        for tag in [
            *b"sbix", *b"glyf", *b"loca", *b"cvt ", *b"fpgm", *b"prep", *b"CFF ", *b"CFF2", *b"VORG",
        ] {
            assert!(!tables.contains_key(&tag), "kept {}", tag_name(&tag));
        }
        assert_eq!(tables[b"morx"], b"untouched");

        let head = &tables[b"head"];
        assert_eq!(u16_at(head, 18).unwrap(), 2048);
        assert_eq!(u16_at(head, 44).unwrap(), 0);
        assert_eq!(i16_at(head, 36).unwrap(), -26);
        assert_eq!(i16_at(head, 38).unwrap(), -51);
        assert_eq!(i16_at(head, 40).unwrap(), 2304);
        assert_eq!(i16_at(head, 42).unwrap(), 2048);

        let hhea = &tables[b"hhea"];
        assert_eq!(i16_at(hhea, 4).unwrap(), 2048);
        assert_eq!(i16_at(hhea, 6).unwrap(), -512);
        assert_eq!(u16_at(hhea, 10).unwrap(), 2048);
        assert_eq!(i16_at(hhea, 16).unwrap(), 2304);
        assert_eq!(i16_at(hhea, 22).unwrap(), -26);

        let hmtx = &tables[b"hmtx"];
        assert_eq!(u16_at(hmtx, 0).unwrap(), 2048);
        assert_eq!(i16_at(hmtx, 2).unwrap(), 0);
        assert_eq!(u16_at(hmtx, 4).unwrap(), 2048);
        assert_eq!(i16_at(hmtx, 6).unwrap(), 256);
        assert_eq!(i16_at(hmtx, 8).unwrap(), 128);
        assert_eq!(i16_at(hmtx, 10).unwrap(), 154);

        let os2 = &tables[b"OS/2"];
        assert_eq!(i16_at(os2, 2).unwrap(), 2048);
        assert_eq!(i16_at(os2, 10).unwrap(), 256);
        assert_eq!(i16_at(os2, 26).unwrap(), 51);
        assert_eq!(i16_at(os2, 68).unwrap(), 2048);
        assert_eq!(i16_at(os2, 70).unwrap(), -512);
        assert_eq!(u16_at(os2, 74).unwrap(), 2048);
        assert_eq!(u16_at(os2, 76).unwrap(), 512);
        assert_eq!(i16_at(os2, 86).unwrap(), 1280);
        assert_eq!(i16_at(os2, 88).unwrap(), 2048);

        let post = &tables[b"post"];
        assert_eq!(i16_at(post, 8).unwrap(), -51);
        assert_eq!(i16_at(post, 10).unwrap(), 26);

        let gpos = &tables[b"GPOS"];
        let lookup_list = u16_at(gpos, 8).unwrap() as usize;
        let lookup = lookup_list + u16_at(gpos, lookup_list + 2).unwrap() as usize;
        let subtable = lookup + u16_at(gpos, lookup + 6).unwrap() as usize;
        let mark_array = subtable + u16_at(gpos, subtable + 8).unwrap() as usize;
        let base_array = subtable + u16_at(gpos, subtable + 10).unwrap() as usize;
        let mark_anchor = mark_array + u16_at(gpos, mark_array + 4).unwrap() as usize;
        let base_anchor = base_array + u16_at(gpos, base_array + 2).unwrap() as usize;
        assert_eq!(
            (
                i16_at(gpos, mark_anchor + 2).unwrap(),
                i16_at(gpos, mark_anchor + 4).unwrap()
            ),
            (256, -128)
        );
        assert_eq!(
            (
                i16_at(gpos, base_anchor + 2).unwrap(),
                i16_at(gpos, base_anchor + 4).unwrap()
            ),
            (512, 768)
        );

        let cmap = &tables[b"cmap"];
        let count = u16_at(cmap, 2).unwrap() as usize;
        let mut ucs4 = None;
        let mut encodings = Vec::new();
        for i in 0..count {
            let platform = u16_at(cmap, 4 + i * 8).unwrap();
            let encoding = u16_at(cmap, 4 + i * 8 + 2).unwrap();
            let offset = u32_at(cmap, 4 + i * 8 + 4).unwrap() as usize;
            encodings.push((platform, encoding));
            if platform == 3 && encoding == 10 {
                ucs4 = Some(offset);
            }
        }
        assert!(encodings.is_sorted(), "unsorted cmap records {encodings:?}");
        let ucs4 = ucs4.expect("missing platform 3/10 cmap");
        assert_eq!(u16_at(cmap, ucs4).unwrap(), 12);
        let map = parse_format12(&cmap[ucs4..]).unwrap();
        assert_eq!(map, BTreeMap::from([(0x41, 2), (0x2600, 1), (0x1F600, 3)]));

        let cblc = &tables[b"CBLC"];
        assert_eq!(u16_at(cblc, 0).unwrap(), 3);
        assert_eq!(u16_at(cblc, 2).unwrap(), 0);
        assert_eq!(u32_at(cblc, 4).unwrap(), 2);
        assert_eq!(u32_at(cblc, 8).unwrap(), 8 + 96);
        assert_eq!(u32_at(cblc, 16).unwrap(), 1);
        assert_eq!(u16_at(cblc, 8 + 40).unwrap(), 1);
        assert_eq!(u16_at(cblc, 8 + 42).unwrap(), 3);
        assert_eq!(cblc[8 + 44], 20);
        assert_eq!(cblc[8 + 45], 20);
        assert_eq!(cblc[8 + 46], 32);
        assert_eq!(cblc[8 + 47], 1);
        // The second strike's BitmapSize record starts at 8 + 48.
        assert_eq!(cblc[8 + 48 + 44], 96);

        let cbdt = &tables[b"CBDT"];
        assert_eq!(u16_at(cbdt, 0).unwrap(), 3);
        assert_eq!(u16_at(cbdt, 2).unwrap(), 0);
        let mut records = Vec::new();
        let mut pos = 4usize;
        while pos < cbdt.len() {
            let metrics = cbdt[pos..pos + 5].to_vec();
            let len = u32_at(cbdt, pos + 5).unwrap() as usize;
            let png = cbdt[pos + 9..pos + 9 + len].to_vec();
            records.push((metrics, png));
            pos += 9 + len;
        }
        assert_eq!(records.len(), 6);
        for (index, (metrics, _)) in records.iter().enumerate() {
            let ppem = if index < 3 { 20u8 } else { 96u8 };
            assert_eq!(metrics, &[ppem, ppem, 0, py_round(ppem as f64 * 5.0 / 6.0) as u8, ppem]);
        }
        let decode = |index: usize| decode_rgba(&records[index].1).unwrap();
        let (w, h, source20) = decode(0);
        assert_eq!((w, h), (20, 20));
        let (w, h, flipped20) = decode(1);
        assert_eq!((w, h), (20, 20));
        assert_eq!(flipped20, flip_rgba(&source20, 20, 20));
        let (w, h, backfilled20) = decode(2);
        assert_eq!((w, h), (20, 20));
        for pixel in backfilled20.as_chunks::<4>().0 {
            assert!((pixel[0] as i32 - 10).abs() <= 1);
            assert!((pixel[1] as i32 - 20).abs() <= 1);
            assert!((pixel[2] as i32 - 30).abs() <= 1);
            assert_eq!(pixel[3], 255);
        }
        let (w, h, source96) = decode(3);
        assert_eq!((w, h), (96, 96));
        let (w, h, flipped96) = decode(4);
        assert_eq!((w, h), (96, 96));
        assert_eq!(flipped96, flip_rgba(&source96, 96, 96));
        let (w, h, backfilled96) = decode(5);
        assert_eq!((w, h), (96, 96));
        for pixel in backfilled96.as_chunks::<4>().0 {
            assert!((pixel[0] as i32 - 10).abs() <= 1);
            assert!((pixel[1] as i32 - 20).abs() <= 1);
            assert!((pixel[2] as i32 - 30).abs() <= 1);
            assert_eq!(pixel[3], 255);
        }
    }

    #[test]
    fn filters_disallowed_png_chunks() {
        fn chunk(kind: &[u8; 4], data: &[u8]) -> Vec<u8> {
            let mut out = Vec::new();
            out.extend_from_slice(&(data.len() as u32).to_be_bytes());
            out.extend_from_slice(kind);
            out.extend_from_slice(data);
            out.extend_from_slice(&0u32.to_be_bytes());
            out
        }
        let mut data = PNG_SIGNATURE.to_vec();
        data.extend_from_slice(&chunk(b"IHDR", &[0; 13]));
        data.extend_from_slice(&chunk(b"tEXt", b"Comment\0ignored"));
        data.extend_from_slice(&chunk(b"IDAT", b"x"));
        data.extend_from_slice(&chunk(b"IEND", b""));
        let filtered = filter_png(&data);
        assert_eq!(
            filtered,
            [
                PNG_SIGNATURE.as_slice(),
                &chunk(b"IHDR", &[0; 13]),
                &chunk(b"IDAT", b"x"),
                &chunk(b"IEND", b"")
            ]
            .concat()
        );
    }

    #[test]
    fn builds_ucs4_from_a_bmp_only_cmap() {
        let mut tables = test_tables();
        let bmp = BTreeMap::from([(0x41u32, 2u16), (0x2600, 1)]);
        tables.insert(*b"cmap", make_cmap(&[(3, 1, build_format4(&bmp).unwrap())]));
        let source = make_ttc(&tables);
        let font = Font::parse(&source).unwrap();
        let out = convert(&font).unwrap();
        let tables = output_tables(&out);
        let cmap = &tables[b"cmap"];
        let count = u16_at(cmap, 2).unwrap() as usize;
        let mut found = false;
        for i in 0..count {
            if u16_at(cmap, 4 + i * 8).unwrap() == 3 && u16_at(cmap, 4 + i * 8 + 2).unwrap() == 10 {
                let offset = u32_at(cmap, 4 + i * 8 + 4).unwrap() as usize;
                let map = parse_format12(&cmap[offset..]).unwrap();
                assert_eq!(map, BTreeMap::from([(0x41, 2), (0x2600, 1)]));
                found = true;
            }
        }
        assert!(found);
    }
}
