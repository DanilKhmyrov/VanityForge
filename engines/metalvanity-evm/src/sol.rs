//! Solana на видеокарте (ядро — sol.metal).
//!
//! Каждый запуск хост раздаёт потокам свежие случайные seed'ы; поток проверяет
//! B кандидатов: свой seed, у которого последние 4 байта XOR i (i = 0..B−1).
//! Находка — (поток, i) и ключ, который хост сверяет с ed25519-dalek, прежде
//! чем выдать. Кандидаты одного потока в одном запуске связаны (зная один seed,
//! остальные B−1 получить легко), поэтому из каждой такой группы выдаётся не
//! больше одной находки — ключи разных находок между собой никак не связаны.
//!
//!   metalvanity-evm --sol-target abc:xyz [--sol-target *sub | ?sub ...]
//!                   [--bycatch-run R] [--bycatch-word слово ...]
//!                   [--threads N] [--batch B] [--window 4..14] [--gpu-load ..] [--max-speed ..]
//!
//! Цель — «начало:конец» в base58 (конец до 10 символов), «*подстрока» или
//! «?подстрока» (без учёта регистра). Начало не может начинаться с «1» — у
//! Solana это нулевой старший байт ключа.
//! Вывод: {"type":"found","network":"sol","address":"...","private_key":"<seed hex>"}

use crate::{b58_digit, b58_encode, fail, Throttle, B58, B58_FOLD_CLASSES};
use ed25519_dalek::SigningKey;
use metal::{CompileOptions, Device, MTLResourceOptions, MTLSize};
use num_bigint::BigUint;
use rand::rngs::OsRng;
use rand::RngCore;
use std::collections::HashSet;
use std::ffi::c_void;
use std::io::Write;
use std::thread;
use std::time::Instant;

const KERNEL: &str = include_str!("sol.metal");
const SOL_LEN: usize = 44;
const MAX_SUFFIX: usize = 10;
const MAX_TARGETS: usize = 256;
const TARGET_WORDS: usize = 24;
const CONTAINS_WORDS: usize = 12;
const HIT_WORDS: usize = 12;
/// Окно 12 бит: 22 сложения на ключ, таблица 8,6 МБ (строится за ~0,5 с).
/// Шире почти не быстрее — упирается в чтение таблицы.
const DEFAULT_WINDOW: u32 = 12;

// ---- Таблица d·2^(W·pos)·B (num-bigint: нужна один раз при старте) ----

fn field_p() -> BigUint {
    (BigUint::from(1u8) << 255usize) - 19u8
}

fn inv(a: &BigUint, p: &BigUint) -> BigUint {
    a.modpow(&(p - 2u8), p)
}

fn sub(a: &BigUint, b: &BigUint, p: &BigUint) -> BigUint {
    (a + p - (b % p)) % p
}

fn fe_words(a: &BigUint) -> [u32; 8] {
    let mut w = [0u32; 8];
    for (i, d) in a.to_u32_digits().iter().enumerate() {
        w[i] = *d;
    }
    w
}

