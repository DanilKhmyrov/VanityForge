// Перебор адресов на GPU: secp256k1 + keccak (EVM, TRON) и hash160 (Bitcoin).
//
// У каждого потока своя точка Q (аффинная, в `points`) — центр окна. За один
// запуск поток проверяет 2B+1 точек: Q и Q ± j·G (j = 1..B, таблица j·G — в
// `table`). У Q + j·G и Q − j·G общий знаменатель (x_j − x_Q), поэтому одно
// обратное даёт сразу две точки. Все B (+1) обращений сводятся к одному
// приёмом Монтгомери: прямой проход копит произведения в `scratch`, обратный
// раздаёт каждому его обратное. Последняя запись таблицы — (2B+1)·G: ею Q
// сдвигается к центру следующего окна.
//
// Поле: 8 слов по 32 бита, little-endian (v[0] — младшее).
// cfg: [0] threads, [1] B, [2] capacity, [3] число шаблонов K, дальше K шаблонов
//      по 10 слов: значение (5) и маска (5) — адрес подходит, если совпал с любым.
// out: по 8 uint на совпадение — поток, смещение в окне (0..2B, центр = B), адрес (5 слов),
//      что совпало: 0 — EVM, 1 — TRON, 2 — побочный улов, 3 — аватарка,
//      4 — Bitcoin 1…, 5 — Bitcoin bc1q… (у Bitcoin вместо адреса — hash160).

#include <metal_stdlib>
using namespace metal;

struct Fe { uint v[8]; };

static inline bool fe_gte_p(thread const Fe &a) {
    for (int i = 7; i >= 2; i--) if (a.v[i] != 0xFFFFFFFFu) return false;
    if (a.v[1] != 0xFFFFFFFEu) return a.v[1] > 0xFFFFFFFEu;
    return a.v[0] >= 0xFFFFFC2Fu;
}

// a + (2^256 − p) mod 2^256 — то же, что a − p, когда a ≥ p или был перенос за 2^256.
static inline void fe_fold(thread Fe &a) {
    ulong c = ulong(a.v[0]) + 0x3D1u;
    a.v[0] = uint(c); c >>= 32;
    c += ulong(a.v[1]) + 1u;
    a.v[1] = uint(c); c >>= 32;
    for (int i = 2; i < 8; i++) { c += a.v[i]; a.v[i] = uint(c); c >>= 32; }
}

static inline Fe fe_add(thread const Fe &a, thread const Fe &b) {
    Fe r;
    ulong c = 0;
    for (int i = 0; i < 8; i++) { c += ulong(a.v[i]) + b.v[i]; r.v[i] = uint(c); c >>= 32; }
    if (c != 0 || fe_gte_p(r)) fe_fold(r);
    return r;
}

static inline Fe fe_sub(thread const Fe &a, thread const Fe &b) {
    Fe r;
    long c = 0;
    for (int i = 0; i < 8; i++) {
        c += long(a.v[i]) - long(b.v[i]);
        r.v[i] = uint(c);
        c >>= 32;
    }
    if (c != 0) {
        // Заём: прибавляем p = 2^256 − 0x1000003D1, то есть вычитаем 0x1000003D1 по модулю 2^256.
        long d = long(r.v[0]) - 0x3D1;
        r.v[0] = uint(d); d >>= 32;
        d += long(r.v[1]) - 1;
        r.v[1] = uint(d); d >>= 32;
        for (int i = 2; i < 8; i++) { d += long(r.v[i]); r.v[i] = uint(d); d >>= 32; }
    }
    return r;
}

// t (512 бит) mod p: hi·2^256 ≡ hi·(2^32 + 977).
static inline Fe fe_reduce(thread const uint *t) {
    Fe r;
    ulong c = 0;
    for (int i = 0; i < 8; i++) {
        c += ulong(t[i]) + ulong(t[8 + i]) * 977u;
        if (i > 0) c += t[7 + i];
        r.v[i] = uint(c);
        c >>= 32;
    }
    c += t[15];
    ulong d = ulong(r.v[0]) + c * 977u;
    r.v[0] = uint(d); d >>= 32;
    d += ulong(r.v[1]) + c;
    r.v[1] = uint(d); d >>= 32;
    for (int i = 2; i < 8; i++) { d += r.v[i]; r.v[i] = uint(d); d >>= 32; }
    if (d != 0 || fe_gte_p(r)) fe_fold(r);
    return r;
}

static inline Fe fe_mul(thread const Fe &a, thread const Fe &b) {
    uint t[16];
    for (int i = 0; i < 16; i++) t[i] = 0;
    for (int i = 0; i < 8; i++) {
        ulong c = 0;
        for (int j = 0; j < 8; j++) {
            c += ulong(a.v[i]) * b.v[j] + t[i + j];
            t[i + j] = uint(c);
            c >>= 32;
        }
        t[i + 8] = uint(c);
    }
    return fe_reduce(t);
}

// Квадрат: 28 перекрёстных произведений (удваиваются) + 8 диагональных вместо 64.
static inline Fe fe_sqr(thread const Fe &a) {
    uint t[16];
    for (int i = 0; i < 16; i++) t[i] = 0;
    for (int i = 0; i < 7; i++) {
        ulong c = 0;
        for (int j = i + 1; j < 8; j++) {
            c += ulong(a.v[i]) * a.v[j] + t[i + j];
            t[i + j] = uint(c);
            c >>= 32;
        }
        t[i + 8] = uint(c);
    }
    for (int k = 15; k > 0; k--) t[k] = (t[k] << 1) | (t[k - 1] >> 31);
    t[0] <<= 1;
    ulong c = 0;
    for (int i = 0; i < 8; i++) {
        ulong sq = ulong(a.v[i]) * a.v[i];
        c += ulong(t[2 * i]) + (sq & 0xFFFFFFFFu);
        t[2 * i] = uint(c); c >>= 32;
        c += ulong(t[2 * i + 1]) + (sq >> 32);
        t[2 * i + 1] = uint(c); c >>= 32;
    }
    return fe_reduce(t);
}

