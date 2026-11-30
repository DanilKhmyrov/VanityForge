//! TON на видеокарте (ядро — ton.metal): красивый адрес кошелька v4r2 для
//! существующего ключа — перебор 32-битного номера подкошелька. Те же флаги и
//! тот же вывод, что у `ethvanity --ton-subwallet`, только в десятки раз быстрее:
//!
//!   metalvanity-evm --ton-subwallet <ключ ed25519, hex> --pattern abc [--mode prefix|suffix|contains]
//!                   [--case] [--bounceable] [--gpu-load ..] [--max-speed ..]
//!
//! {"type":"found","address":"UQ…","wallet_id":123}, {"type":"stats","checked":N},
//! в конце — {"type":"done"}: пространство номеров конечное (2^32).

use crate::{fail, Throttle};
use metal::{CompileOptions, Device, MTLResourceOptions, MTLSize};
use sha2::{Digest, Sha256};
use std::ffi::c_void;
use std::io::Write;
use std::thread;
use std::time::Instant;

const KERNEL: &str = include_str!("ton.metal");
const CODE_HASH: [u8; 32] = [
    0xfe, 0xb5, 0xff, 0x68, 0x20, 0xe2, 0xff, 0x0d, 0x94, 0x83, 0xe7, 0xe0, 0xd6, 0x2c, 0x81, 0x7d, 0x84, 0x67, 0x89, 0xfb,
    0x4a, 0xe5, 0x80, 0xc8, 0x78, 0x86, 0x6d, 0x95, 0x9d, 0xab, 0xd5, 0xc0,
];
const CODE_DEPTH: u16 = 7;
const B64: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
const SPACE: u64 = 1 << 32;
const BODY: usize = 46;

#[derive(Clone, Copy, PartialEq)]
enum Mode {
    Prefix,
    Suffix,
    Contains,
}

struct Search {
    pubkey: [u8; 32],
    pattern: Vec<u8>,
    mode: Mode,
    case_sensitive: bool,
    bounceable: bool,
}

impl Search {
    fn data(&self, wallet_id: u32) -> [u8; 43] {
        let mut data = [0u8; 43];
        data[1] = 0x51;
        data[6..10].copy_from_slice(&wallet_id.to_be_bytes());
        data[10..42].copy_from_slice(&self.pubkey);
        data[42] = 0x40;
        data
    }

    fn state(data_hash: &[u8]) -> [u8; 71] {
        let mut state = [0u8; 71];
        state[..3].copy_from_slice(&[0x02, 0x01, 0x34]);
        state[3..5].copy_from_slice(&CODE_DEPTH.to_be_bytes());
        state[7..39].copy_from_slice(&CODE_HASH);
        state[39..71].copy_from_slice(data_hash);
        state
    }

    fn address(&self, wallet_id: u32) -> String {
        let state_hash = Sha256::digest(Self::state(&Sha256::digest(self.data(wallet_id))));
        let mut raw = vec![if self.bounceable { 0x11 } else { 0x51 }, 0x00];
        raw.extend_from_slice(&state_hash);
        let crc = crc16(&raw);
        raw.extend_from_slice(&crc.to_be_bytes());
        raw.chunks(3)
            .flat_map(|c| {
                let n = (c[0] as u32) << 16 | (c[1] as u32) << 8 | c[2] as u32;
                [18, 12, 6, 0].map(|s| B64[(n >> s) as usize & 63] as char)
            })
            .collect()
    }

    fn matches(&self, address: &str) -> bool {
        let body = &address.as_bytes()[2..];
        let body = if self.case_sensitive { body.to_vec() } else { body.to_ascii_lowercase() };
        let p = &self.pattern;
        match self.mode {
            Mode::Prefix => body.starts_with(p),
            Mode::Suffix => body.ends_with(p),
            Mode::Contains => body.windows(p.len()).any(|w| w == p.as_slice()),
        }
    }

    /// cfg ядра (раскладка — в начале ton.metal).
    fn cfg(&self, threads: u32, per: u32, capacity: u32) -> Vec<u32> {
        let mode = match self.mode {
            Mode::Prefix => 0,
            Mode::Suffix => 1,
            Mode::Contains => 2,
        };
        let mut cfg = vec![threads, per, capacity, mode, self.pattern.len() as u32, self.case_sensitive as u32,
                           if self.bounceable { 0x11 } else { 0x51 }];
        // Блок данных с wallet_id = 0 и дополнением SHA-256.
        let mut block = [0u8; 64];
        block[..43].copy_from_slice(&self.data(0));
        block[43] = 0x80;
        block[56..].copy_from_slice(&(43u64 * 8).to_be_bytes());
        cfg.extend(block.chunks(4).map(|c| u32::from_be_bytes(c.try_into().unwrap())));
        // Первый блок StateInit с нулевым хешем данных.
        let state = Self::state(&[0u8; 32]);
        cfg.extend(state[..64].chunks(4).map(|c| u32::from_be_bytes(c.try_into().unwrap())));
        let mut pattern = [0u32; 12];
        for (j, &b) in self.pattern.iter().enumerate() {
            pattern[j / 4] |= (b as u32) << (8 * (j % 4));
        }
        cfg.extend(pattern);
        cfg
    }
}