/// Таблица для ядра: на каждую позицию 2^W записей по 24 слова (y+x, y−x, 2d·x·y).
fn build_table(wbits: u32) -> Vec<u32> {
    let p = field_p();
    let d = (&p - BigUint::from(121665u32)) * inv(&BigUint::from(121666u32), &p) % &p;
    let bx: BigUint = "15112221349535400772501151409588531511454012693041857206046113283949847762202".parse().unwrap();
    let by: BigUint = "46316835694926478169428394003475163141307993866256225615783033603165251855960".parse().unwrap();
    // Проективные (X:Y:Z), сложение add-2008-bbjlp при a = −1; одно обращение на всё — в конце.
    type P3 = (BigUint, BigUint, BigUint);
    let add = |a: &P3, b: &P3| -> P3 {
        let aa = &a.2 * &b.2 % &p;
        let bb = &aa * &aa % &p;
        let c = &a.0 * &b.0 % &p;
        let dd = &a.1 * &b.1 % &p;
        let e = &d * &c % &p * &dd % &p;
        let f = sub(&bb, &e, &p);
        let g = (&bb + &e) % &p;
        let cross = sub(&sub(&((&a.0 + &a.1) * (&b.0 + &b.1) % &p), &c, &p), &dd, &p);
        let x3 = &aa * &f % &p * cross % &p;
        let y3 = &aa * &g % &p * ((&dd + &c) % &p) % &p;
        let z3 = &f * &g % &p;
        (x3, y3, z3)
    };
    let positions = 255u32.div_ceil(wbits);
    let one = BigUint::from(1u8);
    let identity: P3 = (BigUint::from(0u8), one.clone(), one.clone());
    let mut base: P3 = (bx, by, one.clone());
    let mut points: Vec<P3> = Vec::with_capacity((positions << wbits) as usize);
    for _ in 0..positions {
        let mut acc = identity.clone();
        for _ in 0..(1u32 << wbits) {
            points.push(acc.clone());
            acc = add(&acc, &base);
        }
        base = acc;
    }
    // Обратные Z всех точек одним возведением в степень (приём Монтгомери).
    let mut prefix = Vec::with_capacity(points.len());
    let mut running = one.clone();
    for pt in &points {
        running = running * &pt.2 % &p;
        prefix.push(running.clone());
    }
    let mut inverse = inv(&running, &p);
    let mut zinv = vec![BigUint::from(0u8); points.len()];
    for i in (0..points.len()).rev() {
        zinv[i] = if i > 0 { &inverse * &prefix[i - 1] % &p } else { inverse.clone() };
        inverse = inverse * &points[i].2 % &p;
    }
    let two_d = (&d + &d) % &p;
    let mut out = Vec::with_capacity(points.len() * 24);
    for (pt, zi) in points.iter().zip(&zinv) {
        let x = &pt.0 * zi % &p;
        let y = &pt.1 * zi % &p;
        out.extend(fe_words(&((&y + &x) % &p)));
        out.extend(fe_words(&sub(&y, &x, &p)));
        out.extend(fe_words(&(&two_d * &x % &p * &y % &p)));
    }
    out
}

// ---- Цели ----

fn b58_big(s: &str) -> BigUint {
    s.chars().fold(BigUint::from(0u8), |acc, c| acc * 58u8 + b58_digit(c).unwrap())
}

fn be_words(n: &BigUint) -> [u32; 8] {
    let le = fe_words(n);
    let mut w = [0u32; 8];
    for i in 0..8 {
        w[i] = le[7 - i];
    }
    w
}

#[derive(Clone)]
pub struct SolTarget {
    prefix: String,
    suffix: String,
}

impl SolTarget {
    pub fn parse(raw: &str) -> SolTarget {
        let (prefix, suffix) = raw.split_once(':').unwrap_or((raw, ""));
        let valid = |s: &str| s.chars().all(|c| b58_digit(c).is_some());
        if !valid(prefix) || !valid(suffix) {
            fail("solana target must be base58");
        }
        if prefix.is_empty() && suffix.is_empty() {
            fail("empty solana target");
        }
        if prefix.len() > SOL_LEN || suffix.len() > MAX_SUFFIX {
            fail("solana target too long (prefix ≤ 44, suffix ≤ 10)");
        }
        if prefix.starts_with('1') {
            fail("solana prefix cannot start with 1");
        }
        SolTarget { prefix: prefix.to_string(), suffix: suffix.to_string() }
    }

    fn matches(&self, address: &str) -> bool {
        address.starts_with(&self.prefix) && address.ends_with(&self.suffix)
    }