static inline Fe fe_sqr_n(Fe a, int n) {
    for (int i = 0; i < n; i++) a = fe_sqr(a);
    return a;
}

// a^(p−2) — цепочка из libsecp256k1 (255 возведений в квадрат + 15 умножений).
static inline Fe fe_inv(thread const Fe &a) {
    Fe x2 = fe_mul(fe_sqr_n(a, 1), a);
    Fe x3 = fe_mul(fe_sqr_n(x2, 1), a);
    Fe x6 = fe_mul(fe_sqr_n(x3, 3), x3);
    Fe x9 = fe_mul(fe_sqr_n(x6, 3), x3);
    Fe x11 = fe_mul(fe_sqr_n(x9, 2), x2);
    Fe x22 = fe_mul(fe_sqr_n(x11, 11), x11);
    Fe x44 = fe_mul(fe_sqr_n(x22, 22), x22);
    Fe x88 = fe_mul(fe_sqr_n(x44, 44), x44);
    Fe x176 = fe_mul(fe_sqr_n(x88, 88), x88);
    Fe x220 = fe_mul(fe_sqr_n(x176, 44), x44);
    Fe x223 = fe_mul(fe_sqr_n(x220, 3), x3);
    Fe t = fe_mul(fe_sqr_n(x223, 23), x22);
    t = fe_mul(fe_sqr_n(t, 5), a);
    t = fe_mul(fe_sqr_n(t, 3), x2);
    return fe_mul(fe_sqr_n(t, 2), a);
}

static inline Fe load_fe(device const uint *p) { Fe r; for (int i = 0; i < 8; i++) r.v[i] = p[i]; return r; }
static inline Fe load_fe(constant uint *p) { Fe r; for (int i = 0; i < 8; i++) r.v[i] = p[i]; return r; }
static inline void store_fe(device uint *p, thread const Fe &a) { for (int i = 0; i < 8; i++) p[i] = a.v[i]; }

// ---- keccak256 от 64 байт (x ++ y, big-endian) ----

constant ulong RC[24] = {
    0x0000000000000001UL, 0x0000000000008082UL, 0x800000000000808aUL, 0x8000000080008000UL,
    0x000000000000808bUL, 0x0000000080000001UL, 0x8000000080008081UL, 0x8000000000008009UL,
    0x000000000000008aUL, 0x0000000000000088UL, 0x0000000080008009UL, 0x000000008000000aUL,
    0x000000008000808bUL, 0x800000000000008bUL, 0x8000000000008089UL, 0x8000000000008003UL,
    0x8000000000008002UL, 0x8000000000000080UL, 0x000000000000800aUL, 0x800000008000000aUL,
    0x8000000080008081UL, 0x8000000000008080UL, 0x0000000080000001UL, 0x8000000080008008UL,
};

#define ROTL(x, n) (((x) << (n)) | ((x) >> (64 - (n))))

static inline void keccakf(thread ulong *s) {
    for (int r = 0; r < 24; r++) {
        ulong c0 = s[0] ^ s[5] ^ s[10] ^ s[15] ^ s[20];
        ulong c1 = s[1] ^ s[6] ^ s[11] ^ s[16] ^ s[21];
        ulong c2 = s[2] ^ s[7] ^ s[12] ^ s[17] ^ s[22];
        ulong c3 = s[3] ^ s[8] ^ s[13] ^ s[18] ^ s[23];
        ulong c4 = s[4] ^ s[9] ^ s[14] ^ s[19] ^ s[24];
        ulong d0 = c4 ^ ROTL(c1, 1);
        ulong d1 = c0 ^ ROTL(c2, 1);
        ulong d2 = c1 ^ ROTL(c3, 1);
        ulong d3 = c2 ^ ROTL(c4, 1);
        ulong d4 = c3 ^ ROTL(c0, 1);
        ulong b0  = s[0] ^ d0;
        ulong b10 = ROTL(s[1]  ^ d1, 1);
        ulong b20 = ROTL(s[2]  ^ d2, 62);
        ulong b5  = ROTL(s[3]  ^ d3, 28);
        ulong b15 = ROTL(s[4]  ^ d4, 27);
        ulong b16 = ROTL(s[5]  ^ d0, 36);
        ulong b1  = ROTL(s[6]  ^ d1, 44);
        ulong b11 = ROTL(s[7]  ^ d2, 6);
        ulong b21 = ROTL(s[8]  ^ d3, 55);
        ulong b6  = ROTL(s[9]  ^ d4, 20);
        ulong b7  = ROTL(s[10] ^ d0, 3);
        ulong b17 = ROTL(s[11] ^ d1, 10);
        ulong b2  = ROTL(s[12] ^ d2, 43);
        ulong b12 = ROTL(s[13] ^ d3, 25);
        ulong b22 = ROTL(s[14] ^ d4, 39);
        ulong b23 = ROTL(s[15] ^ d0, 41);
        ulong b8  = ROTL(s[16] ^ d1, 45);
        ulong b18 = ROTL(s[17] ^ d2, 15);
        ulong b3  = ROTL(s[18] ^ d3, 21);
        ulong b13 = ROTL(s[19] ^ d4, 8);
        ulong b14 = ROTL(s[20] ^ d0, 18);
        ulong b24 = ROTL(s[21] ^ d1, 2);
        ulong b9  = ROTL(s[22] ^ d2, 61);
        ulong b19 = ROTL(s[23] ^ d3, 56);
        ulong b4  = ROTL(s[24] ^ d4, 14);
        s[0]  = b0  ^ (~b1  & b2);  s[1]  = b1  ^ (~b2  & b3);  s[2]  = b2  ^ (~b3  & b4);
        s[3]  = b3  ^ (~b4  & b0);  s[4]  = b4  ^ (~b0  & b1);
        s[5]  = b5  ^ (~b6  & b7);  s[6]  = b6  ^ (~b7  & b8);  s[7]  = b7  ^ (~b8  & b9);
        s[8]  = b8  ^ (~b9  & b5);  s[9]  = b9  ^ (~b5  & b6);
        s[10] = b10 ^ (~b11 & b12); s[11] = b11 ^ (~b12 & b13); s[12] = b12 ^ (~b13 & b14);
        s[13] = b13 ^ (~b14 & b10); s[14] = b14 ^ (~b10 & b11);
        s[15] = b15 ^ (~b16 & b17); s[16] = b16 ^ (~b17 & b18); s[17] = b17 ^ (~b18 & b19);
        s[18] = b18 ^ (~b19 & b15); s[19] = b19 ^ (~b15 & b16);
        s[20] = b20 ^ (~b21 & b22); s[21] = b21 ^ (~b22 & b23); s[22] = b22 ^ (~b23 & b24);
        s[23] = b23 ^ (~b24 & b20); s[24] = b24 ^ (~b20 & b21);
        s[0] ^= RC[r];
    }
}