fn crc16(data: &[u8]) -> u16 {
    let mut crc: u16 = 0;
    for &byte in data {
        crc ^= (byte as u16) << 8;
        for _ in 0..8 {
            crc = if crc & 0x8000 != 0 { (crc << 1) ^ 0x1021 } else { crc << 1 };
        }
    }
    crc
}

struct Gpu {
    queue: metal::CommandQueue,
    pipeline: metal::ComputePipelineState,
    cfg: metal::Buffer,
    slots: Vec<(metal::Buffer, metal::Buffer)>, // (hits, out)
    threads: u32,
    per: u32,
    capacity: u32,
}

impl Gpu {
    fn new(search: &Search, threads: u32, per: u32, capacity: u32) -> Gpu {
        let device = Device::system_default().unwrap_or_else(|| fail("no Metal device"));
        let library = device
            .new_library_with_source(KERNEL, &CompileOptions::new())
            .unwrap_or_else(|e| fail(&format!("ton kernel compile failed: {e}")));
        let function = library.get_function("ton_step", None).unwrap_or_else(|e| fail(&e));
        let pipeline = device.new_compute_pipeline_state_with_function(&function).unwrap_or_else(|e| fail(&e));
        let shared = MTLResourceOptions::StorageModeShared;
        let cfg = search.cfg(threads, per, capacity);
        Gpu {
            queue: device.new_command_queue(),
            cfg: device.new_buffer_with_data(cfg.as_ptr() as *const c_void, (cfg.len() * 4) as u64, shared),
            slots: (0..2).map(|_| (device.new_buffer(4, shared), device.new_buffer(capacity as u64 * 4, shared))).collect(),
            pipeline,
            threads,
            per,
            capacity,
        }
    }

    fn per_run(&self) -> u64 {
        self.threads as u64 * self.per as u64
    }

    fn submit(&self, slot: usize, first: u64) -> metal::CommandBuffer {
        let (hits, out) = &self.slots[slot];
        unsafe { *(hits.contents() as *mut u32) = 0 };
        let params = [first as u32, (first >> 32) as u32];
        let command = self.queue.new_command_buffer().to_owned();
        let encoder = command.new_compute_command_encoder();
        encoder.set_compute_pipeline_state(&self.pipeline);
        encoder.set_buffer(0, Some(&self.cfg), 0);
        encoder.set_bytes(1, 8, params.as_ptr() as *const c_void);
        encoder.set_buffer(2, Some(hits), 0);
        encoder.set_buffer(3, Some(out), 0);
        let width = self.pipeline.max_total_threads_per_threadgroup().min(256);
        encoder.dispatch_threads(MTLSize::new(self.threads as u64, 1, 1), MTLSize::new(width, 1, 1));
        encoder.end_encoding();
        command.commit();
        command
    }

    /// Номера совпавших подкошельков; второе — сколько совпадений не влезло.
    fn collect(&self, slot: usize, command: &metal::CommandBuffer) -> (Vec<u32>, u32) {
        command.wait_until_completed();
        let (hits, out) = &self.slots[slot];
        let total = unsafe { *(hits.contents() as *const u32) };
        let count = total.min(self.capacity) as usize;
        let ids = unsafe { std::slice::from_raw_parts(out.contents() as *const u32, count) }.to_vec();
        (ids, total - count as u32)
    }
}

fn parse(args: &[String]) -> Search {
    let value = |flag: &str| args.iter().position(|a| a == flag).and_then(|i| args.get(i + 1)).cloned();
    let raw = value("--ton-subwallet").unwrap_or_default();
    let hex = raw.trim().trim_start_matches("0x");
    if hex.len() != 64 {
        fail("--ton-subwallet must be a 32-byte ed25519 public key in hex");
    }
    let mut pubkey = [0u8; 32];
    for i in 0..32 {
        pubkey[i] = u8::from_str_radix(&hex[i * 2..i * 2 + 2], 16).unwrap_or_else(|_| fail("public key is not hex"));
    }
    let case_sensitive = args.iter().any(|a| a == "--case");
    let pattern = value("--pattern").unwrap_or_default();
    if pattern.is_empty() || pattern.len() > BODY || !pattern.bytes().all(|b| B64.contains(&b)) {
        fail("--pattern must be 1..46 base64url characters: A-Z a-z 0-9 - _");
    }
    let pattern = if case_sensitive { pattern.into_bytes() } else { pattern.to_ascii_lowercase().into_bytes() };
    let mode = match value("--mode").as_deref() {
        Some("suffix") => Mode::Suffix,
        Some("contains") => Mode::Contains,
        _ => Mode::Prefix,
    };
    Search { pubkey, pattern, mode, case_sensitive, bounceable: args.iter().any(|a| a == "--bounceable") }
}