    /// Записи для ядра: начало — по диапазону на каждую длину адреса (44 и 43;
    /// короче 43 символов адрес без ведущей «1» не бывает), конец — остатки.
    fn records(&self) -> Vec<[u32; TARGET_WORDS]> {
        let mut base = [0u32; TARGET_WORDS];
        if !self.suffix.is_empty() {
            base[0] |= 2;
            let k = self.suffix.len() as u32;
            let value = self.suffix.chars().fold(0u64, |acc, c| acc * 58 + b58_digit(c).unwrap() as u64);
            let m29 = 29u64.pow(k);
            let r29 = value % m29;
            base[1] = k;
            base[18] = (value & ((1u64 << k) - 1)) as u32;
            base[19] = r29 as u32;
            base[20] = (r29 >> 32) as u32;
            base[21] = m29 as u32;
            base[22] = (m29 >> 32) as u32;
        }
        if self.prefix.is_empty() {
            return vec![base];
        }
        let max = (BigUint::from(1u8) << 256usize) - 1u8;
        // Без нулевого старшего байта (иначе адрес начался бы с «1»): n ≥ 2^248.
        let min = BigUint::from(1u8) << 248usize;
        let mut out = Vec::new();
        for len in [44usize, 43] {
            if self.prefix.len() > len {
                continue;
            }
            let fill = len - self.prefix.len();
            let lo = b58_big(&(self.prefix.clone() + &"1".repeat(fill))).max(min.clone());
            let hi = b58_big(&(self.prefix.clone() + &"z".repeat(fill))).min(max.clone());
            if lo > hi {
                continue;
            }
            let mut w = base;
            w[0] |= 1;
            w[2..10].copy_from_slice(&be_words(&lo));
            w[10..18].copy_from_slice(&be_words(&hi));
            out.push(w);
        }
        if out.is_empty() {
            // Такого начала у адреса Solana не бывает: цель, которой ничто не подходит.
            let mut w = base;
            w[0] |= 1;
            w[2..10].copy_from_slice(&[u32::MAX; 8]);
            out.push(w);
        }
        out
    }
}

/// «*подстрока» — цифры base58, «?подстрока» — классы без учёта регистра.
#[derive(Default)]
pub struct SolContains {
    exact: Vec<Vec<u8>>,
    folded: Vec<Vec<u8>>,
}

impl SolContains {
    pub fn push_exact(&mut self, raw: &str) {
        let digits: Option<Vec<u8>> = raw.chars().map(|c| b58_digit(c).map(|d| d as u8)).collect();
        match digits {
            Some(d) if !d.is_empty() && d.len() <= SOL_LEN => self.exact.push(d),
            _ => fail("solana contains target must be 1..44 base58 characters"),
        }
    }

    pub fn push_folded(&mut self, raw: &str) {
        let classes: Option<Vec<u8>> = raw
            .chars()
            .map(|c| c.to_lowercase().next().and_then(|l| B58_FOLD_CLASSES.find(l)).map(|i| i as u8))
            .collect();
        match classes {
            Some(d) if !d.is_empty() && d.len() <= SOL_LEN => self.folded.push(d),
            _ => fail("solana contains target must be 1..44 base58 characters"),
        }
    }

    fn len(&self) -> usize {
        self.exact.len() + self.folded.len()
    }

    fn words(&self) -> Vec<u32> {
        let mut out = vec![self.len() as u32];
        let items = self.exact.iter().map(|d| (d, false)).chain(self.folded.iter().map(|d| (d, true)));
        for (item, folded) in items {
            let mut w = [0u32; CONTAINS_WORDS];
            w[0] = item.len() as u32 | if folded { 1 << 16 } else { 0 };
            for (j, &v) in item.iter().enumerate() {
                w[1 + j / 4] |= (v as u32) << (8 * (j % 4));
            }
            out.extend(w);
        }
        out
    }

    fn matches(&self, address: &str) -> bool {
        let lower = address.to_lowercase();
        self.exact.iter().any(|d| {
            let needle: String = d.iter().map(|&x| B58[x as usize] as char).collect();
            address.contains(&needle)
        }) || self.folded.iter().any(|d| {
            let needle: String = d.iter().map(|&x| B58_FOLD_CLASSES.as_bytes()[x as usize] as char).collect();
            lower.contains(&needle)
        })
    }
}