static inline uint bswap(uint x) {
    return (x >> 24) | ((x >> 8) & 0xff00u) | ((x << 8) & 0xff0000u) | (x << 24);
}

// Адрес (байты 12..31 keccak256(x ++ y)), упакованный в 5 uint little-endian.
static inline void eth_address(thread const Fe &x, thread const Fe &y, thread uint *a) {
    ulong s[25];
    for (int l = 0; l < 4; l++) {
        s[l]     = ulong(bswap(x.v[7 - 2 * l])) | (ulong(bswap(x.v[6 - 2 * l])) << 32);
        s[4 + l] = ulong(bswap(y.v[7 - 2 * l])) | (ulong(bswap(y.v[6 - 2 * l])) << 32);
    }
    s[8] = 1;
    for (int i = 9; i < 25; i++) s[i] = 0;
    s[16] = 0x8000000000000000UL;
    keccakf(s);
    a[0] = uint(s[1] >> 32); a[1] = uint(s[2]); a[2] = uint(s[2] >> 32);
    a[3] = uint(s[3]);       a[4] = uint(s[3] >> 32);
}

// ---- TRON: тот же 20-байтный адрес, base58check(0x41 ++ адрес ++ checksum) ----

constant uint K256[64] = {
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
};

static inline uint rotr32(uint x, uint n) { return (x >> n) | (x << (32 - n)); }

// Один блок SHA-256 (сообщение уже дополнено): w — 16 слов big-endian, h — результат.
static inline void sha256_block(thread uint *w, thread uint *h) {
    uint st[8] = { 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 };
    uint a = st[0], b = st[1], c = st[2], d = st[3], e = st[4], f = st[5], g = st[6], hh = st[7];
    for (int i = 0; i < 64; i++) {
        uint wi;
        if (i < 16) {
            wi = w[i];
        } else {
            uint w15 = w[(i - 15) & 15], w2 = w[(i - 2) & 15];
            uint s0 = rotr32(w15, 7) ^ rotr32(w15, 18) ^ (w15 >> 3);
            uint s1 = rotr32(w2, 17) ^ rotr32(w2, 19) ^ (w2 >> 10);
            wi = w[i & 15] + s0 + w[(i - 7) & 15] + s1;
            w[i & 15] = wi;
        }
        uint t1 = hh + (rotr32(e, 6) ^ rotr32(e, 11) ^ rotr32(e, 25)) + ((e & f) ^ (~e & g)) + K256[i] + wi;
        uint t2 = (rotr32(a, 2) ^ rotr32(a, 13) ^ rotr32(a, 22)) + ((a & b) ^ (a & c) ^ (b & c));
        hh = g; g = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2;
    }
    h[0] = st[0] + a; h[1] = st[1] + b; h[2] = st[2] + c; h[3] = st[3] + d;
    h[4] = st[4] + e; h[5] = st[5] + f; h[6] = st[6] + g; h[7] = st[7] + hh;
}

// v — 0x41 ++ адрес как 6 слов big-endian (v[0] = 0x41). Возвращает первые 4 байта
// sha256(sha256(21 байт)) — контрольную сумму base58check.
static inline uint tron_checksum(thread const uint *v) {
    uint w[16];
    // 21 байт: 0x41, затем 20 байт адреса; сдвигаем на 3 байта влево внутри слов.
    w[0] = (v[0] << 24) | (v[1] >> 8);
    w[1] = (v[1] << 24) | (v[2] >> 8);
    w[2] = (v[2] << 24) | (v[3] >> 8);
    w[3] = (v[3] << 24) | (v[4] >> 8);
    w[4] = (v[4] << 24) | (v[5] >> 8);
    w[5] = (v[5] << 24) | 0x800000u;   // последний байт адреса, затем 0x80
    for (int i = 6; i < 15; i++) w[i] = 0;
    w[15] = 21 * 8;
    uint h1[8];
    sha256_block(w, h1);
    for (int i = 0; i < 8; i++) w[i] = h1[i];
    w[8] = 0x80000000u;
    for (int i = 9; i < 15; i++) w[i] = 0;
    w[15] = 32 * 8;
    uint h2[8];
    sha256_block(w, h2);
    return h2[0];
}

static inline int cmp6(thread const uint *v, constant uint *bound) {
    for (int i = 0; i < 6; i++) {
        if (v[i] != bound[i]) return v[i] < bound[i] ? -1 : 1;
    }
    return 0;
}

static inline void record(uint t, uint offset, thread const uint *a, uint network,
                          constant uint *cfg, device atomic_uint *hits, device uint *out) {
    uint idx = atomic_fetch_add_explicit(hits, 1, memory_order_relaxed);
    if (idx >= cfg[2]) return;
    device uint *slot = out + idx * 8;
    slot[0] = t; slot[1] = offset;
    for (int i = 0; i < 5; i++) slot[2 + i] = a[i];
    slot[7] = network;
}