pub fn main(args: &[String]) -> ! {
    let search = parse(args);
    let value_of = |flag: &str| args.iter().position(|a| a == flag).and_then(|i| args.get(i + 1)).cloned();
    let throttle = Throttle {
        load: value_of("--gpu-load").and_then(|v| v.parse::<f64>().ok()).unwrap_or(100.0).clamp(1.0, 100.0) / 100.0,
        max_speed: value_of("--max-speed").and_then(|v| v.parse::<f64>().ok()).unwrap_or(0.0).max(0.0),
    };
    let gpu = Gpu::new(&search, 65536, 256, 4096);
    let per_run = gpu.per_run();
    let mut checked = 0u64;
    let mut last_stats = Instant::now();
    let mut dropped = 0u64;

    let mut report = |ids: Vec<u32>, lost: u32| {
        dropped += lost as u64;
        for id in ids {
            let address = search.address(id);
            if !search.matches(&address) {
                fail(&format!("GPU ton mismatch: wallet_id {id}"));
            }
            println!("{{\"type\":\"found\",\"address\":\"{address}\",\"wallet_id\":{id}}}");
        }
        let _ = std::io::stdout().flush();
    };
    let mut stats = |checked: u64, force: bool| {
        if force || last_stats.elapsed().as_secs_f64() >= 1.0 {
            println!("{{\"type\":\"stats\",\"checked\":{checked}}}");
            let _ = std::io::stdout().flush();
            last_stats = Instant::now();
        }
    };

    let mut first = 0u64;
    let mut pending: Option<(usize, metal::CommandBuffer, u64)> = None;
    while first < SPACE || pending.is_some() {
        objc::rc::autoreleasepool(|| {
            let started = Instant::now();
            // Следующий запуск — в очередь до того, как ждём текущий (без паузы — только без ограничения).
            let next = if first < SPACE && (pending.is_none() || !throttle.active()) {
                let slot = pending.as_ref().map_or(0, |p| 1 - p.0);
                let command = gpu.submit(slot, first);
                let count = per_run.min(SPACE - first);
                first += per_run;
                Some((slot, command, count))
            } else {
                None
            };
            let done = if throttle.active() { next } else { std::mem::replace(&mut pending, next) };
            if let Some((slot, command, count)) = done {
                let (ids, lost) = gpu.collect(slot, &command);
                report(ids, lost);
                checked += count;
                stats(checked, false);
                if throttle.active() {
                    thread::sleep(throttle.pause(started.elapsed(), count));
                }
            }
        });
    }
    stats(checked, true);
    // Слишком короткий шаблон совпадает миллионами — сверх 4096 за запуск не
    // выдаём (приложение всё равно показывает только первые находки).
    println!("{{\"type\":\"done\",\"not_reported\":{dropped}}}");
    let _ = std::io::stdout().flush();
    std::process::exit(0);
}

pub fn self_test() {
    let mut pubkey = [0u8; 32];
    rand::RngCore::fill_bytes(&mut rand::rngs::OsRng, &mut pubkey);
    let cases: [(&str, Mode, bool, bool); 6] = [
        ("B", Mode::Prefix, true, false),
        ("x", Mode::Suffix, true, false),
        ("aB", Mode::Contains, true, true),
        ("ton", Mode::Contains, false, false),
        ("c", Mode::Prefix, false, true),
        ("-q", Mode::Suffix, false, false),
    ];
    let (threads, per) = (512u32, 64u32);
    for (pattern, mode, case_sensitive, bounceable) in cases {
        let pattern = if case_sensitive { pattern.as_bytes().to_vec() } else { pattern.to_ascii_lowercase().into_bytes() };
        let search = Search { pubkey, pattern, mode, case_sensitive, bounceable };
        let gpu = Gpu::new(&search, threads, per, threads * per);
        // Начало пространства и его конец — там последний запуск обрезается на 2^32.
        for first in [0u64, SPACE - gpu.per_run() / 2] {
            let (mut found, lost) = gpu.collect(0, &gpu.submit(0, first));
            if lost > 0 {
                fail("ton self-test: hit buffer overflow");
            }
            let mut expected: Vec<u32> = (first..(first + gpu.per_run()).min(SPACE))
                .map(|id| id as u32)
                .filter(|&id| search.matches(&search.address(id)))
                .collect();
            found.sort();
            expected.sort();
            let name = String::from_utf8_lossy(&search.pattern).into_owned();
            if found != expected {
                fail(&format!("ton '{name}' from {first}: GPU found {}, CPU expected {}", found.len(), expected.len()));
            }
            println!("{{\"type\":\"self_test\",\"case\":\"ton {name}\",\"from\":{first},\"matched\":{},\"ok\":true}}", found.len());
        }
    }
}