/// Побочный улов: серия от `run` одинаковых символов в начале или в конце либо
/// слово (без учёта регистра) в начале или в конце адреса.
#[derive(Default)]
pub struct SolBycatch {
    run: u32,
    words: Vec<Vec<u8>>, // классы B58_FOLD_CLASSES
}

impl SolBycatch {
    pub fn push_word(&mut self, raw: &str) {
        let classes: Option<Vec<u8>> = raw
            .chars()
            .map(|c| c.to_lowercase().next().and_then(|l| B58_FOLD_CLASSES.find(l)).map(|i| i as u8))
            .collect();
        match classes {
            Some(d) if !d.is_empty() && d.len() <= SOL_LEN => self.words.push(d),
            _ => fail("solana bycatch word must be 1..44 base58 characters"),
        }
    }

    fn words(&self) -> Vec<u32> {
        let mut out = vec![self.run, self.words.len() as u32];
        for item in &self.words {
            let mut w = [0u32; CONTAINS_WORDS];
            w[0] = item.len() as u32;
            for (j, &v) in item.iter().enumerate() {
                w[1 + j / 4] |= (v as u32) << (8 * (j % 4));
            }
            out.extend(w);
        }
        out
    }

    fn matches(&self, address: &str) -> bool {
        let b = address.as_bytes();
        let start = b.iter().take_while(|&&c| c == b[0]).count() as u32;
        let end = b.iter().rev().take_while(|&&c| c == b[b.len() - 1]).count() as u32;
        if self.run > 0 && (start >= self.run || end >= self.run) {
            return true;
        }
        let lower = address.to_lowercase();
        self.words.iter().any(|d| {
            let needle: String = d.iter().map(|&x| B58_FOLD_CLASSES.as_bytes()[x as usize] as char).collect();
            lower.starts_with(&needle) || lower.ends_with(&needle)
        })
    }
}

struct Search {
    targets: Vec<SolTarget>,
    contains: SolContains,
    bycatch: SolBycatch,
}

impl Search {
    fn matches(&self, address: &str) -> bool {
        self.targets.iter().any(|t| t.matches(address)) || self.contains.matches(address)
    }
}

// ---- GPU ----

struct Hit {
    thread: u32,
    index: u32,
    public: [u8; 32],
    bycatch: bool,
}

type Seeds = Vec<[u8; 32]>;

struct Gpu {
    queue: metal::CommandQueue,
    pipeline: metal::ComputePipelineState,
    table: metal::Buffer,
    scratch: metal::Buffer,
    cfg: metal::Buffer,
    slots: Vec<(metal::Buffer, metal::Buffer, metal::Buffer)>, // (seeds, hits, out)
    threads: u32,
    capacity: u32,
}

impl Gpu {
    fn new(threads: u32, batch: u32, capacity: u32, wbits: u32, records: &[[u32; TARGET_WORDS]], contains: &SolContains,
           bycatch: &SolBycatch) -> Gpu {
        let device = Device::system_default().unwrap_or_else(|| fail("no Metal device"));
        let library = device
            .new_library_with_source(&format!("#define WBITS {wbits}\n{KERNEL}"), &CompileOptions::new())
            .unwrap_or_else(|e| fail(&format!("solana kernel compile failed: {e}")));
        let function = library.get_function("sol_step", None).unwrap_or_else(|e| fail(&e));
        let pipeline = device.new_compute_pipeline_state_with_function(&function).unwrap_or_else(|e| fail(&e));
        let shared = MTLResourceOptions::StorageModeShared;
        let buffer = |data: &[u32]| device.new_buffer_with_data(data.as_ptr() as *const c_void, (data.len() * 4) as u64, shared);

        let mut cfg = vec![threads, batch, capacity, wbits, records.len() as u32];
        for r in records {
            cfg.extend(r);
        }
        cfg.extend(contains.words());
        cfg.extend(bycatch.words());
        let slots = (0..2)
            .map(|_| {
                (device.new_buffer(threads as u64 * 32, shared), device.new_buffer(4, shared),
                 device.new_buffer(capacity as u64 * HIT_WORDS as u64 * 4, shared))
            })
            .collect();
        Gpu {
            queue: device.new_command_queue(),
            table: buffer(&build_table(wbits)),
            scratch: device.new_buffer(threads as u64 * batch as u64 * 4 * 32, MTLResourceOptions::StorageModePrivate),
            cfg: buffer(&cfg),
            slots,
            pipeline,
            threads,
            capacity,
        }
    }