// Класс символа base58 без учёта регистра: индекс его строчной формы в
// «123456789abcdefghijklmnopqrstuvwxyz» (A и a → один класс).
constant uchar B58_FOLD[58] = {
    0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 18, 19, 20, 21, 22, 24, 25, 26, 27, 28, 29, 30,
    31, 32, 33, 34, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34,
};

// Флаг серии в «содержит»: N одинаковых символов подряд где угодно (длина — N).
#define CONTAINS_RUN (1u << 17)

template <typename F>
static inline int longest_run_of(F at, int n) {
    int best = 1, cur = 1;
    for (int i = 1; i < n; i++) {
        cur = at(i) == at(i - 1) ? cur + 1 : 1;
        best = max(best, cur);
    }
    return best;
}

static inline uint nibble_at(thread const uint *a, int i) {
    uint byte = (a[i >> 3] >> (8 * ((i >> 1) & 3))) & 0xffu;
    return (i & 1) ? (byte & 0xfu) : (byte >> 4);
}

// 34 цифры base58 адреса TRON (значения 0..57, старшая первой) из 0x41 ++ адрес ++ checksum.
static inline void tron_digits(thread const uint *v, uint chk, thread uchar *digits) {
    // 25 байт числа: 0x41, 20 байт адреса, 4 байта checksum; n[0] — старший
    // байт, n[1..6] — по 4 байта big-endian.
    uint bytes[25];
    bytes[0] = v[0] & 0xffu;
    for (int i = 0; i < 5; i++)
        for (int b = 0; b < 4; b++) bytes[1 + 4 * i + b] = (v[1 + i] >> (24 - 8 * b)) & 0xffu;
    for (int b = 0; b < 4; b++) bytes[21 + b] = (chk >> (24 - 8 * b)) & 0xffu;
    uint n[7];
    n[0] = bytes[0];
    for (int i = 0; i < 6; i++)
        n[1 + i] = (bytes[1 + 4 * i] << 24) | (bytes[2 + 4 * i] << 16) | (bytes[3 + 4 * i] << 8) | bytes[4 + 4 * i];
    // 7 делений на 58^5: каждое даёт 5 младших цифр.
    for (int c = 0; c < 7; c++) {
        ulong rem = 0;
        for (int i = 0; i < 7; i++) {
            ulong cur = (rem << 32) | n[i];
            n[i] = uint(cur / 656356768UL);
            rem = cur % 656356768UL;
        }
        uint chunk = uint(rem);
        for (int d = 0; d < 5; d++) {
            int pos = 34 - c * 5 - d;   // 35 цифр, старшая (нулевая) отбрасывается
            if (pos >= 1) digits[pos - 1] = uchar(chunk % 58);
            chunk /= 58;
        }
    }
}

// ---- Побочный улов: длинная серия на краю адреса или слово из словаря ----

static inline bool sorted_has(constant uint *keys, uint n, uint key) {
    uint lo = 0, hi = n;
    while (lo < hi) {
        uint mid = (lo + hi) >> 1;
        if (keys[mid] < key) lo = mid + 1; else hi = mid;
    }
    return lo < n && keys[lo] == key;
}

// Длина серии одинаковых полубайтов с начала адреса (до 24).
static inline uint run_from_start(thread const uint *a) {
    uint w = bswap(a[0]);
    uint rep = (w >> 28) * 0x11111111u;
    uint d = w ^ rep;
    if (d != 0) return clz(d) >> 2;
    d = bswap(a[1]) ^ rep;
    if (d != 0) return 8 + (clz(d) >> 2);
    return 16 + (clz(bswap(a[2]) ^ rep) >> 2);
}

// Длина серии одинаковых полубайтов с конца адреса (до 24).
static inline uint run_from_end(thread const uint *a) {
    uint w = bswap(a[4]);
    uint rep = (w & 0xfu) * 0x11111111u;
    uint d = w ^ rep;
    if (d != 0) return ctz(d) >> 2;
    d = bswap(a[3]) ^ rep;
    if (d != 0) return 8 + (ctz(d) >> 2);
    return 16 + (ctz(bswap(a[2]) ^ rep) >> 2);
}

// Улов: [0] R — минимальная серия на краю (0 — без серий), [1] n и n ключей
// по возрастанию — первые 8 полубайтов слов для начала, затем m и m ключей —
// последние 8 полубайтов слов для конца. Ключ — грубый фильтр: слово целиком
// (оно длиннее 8 полубайтов) сверяет хост.
static inline bool bycatch_hit(thread const uint *a, constant uint *bc) {
    uint r = bc[0];
    if (r != 0 && (run_from_start(a) >= r || run_from_end(a) >= r)) return true;
    uint n = bc[1];
    if (n != 0 && sorted_has(bc + 2, n, bswap(a[0]))) return true;
    constant uint *suf = bc + 2 + n;
    return suf[0] != 0 && sorted_has(suf + 1, suf[0], bswap(a[4]));
}

// ---- Аватарка: blockies (Etherscan, MetaMask) от адреса в нижнем регистре ----
//
// Как в ethereum/blockies: сид — строка «0x…», четыре 32-битных слова
// h = h·31 + символ по кругу, затем xorshift128 со знаковыми сдвигами — у
// результата всегда нулевой старший бит, и rand() = u / 2^31 лежит в [0, 1).
// Целочисленные формулы ниже совпадают с JS без округлений (оттенок, яркость)
// или почти (клетки).

static inline uint xs_next(thread uint *s) {
    uint t = s[0] ^ (s[0] << 11);
    s[0] = s[1]; s[1] = s[2]; s[2] = s[3];
    s[3] = uint(int(s[3]) ^ (int(s[3]) >> 19) ^ int(t) ^ (int(t) >> 8));
    return s[3];
}

// Цвет: оттенок floor(rand·360) mod 360, насыщенность (не проверяется),
// яркость (rand·4)·25 %. spec: оттенок от, до (по кругу), яркость от, до (%).
static inline bool blockie_color_ok(thread uint *s, constant uint *spec) {
    uint hue = uint((ulong(xs_next(s)) * 360u) >> 31) % 360u;
    xs_next(s);
    ulong sum = ulong(xs_next(s));
    sum += xs_next(s);
    sum += xs_next(s);
    sum += xs_next(s);
    ulong l25 = sum * 25u;  // яркость ≥ x % ⇔ l25 ≥ x·2^31
    bool hue_ok = spec[0] <= spec[1] ? (hue >= spec[0] && hue <= spec[1]) : (hue >= spec[0] || hue <= spec[1]);
    return hue_ok && l25 >= (ulong(spec[2]) << 31) && l25 <= (ulong(spec[3]) << 31);
}

// Аватарка: [0] 0/1, [1] сколько клеток может не совпасть, [2..3] 32 клетки
// левой половины (8 строк × 4, правая — зеркало) по 2 бита: 0 фон, 1 цвет,
// 2 пятна, 3 любая; [4..15] цвет, фон, пятна — по 4 слова, как в blockie_color_ok.
static inline bool avatar_hit(thread const uint *a, constant uint *av) {
    uint s[4] = { 48u, 120u, 0u, 0u };  // «0», «x»
    for (int i = 0; i < 40; i++) {
        uint n = nibble_at(a, i);
        uint k = uint(i + 2) & 3u;
        s[k] = s[k] * 31u + (n < 10 ? 48u + n : 87u + n);
    }
    for (int c = 0; c < 3; c++)
        if (!blockie_color_ok(s, av + 4 + c * 4)) return false;
    uint miss = 0;
    for (int c = 0; c < 32; c++) {
        uint v = uint((ulong(xs_next(s)) * 23u) / (10ul << 31));  // floor(rand·2.3): 0..4
        uint cell = v >= 2 ? 2u : v;
        uint want = (av[2 + (c >> 4)] >> (2 * (c & 15))) & 3u;
        if (want != 3u && want != cell && ++miss > av[1]) return false;
    }
    return true;
}

// cfg после ETH-шаблонов — три секции подряд, каждая начинается с числа записей:
//   TRON-цели по 20 слов:
//     [0] флаги (1 — есть начало, 2 — есть конец), [1] k — длина конца (≤ 10),
//     [2..7] / [8..13] — границы (0x41 ++ адрес) для начала, 6 слов big-endian,
//     [14] конец mod 2^k, [15..16] конец mod 29^k, [17..18] 29^k (lo, hi).
//   ETH «содержит» по 11 слов: [0] длина в полубайтах, дальше по полубайту на байт.
//   TRON «содержит» по 10 слов: [0] длина | (1 << 16), если без учёта регистра,
//   дальше по байту: цифры base58 (0..57) или, без учёта регистра, классы B58_FOLD.
// Начало base58 — это диапазон чисел, проверка без контрольной суммы. Конец —
// остаток числа (адрес ++ checksum) по модулю 58^k = 2^k · 29^k. «Содержит» на
// TRON требует всей base58-строки: sha256d и 7 делений 200-битного числа.
// ---- Bitcoin: hash160 = RIPEMD-160(SHA-256(сжатый ключ)) ----

constant uchar RMD_R[80] = {
    0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15,
    7, 4, 13, 1, 10, 6, 15, 3, 12, 0, 9, 5, 2, 14, 11, 8,
    3, 10, 14, 4, 9, 15, 8, 1, 2, 7, 0, 6, 13, 11, 5, 12,
    1, 9, 11, 10, 0, 8, 12, 4, 13, 3, 7, 15, 14, 5, 6, 2,
    4, 0, 5, 9, 7, 12, 2, 10, 14, 1, 3, 8, 11, 6, 15, 13 };
constant uchar RMD_RP[80] = {
    5, 14, 7, 0, 9, 2, 11, 4, 13, 6, 15, 8, 1, 10, 3, 12,
    6, 11, 3, 7, 0, 13, 5, 10, 14, 15, 8, 12, 4, 9, 1, 2,
    15, 5, 1, 3, 7, 14, 6, 9, 11, 8, 12, 2, 10, 0, 4, 13,
    8, 6, 4, 1, 3, 11, 15, 0, 5, 12, 2, 13, 9, 7, 10, 14,
    12, 15, 10, 4, 1, 5, 8, 7, 6, 2, 13, 14, 0, 3, 9, 11 };
constant uchar RMD_S[80] = {
    11, 14, 15, 12, 5, 8, 7, 9, 11, 13, 14, 15, 6, 7, 9, 8,
    7, 6, 8, 13, 11, 9, 7, 15, 7, 12, 15, 9, 11, 7, 13, 12,
    11, 13, 6, 7, 14, 9, 13, 15, 14, 8, 13, 6, 5, 12, 7, 5,
    11, 12, 14, 15, 14, 15, 9, 8, 9, 14, 5, 6, 8, 6, 5, 12,
    9, 15, 5, 11, 6, 8, 13, 12, 5, 12, 13, 14, 11, 8, 5, 6 };
constant uchar RMD_SP[80] = {
    8, 9, 9, 11, 13, 15, 15, 5, 7, 7, 8, 11, 14, 14, 12, 6,
    9, 13, 15, 7, 12, 8, 9, 11, 7, 7, 12, 7, 6, 15, 13, 11,
    9, 7, 15, 11, 8, 6, 6, 14, 12, 13, 5, 14, 13, 13, 7, 5,
    15, 5, 8, 11, 14, 14, 6, 14, 6, 9, 12, 9, 12, 5, 15, 8,
    8, 5, 12, 9, 12, 5, 14, 6, 8, 13, 6, 5, 15, 13, 11, 11 };