    /// Свежие случайные seed'ы для слота и запуск.
    fn submit(&self, slot: usize) -> (metal::CommandBuffer, Seeds) {
        let (seed_buf, hits, out) = &self.slots[slot];
        let mut seeds: Seeds = vec![[0u8; 32]; self.threads as usize];
        for s in seeds.iter_mut() {
            OsRng.fill_bytes(s);
        }
        let words: Vec<u32> = seeds
            .iter()
            .flat_map(|s| (0..8).map(move |i| u32::from_be_bytes(s[4 * i..4 * i + 4].try_into().unwrap())))
            .collect();
        unsafe {
            std::ptr::copy_nonoverlapping(words.as_ptr(), seed_buf.contents() as *mut u32, words.len());
            *(hits.contents() as *mut u32) = 0;
        }
        let command = self.queue.new_command_buffer().to_owned();
        let encoder = command.new_compute_command_encoder();
        encoder.set_compute_pipeline_state(&self.pipeline);
        for (i, b) in [seed_buf, &self.table, &self.scratch, &self.cfg, hits, out].iter().enumerate() {
            encoder.set_buffer(i as u64, Some(b), 0);
        }
        let width = self.pipeline.max_total_threads_per_threadgroup().min(256);
        encoder.dispatch_threads(MTLSize::new(self.threads as u64, 1, 1), MTLSize::new(width, 1, 1));
        encoder.end_encoding();
        command.commit();
        (command, seeds)
    }

    fn collect(&self, slot: usize, command: &metal::CommandBuffer) -> Vec<Hit> {
        command.wait_until_completed();
        let (_, hits, out) = &self.slots[slot];
        let count = unsafe { *(hits.contents() as *const u32) }.min(self.capacity) as usize;
        let words = unsafe { std::slice::from_raw_parts(out.contents() as *const u32, count * HIT_WORDS) };
        words
            .chunks(HIT_WORDS)
            .map(|w| {
                let mut public = [0u8; 32];
                for i in 0..8 {
                    public[4 * i..4 * i + 4].copy_from_slice(&w[2 + i].to_le_bytes());
                }
                Hit { thread: w[0], index: w[1], public, bycatch: w[10] == 1 }
            })
            .collect()
    }
}

fn candidate_seed(seeds: &Seeds, thread: u32, index: u32) -> [u8; 32] {
    let mut seed = seeds[thread as usize];
    let last = u32::from_be_bytes(seed[28..32].try_into().unwrap()) ^ index;
    seed[28..32].copy_from_slice(&last.to_be_bytes());
    seed
}

fn public_of(seed: &[u8; 32]) -> [u8; 32] {
    SigningKey::from_bytes(seed).verifying_key().to_bytes()
}

/// Ключ находки, пересчитанный на CPU; расхождение с GPU — ошибка ядра.
fn verify(seeds: &Seeds, hit: &Hit) -> ([u8; 32], String) {
    let seed = candidate_seed(seeds, hit.thread, hit.index);
    if public_of(&seed) != hit.public {
        fail(&format!("GPU ed25519 mismatch: thread {} index {}", hit.thread, hit.index));
    }
    (seed, b58_encode(&hit.public))
}

fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

fn records_of(targets: &[SolTarget]) -> Vec<[u32; TARGET_WORDS]> {
    targets.iter().flat_map(|t| t.records()).collect()
}