constant uint RMD_K[5] = { 0x00000000u, 0x5A827999u, 0x6ED9EBA1u, 0x8F1BBCDCu, 0xA953FD4Eu };
constant uint RMD_KP[5] = { 0x50A28BE6u, 0x5C4DD124u, 0x6D703EF3u, 0x7A6D76E9u, 0x00000000u };

static inline uint rol32(uint x, uint n) { return (x << n) | (x >> (32 - n)); }

static inline uint rmd_f(int j, uint x, uint y, uint z) {
    if (j < 16) return x ^ y ^ z;
    if (j < 32) return (x & y) | (~x & z);
    if (j < 48) return (x | ~y) ^ z;
    if (j < 64) return (x & z) | (y & ~z);
    return x ^ (y | ~z);
}

// RIPEMD-160 одного блока (сообщение уже дополнено), слова little-endian.
static inline void ripemd160_block(thread const uint *X, thread uint *h) {
    uint h0 = 0x67452301u, h1 = 0xEFCDAB89u, h2 = 0x98BADCFEu, h3 = 0x10325476u, h4 = 0xC3D2E1F0u;
    uint a = h0, b = h1, c = h2, d = h3, e = h4;
    uint ap = h0, bp = h1, cp = h2, dp = h3, ep = h4;
    for (int j = 0; j < 80; j++) {
        uint t = rol32(a + rmd_f(j, b, c, d) + X[RMD_R[j]] + RMD_K[j >> 4], RMD_S[j]) + e;
        a = e; e = d; d = rol32(c, 10); c = b; b = t;
        t = rol32(ap + rmd_f(79 - j, bp, cp, dp) + X[RMD_RP[j]] + RMD_KP[j >> 4], RMD_SP[j]) + ep;
        ap = ep; ep = dp; dp = rol32(cp, 10); cp = bp; bp = t;
    }
    uint t = h1 + c + dp;
    h[1] = h2 + d + ep; h[2] = h3 + e + ap; h[3] = h4 + a + bp; h[4] = h0 + b + cp; h[0] = t;
}

// hash160 сжатого ключа (02/03 ++ x) — 5 слов big-endian.
static inline void btc_hash160(thread const Fe &x, thread const Fe &y, thread uint *H) {
    uint w[16];
    uint prefix = 2u + (y.v[0] & 1u);
    w[0] = (prefix << 24) | (x.v[7] >> 8);
    for (int i = 1; i < 8; i++) w[i] = (x.v[8 - i] << 24) | (x.v[7 - i] >> 8);
    w[8] = (x.v[0] << 24) | 0x800000u;
    for (int i = 9; i < 15; i++) w[i] = 0;
    w[15] = 33 * 8;
    uint sh[8];
    sha256_block(w, sh);
    uint X[16];
    for (int i = 0; i < 8; i++) X[i] = bswap(sh[i]);
    X[8] = 0x80u;
    for (int i = 9; i < 16; i++) X[i] = 0;
    X[14] = 32 * 8;
    uint r[5];
    ripemd160_block(X, r);
    for (int i = 0; i < 5; i++) H[i] = bswap(r[i]);
}

// bech32 (BIP-173) адреса bc1q… — 38 символов после «bc1q»: 32 символа данных
// (hash160 по 5 бит) и 6 символов контрольной суммы (только если нужны).
constant uint BECH32_GEN[5] = { 0x3b6a57b2u, 0x26508e6du, 0x1ea119fau, 0x3d4233ddu, 0x2a1462b3u };

static inline uint bech32_step(uint chk, uint v) {
    uint top = chk >> 25;
    chk = ((chk & 0x1ffffffu) << 5) ^ v;
    for (int i = 0; i < 5; i++) if ((top >> i) & 1u) chk ^= BECH32_GEN[i];
    return chk;
}

static inline void bech32_symbols(thread const uint *H, bool with_checksum, thread uchar *sym) {
    for (int k = 0; k < 32; k++) {
        int pos = 5 * k, w = pos >> 5, sh = pos & 31;
        uint val = H[w] << sh;
        if (sh > 27) val |= H[w + 1] >> (32 - sh);
        sym[k] = uchar(val >> 27);
    }
    if (!with_checksum) return;
    // hrp «bc» → [3, 3, 0, 2, 3], затем версия 0, данные и шесть нулей.
    uint chk = 1u;
    chk = bech32_step(chk, 3); chk = bech32_step(chk, 3); chk = bech32_step(chk, 0);
    chk = bech32_step(chk, 2); chk = bech32_step(chk, 3); chk = bech32_step(chk, 0);
    for (int k = 0; k < 32; k++) chk = bech32_step(chk, sym[k]);
    for (int k = 0; k < 6; k++) chk = bech32_step(chk, 0);
    chk ^= 1u;
    for (int k = 0; k < 6; k++) sym[32 + k] = uchar((chk >> (5 * (5 - k))) & 31u);
}

// Base58Check (TRON, Bitcoin 1…): v — версия ++ 20 байт как 6 слов big-endian.
// targets: [n] и по 20 слов (начало — диапазон, конец — остатки, см. выше),
// contains: [m] и по 10 слов.

// Байт i (0..24) числа Base58Check: версия, 20 байт, 4 байта контрольной суммы.
static inline uint b58check_byte(thread const uint *v, uint chk, int i) {
    if (i == 0) return v[0] & 0xffu;
    if (i >= 21) return (chk >> (24 - 8 * (i - 21))) & 0xffu;
    int j = i - 1;
    return (v[1 + (j >> 2)] >> (24 - 8 * (j & 3))) & 0xffu;
}

// Число (25 байт) mod m. Деление 64-битное и на GPU дорогое, поэтому за шаг
// берётся столько байт, сколько влезает в 64 бита вместе с остатком (m < 2^59).
static inline ulong b58check_mod(thread const uint *v, uint chk, ulong m) {
    uint bits = 64 - clz(m);
    int step = int(min(4u, (64u - bits) / 8u));
    ulong r = 0;
    int i = 0;
    while (i < 25) {
        int take = min(step, 25 - i);
        ulong chunk = 0;
        for (int b = 0; b < take; b++) chunk = (chunk << 8) | b58check_byte(v, chk, i + b);
        r = ((r << (8 * take)) | chunk) % m;
        i += take;
    }
    return r;
}

static inline bool in_range6(thread const uint *v, constant uint *tt) {
    return !(tt[0] & 1u) || (cmp6(v, tt + 2) >= 0 && cmp6(v, tt + 8) <= 0);
}

static inline bool base58check_hit(thread const uint *v, constant uint *targets, constant uint *contains) {
    uint ntargets = targets[0], ncontains = contains[0];
    bool have_chk = false;
    uint chk = 0;
    // Цели с одной длиной конца хост кладёт подряд, и остаток по 29^k у них общий:
    // «N одинаковых в конце» — это 58 целей на один остаток. Сначала дешёвые
    // проверки всей группы (диапазон начала, младшие k бит), потом — одно деление
    // на группу: так его выполняют разом все потоки SIMD-группы, которым оно нужно,
    // а не каждый на своей цели по очереди.
    uint k = 0;
    while (k < ntargets) {
        constant uint *tt = targets + 1 + k * 20;
        if (!(tt[0] & 2u)) {
            if (in_range6(v, tt)) return true;
            k++;
            continue;
        }
        if (!have_chk) { chk = tron_checksum(v); have_chk = true; }
        ulong m = ulong(tt[17]) | (ulong(tt[18]) << 32);
        uint end = k;
        bool need = false;
        for (; end < ntargets; end++) {
            constant uint *g = targets + 1 + end * 20;
            if (!(g[0] & 2u) || (ulong(g[17]) | (ulong(g[18]) << 32)) != m) break;
            need = need || (in_range6(v, g) && (chk & ((1u << g[1]) - 1u)) == g[14]);
        }
        if (need) {
            ulong r = b58check_mod(v, chk, m);
            for (uint j = k; j < end; j++) {
                constant uint *g = targets + 1 + j * 20;
                if (in_range6(v, g) && (chk & ((1u << g[1]) - 1u)) == g[14]
                    && r == (ulong(g[15]) | (ulong(g[16]) << 32))) return true;
            }
        }
        k = end;
    }
    if (ncontains == 0) return false;
    if (!have_chk) chk = tron_checksum(v);
    uchar digits[34];
    tron_digits(v, chk, digits);
    uchar folded[34];
    for (int i = 0; i < 34; i++) folded[i] = B58_FOLD[digits[i]];
    int run = -1;
    for (uint k = 0; k < ncontains; k++) {
        constant uint *pt = contains + 1 + k * 10;
        int len = int(pt[0] & 0xffffu);
        if (pt[0] & CONTAINS_RUN) {
            if (run < 0) run = longest_run_of([&](int i) { return digits[i]; }, 34);
            if (run >= len) return true;
            continue;
        }
        bool fold = ((pt[0] >> 16) & 1u) != 0;
        for (int pos = 0; pos + len <= 34; pos++) {
            bool same = true;
            for (int j = 0; j < len && same; j++)
                same = (fold ? folded[pos + j] : digits[pos + j]) == ((pt[1 + (j >> 2)] >> (8 * (j & 3))) & 0xffu);
            if (same) return true;
        }
    }
    return false;
}