pub fn self_test() {
    let (threads, batch) = (512u32, 32u32);
    let capacity = threads * batch;
    for wbits in [4u32, 8, 11, DEFAULT_WINDOW] {
        // Всё подряд: диапазон на всю ширину — каждый кандидат должен прийти и сойтись с dalek.
        let mut everything = [0u32; TARGET_WORDS];
        everything[0] = 1;
        everything[10..18].copy_from_slice(&[u32::MAX; 8]);
        let gpu = Gpu::new(threads, batch, capacity, wbits, &[everything], &SolContains::default(), &SolBycatch::default());
        let (command, seeds) = gpu.submit(0);
        let hits = gpu.collect(0, &command);
        if hits.len() != capacity as usize {
            fail(&format!("sol W={wbits}: expected {capacity} hits, got {}", hits.len()));
        }
        for hit in &hits {
            verify(&seeds, hit);
        }
        println!("{{\"type\":\"self_test\",\"case\":\"sol all W={wbits}\",\"checked\":{},\"ok\":true}}", hits.len());
    }

    let contains = |exact: &[&str], folded: &[&str]| {
        let mut c = SolContains::default();
        exact.iter().for_each(|s| c.push_exact(s));
        folded.iter().for_each(|s| c.push_folded(s));
        c
    };
    let targets = |list: &[&str]| list.iter().map(|s| SolTarget::parse(s)).collect::<Vec<_>>();
    let plain = |targets: Vec<SolTarget>, contains: SolContains| Search { targets, contains, bycatch: SolBycatch::default() };
    let mut caught = SolBycatch { run: 2, words: Vec::new() };
    caught.push_word("a");
    caught.push_word("Zx");
    let cases: Vec<(&str, Search)> = vec![
        // «x» бывает только у 43-символьных адресов, «2» — у обеих длин.
        ("sol prefix", plain(targets(&["A:", "x:", "2:", "Bc:"]), SolContains::default())),
        ("sol suffix", plain(targets(&[":z", ":11", ":Ab", "9:k"]), SolContains::default())),
        ("sol contains", plain(Vec::new(), contains(&["abc", "Zz", "1"], &[]))),
        ("sol contains, any case", plain(Vec::new(), contains(&[], &["aBc", "so"]))),
        // Улов вместе с целью: цель важнее, остальное — улов.
        ("sol bycatch", Search { targets: targets(&["B:"]), contains: SolContains::default(), bycatch: caught }),
    ];
    for (name, search) in &cases {
        let gpu = Gpu::new(threads, batch, capacity, DEFAULT_WINDOW, &records_of(&search.targets), &search.contains, &search.bycatch);
        for run in 0..2 {
            let (command, seeds) = gpu.submit(0);
            let mut found: Vec<String> = Vec::new();
            for hit in gpu.collect(0, &command) {
                let address = verify(&seeds, &hit).1;
                let exact = search.matches(&address);
                if hit.bycatch == exact || (hit.bycatch && !search.bycatch.matches(&address)) {
                    fail(&format!("{name}: GPU marked {address} as bycatch={}", hit.bycatch));
                }
                found.push(address);
            }
            let mut expected: Vec<String> = Vec::new();
            for t in 0..threads {
                for i in 0..batch {
                    let address = b58_encode(&public_of(&candidate_seed(&seeds, t, i)));
                    if search.matches(&address) || search.bycatch.matches(&address) {
                        expected.push(address);
                    }
                }
            }
            found.sort();
            expected.sort();
            if found != expected {
                fail(&format!("{name} run {run}: GPU found {}, CPU expected {}", found.len(), expected.len()));
            }
            println!("{{\"type\":\"self_test\",\"case\":\"{name}\",\"run\":{run},\"matched\":{},\"ok\":true}}", found.len());
        }
    }
}