static inline void check(thread const Fe &x, thread const Fe &y, uint t, uint offset,
                         constant uint *cfg, device atomic_uint *hits, device uint *out) {
    constant uint *tron = cfg + 4 + cfg[3] * 10;
    uint ntron = tron[0];
    constant uint *eth_contains = tron + 1 + ntron * 20;
    uint nec = eth_contains[0];
    constant uint *tron_contains = eth_contains + 1 + nec * 11;
    uint ntc = tron_contains[0];
    // За «содержит» TRON — улов, аватарка (раскладка — у bycatch_hit и avatar_hit) и Bitcoin.
    constant uint *bycatch = tron_contains + 1 + ntc * 10;
    constant uint *avatar = bycatch + 2 + bycatch[1] + 1 + bycatch[2 + bycatch[1]];
    // Bitcoin: [n] целей 1… по 20 слов, [m] «содержит» 1… по 10, [k] целей bc1q… по 11:
    // [0] режим (0 начало, 1 конец, 2 где угодно) | длина << 8, дальше символы по байту.
    constant uint *btc_legacy = avatar + 16;
    constant uint *btc_legacy_contains = btc_legacy + 1 + btc_legacy[0] * 20;
    constant uint *bech = btc_legacy_contains + 1 + btc_legacy_contains[0] * 10;
    bool bycatch_on = (bycatch[0] | bycatch[1] | bycatch[2 + bycatch[1]]) != 0;
    bool need_eth = cfg[3] != 0 || ntron != 0 || nec != 0 || ntc != 0 || bycatch_on || avatar[0] != 0;

    if (need_eth) {
        uint a[5];
        eth_address(x, y, a);
        bool eth_hit = false;
        for (uint k = 0; k < cfg[3] && !eth_hit; k++) {
            constant uint *pat = cfg + 4 + k * 10;
            eth_hit = (a[0] & pat[5]) == pat[0] && (a[1] & pat[6]) == pat[1] && (a[2] & pat[7]) == pat[2]
                   && (a[3] & pat[8]) == pat[3] && (a[4] & pat[9]) == pat[4];
        }
        int eth_run = -1;
        for (uint k = 0; k < nec && !eth_hit; k++) {
            constant uint *pt = eth_contains + 1 + k * 11;
            int len = int(pt[0] & 0xffffu);
            if (pt[0] & CONTAINS_RUN) {
                if (eth_run < 0) eth_run = longest_run_of([&](int i) { return nibble_at(a, i); }, 40);
                eth_hit = eth_run >= len;
                continue;
            }
            for (int pos = 0; pos + len <= 40 && !eth_hit; pos++) {
                bool same = true;
                for (int j = 0; j < len && same; j++)
                    same = nibble_at(a, pos + j) == ((pt[1 + (j >> 2)] >> (8 * (j & 3))) & 0xffu);
                eth_hit = same;
            }
        }
        if (eth_hit) record(t, offset, a, 0, cfg, hits, out);
        if (!eth_hit && bycatch_on && bycatch_hit(a, bycatch)) record(t, offset, a, 2, cfg, hits, out);
        if (avatar[0] != 0 && avatar_hit(a, avatar)) record(t, offset, a, 3, cfg, hits, out);
        if (ntron != 0 || ntc != 0) {
            uint v[6] = { 0x41u, bswap(a[0]), bswap(a[1]), bswap(a[2]), bswap(a[3]), bswap(a[4]) };
            if (base58check_hit(v, tron, tron_contains)) record(t, offset, a, 1, cfg, hits, out);
        }
    }

    uint nbech = bech[0];
    if (btc_legacy[0] == 0 && btc_legacy_contains[0] == 0 && nbech == 0) return;
    uint H[5];
    btc_hash160(x, y, H);
    // В out — hash160 той же упаковкой, что и адрес EVM (байты little-endian в словах).
    uint packed[5] = { bswap(H[0]), bswap(H[1]), bswap(H[2]), bswap(H[3]), bswap(H[4]) };
    if (btc_legacy[0] != 0 || btc_legacy_contains[0] != 0) {
        uint v[6] = { 0u, H[0], H[1], H[2], H[3], H[4] };
        if (base58check_hit(v, btc_legacy, btc_legacy_contains)) record(t, offset, packed, 4, cfg, hits, out);
    }
    if (nbech == 0) return;
    bool need_checksum = false;
    for (uint k = 0; k < nbech; k++) need_checksum |= (bech[1 + k * 11] & 0xffu) != 0;
    uchar sym[38];
    bech32_symbols(H, need_checksum, sym);
    for (uint k = 0; k < nbech; k++) {
        constant uint *pt = bech + 1 + k * 11;
        uint mode = pt[0] & 0xffu;
        int len = int(pt[0] >> 8);
        if (mode == 3) {
            if (longest_run_of([&](int i) { return sym[i]; }, 38) >= len) { record(t, offset, packed, 5, cfg, hits, out); return; }
            continue;
        }
        int first = mode == 1 ? 38 - len : 0;
        int last = mode == 2 ? 38 - len : first;
        for (int pos = first; pos <= last; pos++) {
            bool same = true;
            for (int j = 0; j < len && same; j++)
                same = sym[pos + j] == ((pt[1 + (j >> 2)] >> (8 * (j & 3))) & 0xffu);
            if (same) { record(t, offset, packed, 5, cfg, hits, out); return; }
        }
    }
}

kernel void step(device uint *points        [[buffer(0)]],
                 constant uint *table       [[buffer(1)]],
                 device uint *scratch       [[buffer(2)]],
                 constant uint *cfg         [[buffer(3)]],
                 device atomic_uint *hits   [[buffer(4)]],
                 device uint *out           [[buffer(5)]],
                 uint t [[thread_position_in_grid]]) {
    uint threads = cfg[0], batch = cfg[1];
    if (t >= threads) return;
    Fe qx = load_fe(points + t * 16), qy = load_fe(points + t * 16 + 8);

    check(qx, qy, t, batch, cfg, hits, out);

    // Прямой проход по записям 0..B (последняя — сдвиг окна): scratch[j] = Π_{i ≤ j} (x_i − x_Q).
    Fe acc = fe_sub(load_fe(table), qx);
    store_fe(scratch + t * 8, acc);
    for (uint j = 1; j <= batch; j++) {
        acc = fe_mul(acc, fe_sub(load_fe(table + j * 16), qx));
        if (j < batch) store_fe(scratch + (j * threads + t) * 8, acc);
    }
    Fe inv = fe_inv(acc);

    // Сдвиг окна: Q + (2B+1)·G.
    Fe next_x, next_y;
    {
        Fe tx = load_fe(table + batch * 16), ty = load_fe(table + batch * 16 + 8);
        Fe inv_b = fe_mul(inv, load_fe(scratch + ((batch - 1) * threads + t) * 8));
        inv = fe_mul(inv, fe_sub(tx, qx));
        Fe lambda = fe_mul(fe_sub(ty, qy), inv_b);
        next_x = fe_sub(fe_sub(fe_sqr(lambda), qx), tx);
        next_y = fe_sub(fe_mul(lambda, fe_sub(qx, next_x)), qy);
    }

    for (int j = int(batch) - 1; j >= 0; j--) {
        Fe tx = load_fe(table + j * 16), ty = load_fe(table + j * 16 + 8);
        Fe inv_j = inv;
        if (j > 0) {
            inv_j = fe_mul(inv, load_fe(scratch + ((j - 1) * threads + t) * 8));
            inv = fe_mul(inv, fe_sub(tx, qx));
        }
        // Q + (j+1)·G
        Fe lambda = fe_mul(fe_sub(ty, qy), inv_j);
        Fe rx = fe_sub(fe_sub(fe_sqr(lambda), qx), tx);
        Fe ry = fe_sub(fe_mul(lambda, fe_sub(qx, rx)), qy);
        check(rx, ry, t, batch + uint(j) + 1, cfg, hits, out);
        // Q − (j+1)·G: λ = −μ, μ = (y_j + y_Q)/(x_j − x_Q)
        Fe mu = fe_mul(fe_add(ty, qy), inv_j);
        Fe sx = fe_sub(fe_sub(fe_sqr(mu), qx), tx);
        Fe sy = fe_sub(fe_mul(mu, fe_sub(sx, qx)), qy);
        check(sx, sy, t, batch - uint(j) - 1, cfg, hits, out);
    }
    store_fe(points + t * 16, next_x);
    store_fe(points + t * 16 + 8, next_y);
}