pub fn main(args: &[String]) -> ! {
    let value_of = |flag: &str| args.iter().position(|a| a == flag).and_then(|i| args.get(i + 1)).cloned();
    let mut search = Search { targets: Vec::new(), contains: SolContains::default(), bycatch: SolBycatch::default() };
    search.bycatch.run = value_of("--bycatch-run").and_then(|v| v.parse().ok()).unwrap_or(0u32).min(SOL_LEN as u32);
    for w in args.windows(2).filter(|w| w[0] == "--bycatch-word") {
        search.bycatch.push_word(&w[1]);
    }
    for w in args.windows(2).filter(|w| w[0] == "--sol-target") {
        if let Some(needle) = w[1].strip_prefix('*') {
            search.contains.push_exact(needle);
        } else if let Some(needle) = w[1].strip_prefix('?') {
            search.contains.push_folded(needle);
        } else {
            search.targets.push(SolTarget::parse(&w[1]));
        }
    }
    let records = records_of(&search.targets);
    if records.len() > 2 * MAX_TARGETS || search.contains.len() > MAX_TARGETS {
        fail("too many solana targets");
    }
    let threads = value_of("--threads").and_then(|v| v.parse().ok()).unwrap_or(32768u32).max(1);
    let batch = value_of("--batch").and_then(|v| v.parse().ok()).unwrap_or(32u32).clamp(1, 256);
    let wbits = value_of("--window").and_then(|v| v.parse().ok()).unwrap_or(DEFAULT_WINDOW).clamp(4, 14);
    let throttle = Throttle {
        load: value_of("--gpu-load").and_then(|v| v.parse::<f64>().ok()).unwrap_or(100.0).clamp(1.0, 100.0) / 100.0,
        max_speed: value_of("--max-speed").and_then(|v| v.parse::<f64>().ok()).unwrap_or(0.0).max(0.0),
    };

    let gpu = Gpu::new(threads, batch, 1024, wbits, &records, &search.contains, &search.bycatch);
    let per_run = threads as u64 * batch as u64;
    let report = |hits: Vec<Hit>, seeds: &Seeds| {
        // Не больше одной находки на поток за запуск: seed'ы внутри группы связаны.
        let mut used = HashSet::new();
        for hit in hits {
            if !used.insert(hit.thread) {
                continue;
            }
            let (seed, address) = verify(seeds, &hit);
            let kind = if search.matches(&address) {
                ""
            } else if search.bycatch.matches(&address) {
                ",\"bycatch\":true"
            } else {
                continue;
            };
            println!("{{\"type\":\"found\",\"network\":\"sol\",\"address\":\"{address}\",\"private_key\":\"{}\"{kind}}}", hex(&seed));
        }
    };

    let mut checked = 0u64;
    let mut last_stats = Instant::now();
    let mut print_stats = |checked: u64| {
        if last_stats.elapsed().as_secs_f64() >= 1.0 {
            println!("{{\"type\":\"stats\",\"checked\":{checked}}}");
            let _ = std::io::stdout().flush();
            last_stats = Instant::now();
        }
    };

    if throttle.active() {
        loop {
            objc::rc::autoreleasepool(|| {
                let started = Instant::now();
                let (command, seeds) = gpu.submit(0);
                let hits = gpu.collect(0, &command);
                let busy = started.elapsed();
                report(hits, &seeds);
                checked += per_run;
                print_stats(checked);
                thread::sleep(throttle.pause(busy, per_run));
            });
        }
    }

    // Следующий запуск ставится в очередь до того, как ждём текущий.
    let mut pending = {
        let (command, seeds) = gpu.submit(0);
        (0usize, command, seeds)
    };
    loop {
        objc::rc::autoreleasepool(|| {
            let slot = 1 - pending.0;
            let (command, seeds) = gpu.submit(slot);
            let (done_slot, done_command, done_seeds) = std::mem::replace(&mut pending, (slot, command, seeds));
            report(gpu.collect(done_slot, &done_command), &done_seeds);
            checked += per_run;
        });
        print_stats(checked);
    }
}
