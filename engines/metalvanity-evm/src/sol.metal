// Перебор адресов Solana на GPU: ed25519.
//
// Ключ кошелька Solana — 32-байтный seed (так его хранят Phantom, Solflare и
// solana-keygen), из него a = clamp(SHA-512(seed)[0..32]), адрес — base58 от
// a·B. SHA-512 стоит между seed и скаляром, поэтому трюк «следующий ключ =
// прошлый + G», на котором держится перебор EVM, здесь невозможен: каждый
// кандидат — полный SHA-512 и полное умножение базовой точки.
//
// Умножение — по таблице: скаляр режется на окна по W бит, для
// каждой позиции pos таблица хранит d·2^(W·pos)·B, d = 0..2^W−1, в виде
// (y+x, y−x, 2d·x·y). Тогда a·B — это 255/W сложений и ни одного удвоения.
// Точки — в расширенных координатах (X:Y:Z:T); обратное Z у всех B кандидатов
// потока одно на всех (приём Монтгомери, как в ядре EVM).
//
// Поле: p = 2^255 − 19, 8 слов по 32 бита little-endian; значения держим в
// [0, 2^256) и пользуемся тем, что 2^256 ≡ 38. Каноническая форма (< p) — только
// перед кодированием адреса.
//
// seeds: по 8 слов на поток (32 байта big-endian по словам); кандидат i потока —
//        тот же seed, у которого последнее слово XOR i.
// cfg: [0] потоков, [1] B — кандидатов на поток, [2] ёмкость out, [3] W (для справки),
//      [4] число целей n и n целей по 24 слова, затем m и m «содержит» по 12 слов
//      (раскладка — у sol_hit), затем побочный улов (раскладка — у sol_bycatch).
// out: по 12 uint на совпадение: поток, i, публичный ключ (8 слов, little-endian
//      как в кодировке ed25519), 1 — побочный улов (0 — цель), 0.

#include <metal_stdlib>
using namespace metal;

struct Fe { uint v[8]; };

// r + c·38 (c невелико): 2^256 ≡ 38. Если и это перенеслось за 2^256, остаток
// меньше c·38, и ещё одно +38 перенести уже не может.
static inline void fe_fold38(thread Fe &r, ulong c) {
    ulong s = c * 38u;
    for (int i = 0; i < 8; i++) { s += r.v[i]; r.v[i] = uint(s); s >>= 32; }
    r.v[0] += uint(s) * 38u;
}

static inline Fe fe_add(thread const Fe &a, thread const Fe &b) {
    Fe r;
    ulong c = 0;
    for (int i = 0; i < 8; i++) { c += ulong(a.v[i]) + b.v[i]; r.v[i] = uint(c); c >>= 32; }
    fe_fold38(r, c);
    return r;
}

static inline Fe fe_sub(thread const Fe &a, thread const Fe &b) {
    Fe r;
    long c = 0;
    for (int i = 0; i < 8; i++) { c += long(a.v[i]) - long(b.v[i]); r.v[i] = uint(c); c >>= 32; }
    // Заём: r = a − b + 2^256 ≡ a − b + 38, значит вычесть 38. Если и это заняло,
    // r теперь ≥ 2^256 − 38, ещё одно −38 заёма не даст.
    long d = c * 38;
    for (int i = 0; i < 8; i++) { d += long(r.v[i]); r.v[i] = uint(d); d >>= 32; }
    r.v[0] -= uint(-d) * 38u;
    return r;
}

// t (512 бит) → t_lo + 38·t_hi.
static inline Fe fe_reduce(thread const uint *t) {
    Fe r;
    ulong c = 0;
    for (int i = 0; i < 8; i++) { c += ulong(t[i]) + ulong(t[8 + i]) * 38u; r.v[i] = uint(c); c >>= 32; }
    fe_fold38(r, c);
    return r;
}

// По столбцам: младшие и старшие половины произведений столбца копятся в двух
// 64-битных суммах без переносов, перенос — один раз на столбец.
static inline Fe fe_mul(thread const Fe &a, thread const Fe &b) {
    uint t[16];
    ulong carry = 0;
    for (int k = 0; k < 15; k++) {
        ulong lo = carry & 0xFFFFFFFFu, hi = carry >> 32;
        for (int i = max(0, k - 7); i <= min(k, 7); i++) {
            uint x = a.v[i], y = b.v[k - i];
            lo += x * y;
            hi += mulhi(x, y);
        }
        t[k] = uint(lo);
        carry = (lo >> 32) + hi;
    }
    t[15] = uint(carry);
    return fe_reduce(t);
}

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

// a^(p−2) = a^(2^255 − 21) — цепочка из ref10.
static inline Fe fe_inv(thread const Fe &z) {
    Fe t0 = fe_sqr(z);                          // 2
    Fe t1 = fe_mul(z, fe_sqr_n(t0, 2));         // 9
    t0 = fe_mul(t0, t1);                        // 11
    Fe t2 = fe_sqr(t0);                         // 22
    t1 = fe_mul(t1, t2);                        // 2^5 − 1
    t1 = fe_mul(fe_sqr_n(t1, 5), t1);           // 2^10 − 1
    t2 = fe_mul(fe_sqr_n(t1, 10), t1);          // 2^20 − 1
    t2 = fe_mul(fe_sqr_n(t2, 20), t2);          // 2^40 − 1
    t1 = fe_mul(fe_sqr_n(t2, 10), t1);          // 2^50 − 1
    t2 = fe_mul(fe_sqr_n(t1, 50), t1);          // 2^100 − 1
    t2 = fe_mul(fe_sqr_n(t2, 100), t2);         // 2^200 − 1
    t1 = fe_mul(fe_sqr_n(t2, 50), t1);          // 2^250 − 1
    return fe_mul(fe_sqr_n(t1, 5), t0);         // 2^255 − 32 + 11
}

// Каноническое значение (< p).
static inline Fe fe_canon(Fe a) {
    uint top = a.v[7] >> 31;
    a.v[7] &= 0x7FFFFFFFu;
    ulong c = ulong(top) * 19u;
    for (int i = 0; i < 8; i++) { c += a.v[i]; a.v[i] = uint(c); c >>= 32; }
    // Теперь a < 2^255 + 19; a ≥ p ⇔ a + 19 ≥ 2^255.
    Fe b;
    c = 19;
    for (int i = 0; i < 8; i++) { c += a.v[i]; b.v[i] = uint(c); c >>= 32; }
    if (b.v[7] >> 31) { b.v[7] &= 0x7FFFFFFFu; return b; }
    return a;
}

static inline Fe load_fe(device const uint *p) { Fe r; for (int i = 0; i < 8; i++) r.v[i] = p[i]; return r; }
static inline void store_fe(device uint *p, thread const Fe &a) { for (int i = 0; i < 8; i++) p[i] = a.v[i]; }

static inline uint bswap(uint x) {
    return (x >> 24) | ((x >> 8) & 0xff00u) | ((x << 8) & 0xff0000u) | (x << 24);
}

// ---- SHA-512 от 32 байт (один блок) ----

constant ulong K512[80] = {
    0x428a2f98d728ae22UL, 0x7137449123ef65cdUL, 0xb5c0fbcfec4d3b2fUL, 0xe9b5dba58189dbbcUL,
    0x3956c25bf348b538UL, 0x59f111f1b605d019UL, 0x923f82a4af194f9bUL, 0xab1c5ed5da6d8118UL,
    0xd807aa98a3030242UL, 0x12835b0145706fbeUL, 0x243185be4ee4b28cUL, 0x550c7dc3d5ffb4e2UL,
    0x72be5d74f27b896fUL, 0x80deb1fe3b1696b1UL, 0x9bdc06a725c71235UL, 0xc19bf174cf692694UL,
    0xe49b69c19ef14ad2UL, 0xefbe4786384f25e3UL, 0x0fc19dc68b8cd5b5UL, 0x240ca1cc77ac9c65UL,
    0x2de92c6f592b0275UL, 0x4a7484aa6ea6e483UL, 0x5cb0a9dcbd41fbd4UL, 0x76f988da831153b5UL,
    0x983e5152ee66dfabUL, 0xa831c66d2db43210UL, 0xb00327c898fb213fUL, 0xbf597fc7beef0ee4UL,
    0xc6e00bf33da88fc2UL, 0xd5a79147930aa725UL, 0x06ca6351e003826fUL, 0x142929670a0e6e70UL,
    0x27b70a8546d22ffcUL, 0x2e1b21385c26c926UL, 0x4d2c6dfc5ac42aedUL, 0x53380d139d95b3dfUL,
    0x650a73548baf63deUL, 0x766a0abb3c77b2a8UL, 0x81c2c92e47edaee6UL, 0x92722c851482353bUL,
    0xa2bfe8a14cf10364UL, 0xa81a664bbc423001UL, 0xc24b8b70d0f89791UL, 0xc76c51a30654be30UL,
    0xd192e819d6ef5218UL, 0xd69906245565a910UL, 0xf40e35855771202aUL, 0x106aa07032bbd1b8UL,
    0x19a4c116b8d2d0c8UL, 0x1e376c085141ab53UL, 0x2748774cdf8eeb99UL, 0x34b0bcb5e19b48a8UL,
    0x391c0cb3c5c95a63UL, 0x4ed8aa4ae3418acbUL, 0x5b9cca4f7763e373UL, 0x682e6ff3d6b2b8a3UL,
    0x748f82ee5defb2fcUL, 0x78a5636f43172f60UL, 0x84c87814a1f0ab72UL, 0x8cc702081a6439ecUL,
    0x90befffa23631e28UL, 0xa4506cebde82bde9UL, 0xbef9a3f7b2c67915UL, 0xc67178f2e372532bUL,
    0xca273eceea26619cUL, 0xd186b8c721c0c207UL, 0xeada7dd6cde0eb1eUL, 0xf57d4f7fee6ed178UL,
    0x06f067aa72176fbaUL, 0x0a637dc5a2c898a6UL, 0x113f9804bef90daeUL, 0x1b710b35131c471bUL,
    0x28db77f523047d84UL, 0x32caab7b40c72493UL, 0x3c9ebe0a15c9bebcUL, 0x431d67c49c100d4cUL,
    0x4cc5d4becb3e42b6UL, 0x597f299cfc657e2aUL, 0x5fcb6fab3ad6faecUL, 0x6c44198c4a475817UL,
};

static inline ulong rotr64(ulong x, uint n) { return (x >> n) | (x << (64 - n)); }

// Первые 32 байта SHA-512(seed) — 4 слова big-endian. seed — 8 слов big-endian.
static inline void sha512_seed(thread const uint *seed, thread ulong *h) {
    ulong w[16];
    for (int j = 0; j < 4; j++) w[j] = (ulong(seed[2 * j]) << 32) | seed[2 * j + 1];
    w[4] = 0x8000000000000000UL;
    for (int j = 5; j < 15; j++) w[j] = 0;
    w[15] = 256;
    const ulong iv[8] = {
        0x6a09e667f3bcc908UL, 0xbb67ae8584caa73bUL, 0x3c6ef372fe94f82bUL, 0xa54ff53a5f1d36f1UL,
        0x510e527fade682d1UL, 0x9b05688c2b3e6c1fUL, 0x1f83d9abfb41bd6bUL, 0x5be0cd19137e2179UL,
    };
    ulong a = iv[0], b = iv[1], c = iv[2], d = iv[3], e = iv[4], f = iv[5], g = iv[6], hh = iv[7];
    for (int i = 0; i < 80; i++) {
        ulong wi;
        if (i < 16) {
            wi = w[i];
        } else {
            ulong w15 = w[(i - 15) & 15], w2 = w[(i - 2) & 15];
            ulong s0 = rotr64(w15, 1) ^ rotr64(w15, 8) ^ (w15 >> 7);
            ulong s1 = rotr64(w2, 19) ^ rotr64(w2, 61) ^ (w2 >> 6);
            wi = w[i & 15] + s0 + w[(i - 7) & 15] + s1;
            w[i & 15] = wi;
        }
        ulong t1 = hh + (rotr64(e, 14) ^ rotr64(e, 18) ^ rotr64(e, 41)) + ((e & f) ^ (~e & g)) + K512[i] + wi;
        ulong t2 = (rotr64(a, 28) ^ rotr64(a, 34) ^ rotr64(a, 39)) + ((a & b) ^ (a & c) ^ (b & c));
        hh = g; g = f; f = e; e = d + t1; d = c; c = b; b = a; a = t1 + t2;
    }
    h[0] = iv[0] + a; h[1] = iv[1] + b; h[2] = iv[2] + c; h[3] = iv[3] + d;
}

// ---- Точки ed25519 ----

struct Ge { Fe X, Y, Z, T; };

// P + Q, Q — запись таблицы (y+x, y−x, 2d·x·y): 7 умножений (madd-2008-hwcd-3, a = −1).
static inline void ge_madd(thread Ge &p, device const uint *q) {
    Fe yp = load_fe(q), ym = load_fe(q + 8), xy2d = load_fe(q + 16);
    Fe A = fe_mul(fe_sub(p.Y, p.X), ym);
    Fe B = fe_mul(fe_add(p.Y, p.X), yp);
    Fe C = fe_mul(p.T, xy2d);
    Fe D = fe_add(p.Z, p.Z);
    Fe E = fe_sub(B, A), F = fe_sub(D, C), G = fe_add(D, C), H = fe_add(B, A);
    p.X = fe_mul(E, F);
    p.Y = fe_mul(G, H);
    p.T = fe_mul(E, H);
    p.Z = fe_mul(F, G);
}

// Точка из записи таблицы без сложения: (4x : 4y : 4 : 4xy) — то же самое
// проективно, одно умножение вместо семи.
static inline Ge ge_from_niels(device const uint *q) {
    Fe yp = load_fe(q), ym = load_fe(q + 8);
    Fe x2 = fe_sub(yp, ym), y2 = fe_add(yp, ym);   // 2x, 2y
    Ge p;
    p.X = fe_add(x2, x2);
    p.Y = fe_add(y2, y2);
    p.T = fe_mul(x2, y2);
    for (int i = 0; i < 8; i++) p.Z.v[i] = 0;
    p.Z.v[0] = 4;
    return p;
}

// Ширина окна W задаётся при компиляции (#define WBITS, хост дописывает его в
// начало исходника) — так циклы по позициям раскрываются целиком.
#ifndef WBITS
#define WBITS 12
#endif
#define POSITIONS ((255 + WBITS - 1) / WBITS)

// Скаляр как 8 слов little-endian из первых 32 байт SHA-512 (4 слова big-endian).
static inline void scalar_words(thread const ulong *h, thread uint *sc) {
    for (int k = 0; k < 8; k++) {
        uint be = uint(h[k >> 1] >> ((k & 1) ? 0 : 32));
        sc[k] = bswap(be);
    }
}

// Цифра скаляра на позиции pos: биты [pos·W, pos·W + W).
static inline uint scalar_digit(thread const uint *sc, uint pos) {
    uint lo = pos * WBITS, word = lo >> 5, shift = lo & 31;
    uint v = sc[word] >> shift;
    if (shift + WBITS > 32 && word < 7) v |= sc[word + 1] << (32 - shift);
    return v & ((1u << WBITS) - 1u);
}

// ---- Адрес: base58 от 32 байт ключа ----

static inline int cmp8(thread const uint *v, constant uint *bound) {
    for (int i = 0; i < 8; i++) {
        if (v[i] != bound[i]) return v[i] < bound[i] ? -1 : 1;
    }
    return 0;
}

// Класс символа base58 без учёта регистра (как B58_FOLD в kernel.metal).
constant uchar B58_FOLD[58] = {
    0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 18, 19, 20, 21, 22, 24, 25, 26, 27, 28, 29, 30,
    31, 32, 33, 34, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32, 33, 34,
};

// 44 цифры base58 числа n (8 слов big-endian), старшая первой, с ведущими нулями.
static inline void b58_digits44(thread const uint *n_in, thread uchar *digits) {
    uint n[8];
    for (int i = 0; i < 8; i++) n[i] = n_in[i];
    // 9 делений на 58^5: 45 цифр, старшая (всегда 0, 58^44 > 2^256) отбрасывается.
    for (int c = 0; c < 9; c++) {
        ulong rem = 0;
        for (int i = 0; i < 8; i++) {
            ulong cur = (rem << 32) | n[i];
            n[i] = uint(cur / 656356768UL);
            rem = cur % 656356768UL;
        }
        uint chunk = uint(rem);
        for (int d = 0; d < 5; d++) {
            int pos = 44 - c * 5 - d;
            if (pos >= 1) digits[pos - 1] = uchar(chunk % 58);
            chunk /= 58;
        }
    }
}

// Цели — по 24 слова:
//   [0] флаги (1 — начало, 2 — конец), [1] k — длина конца (≤ 10),
//   [2..9] / [10..17] — границы числа (ключ как 256-битное big-endian) для начала:
//   у адреса длины L начало — это диапазон, хост кладёт по цели на L = 44 и 43;
//   [18] конец mod 2^k, [19..20] конец mod 29^k, [21..22] 29^k (lo, hi).
// «Содержит» — по 12 слов: [0] длина | (1 << 16) без учёта регистра, дальше по
//   байту: цифры base58 (0..57) или классы B58_FOLD.
// Адрес — «1» на каждый нулевой старший байт, затем значащие цифры числа.
// 44 цифры адреса и где в них начинается сам адрес: ведущие нулевые цифры минус
// «1» за нулевые байты (их адрес содержит).
static inline int address_digits(thread const uint *n, thread uchar *d) {
    b58_digits44(n, d);
    int lead = 0;
    while (lead < 44 && d[lead] == 0) lead++;
    int zero_bytes = 0;
    while (zero_bytes < 32 && ((n[zero_bytes >> 2] >> (24 - 8 * (zero_bytes & 3))) & 0xffu) == 0) zero_bytes++;
    return max(0, lead - zero_bytes);
}

static inline uint pattern_byte(constant uint *pt, int j) {
    return (pt[1 + (j >> 2)] >> (8 * (j & 3))) & 0xffu;
}

// Внимание: тело sol_hit чувствительно к форме кода. Вариант, где цифры
// считаются через общую с sol_bycatch функцию address_digits, компилятор Metal
// собирает неверно — портятся ключи всех кандидатов, даже когда до этой ветки
// дело не доходит (самотест это ловит). Поэтому здесь цифры считаются на месте.
static inline bool sol_hit(thread const uint *n, constant uint *targets, constant uint *contains) {
    uint ntargets = targets[0];
    for (uint k = 0; k < ntargets; k++) {
        constant uint *tt = targets + 1 + k * 24;
        if ((tt[0] & 1u) && (cmp8(n, tt + 2) < 0 || cmp8(n, tt + 10) > 0)) continue;
        if (tt[0] & 2u) {
            uint kk = tt[1];
            if ((n[7] & ((1u << kk) - 1u)) != tt[18]) continue;
            ulong m = ulong(tt[21]) | (ulong(tt[22]) << 32);
            ulong r = 0;
            for (int i = 0; i < 8; i++)
                for (int b = 0; b < 4; b++) r = (r * 256 + ((n[i] >> (24 - 8 * b)) & 0xffu)) % m;
            if (r != (ulong(tt[19]) | (ulong(tt[20]) << 32))) continue;
        }
        return true;
    }
    uint ncontains = contains[0];
    if (ncontains == 0) return false;
    uchar digits[44];
    b58_digits44(n, digits);
    // Где начинается сам адрес в 44 цифрах: ведущие нулевые цифры минус «1» за
    // нулевые байты (их адрес содержит).
    int lead = 0;
    while (lead < 44 && digits[lead] == 0) lead++;
    int zero_bytes = 0;
    while (zero_bytes < 32 && ((n[zero_bytes >> 2] >> (24 - 8 * (zero_bytes & 3))) & 0xffu) == 0) zero_bytes++;
    int start = max(0, lead - zero_bytes);
    uchar folded[44];
    for (int i = 0; i < 44; i++) folded[i] = B58_FOLD[digits[i]];
    for (uint k = 0; k < ncontains; k++) {
        constant uint *pt = contains + 1 + k * 12;
        int len = int(pt[0] & 0xffffu);
        bool fold = (pt[0] >> 16) != 0;
        for (int pos = start; pos + len <= 44; pos++) {
            bool same = true;
            for (int j = 0; j < len && same; j++)
                same = (fold ? folded[pos + j] : digits[pos + j]) == ((pt[1 + (j >> 2)] >> (8 * (j & 3))) & 0xffu);
            if (same) return true;
        }
    }
    return false;
}

// Побочный улов: [0] R — серия от R одинаковых символов в начале или в конце
// (0 — без серий), [1] m и m слов по 12 слов, как «содержит», — классы
// B58_FOLD (без учёта регистра), ищутся в начале и в конце адреса.
static inline bool sol_bycatch(thread const uint *n, constant uint *bc) {
    uchar d[44];
    int start = address_digits(n, d);
    uint run = bc[0];
    if (run != 0) {
        int a = start;
        while (a + 1 < 44 && d[a + 1] == d[start]) a++;
        if (uint(a - start + 1) >= run) return true;
        int b = 43;
        while (b - 1 >= start && d[b - 1] == d[43]) b--;
        if (uint(44 - b) >= run) return true;
    }
    for (uint k = 0; k < bc[1]; k++) {
        constant uint *pt = bc + 2 + k * 12;
        int len = int(pt[0] & 0xffffu);
        bool at_start = true, at_end = true;
        for (int j = 0; j < len && (at_start || at_end); j++) {
            uint want = pattern_byte(pt, j);
            at_start = at_start && B58_FOLD[d[start + j]] == want;
            at_end = at_end && B58_FOLD[d[44 - len + j]] == want;
        }
        if (at_start || at_end) return true;
    }
    return false;
}

kernel void sol_step(device const uint *seeds  [[buffer(0)]],
                     device const uint *table  [[buffer(1)]],
                     device uint *scratch      [[buffer(2)]],
                     constant uint *cfg        [[buffer(3)]],
                     device atomic_uint *hits  [[buffer(4)]],
                     device uint *out          [[buffer(5)]],
                     uint t [[thread_position_in_grid]]) {
    uint threads = cfg[0], batch = cfg[1];
    if (t >= threads) return;
    constant uint *targets = cfg + 4;
    constant uint *contains = targets + 1 + targets[0] * 24;
    constant uint *bycatch = contains + 1 + contains[0] * 12;
    bool bycatch_on = bycatch[0] != 0 || bycatch[1] != 0;

    uint seed[8];
    for (int i = 0; i < 8; i++) seed[i] = seeds[t * 8 + i];
    uint last = seed[7];

    // scratch: по 4 элемента поля на кандидата — X, Y, Z и произведение Z_0..Z_i.
    #define SLOT(i, f) (scratch + ((ulong((i) * 4 + (f)) * threads + t) * 8))
    // Произведение Z начинается с единицы: неинициализированный acc в ветке,
    // которая «не выполняется», компилятор Metal однажды уже превратил в мусор.
    Fe acc;
    for (int w = 0; w < 8; w++) acc.v[w] = 0;
    acc.v[0] = 1;
    for (uint i = 0; i < batch; i++) {
        seed[7] = last ^ i;
        ulong h[4];
        sha512_seed(seed, h);
        uint sc[8];
        scalar_words(h, sc);
        sc[0] &= ~7u;                                  // байт 0: &= 248
        sc[7] = (sc[7] & 0x7FFFFFFFu) | 0x40000000u;   // байт 31: &= 127, |= 64
        Ge p = ge_from_niels(table + scalar_digit(sc, 0) * 24);
        for (uint pos = 1; pos < POSITIONS; pos++)
            ge_madd(p, table + ((pos << WBITS) + scalar_digit(sc, pos)) * 24);
        store_fe(SLOT(i, 0), p.X);
        store_fe(SLOT(i, 1), p.Y);
        store_fe(SLOT(i, 2), p.Z);
        acc = fe_mul(acc, p.Z);
        store_fe(SLOT(i, 3), acc);
    }
    Fe inv = fe_inv(acc);

    for (int i = int(batch) - 1; i >= 0; i--) {
        Fe zinv = inv;
        if (i > 0) {
            zinv = fe_mul(inv, load_fe(SLOT(i - 1, 3)));
            inv = fe_mul(inv, load_fe(SLOT(i, 2)));
        }
        Fe x = fe_canon(fe_mul(load_fe(SLOT(i, 0)), zinv));
        Fe y = fe_canon(fe_mul(load_fe(SLOT(i, 1)), zinv));
        uint enc[8];
        for (int w = 0; w < 7; w++) enc[w] = y.v[w];
        enc[7] = y.v[7] | ((x.v[0] & 1u) << 31);
        uint n[8];
        for (int w = 0; w < 8; w++) n[w] = bswap(enc[w]);
        bool hit = sol_hit(n, targets, contains);
        bool caught = !hit && bycatch_on && sol_bycatch(n, bycatch);
        if (hit || caught) {
            uint idx = atomic_fetch_add_explicit(hits, 1, memory_order_relaxed);
            if (idx < cfg[2]) {
                device uint *slot = out + idx * 12;
                slot[0] = t; slot[1] = uint(i);
                for (int w = 0; w < 8; w++) slot[2 + w] = enc[w];
                slot[10] = caught ? 1u : 0u; slot[11] = 0;
            }
        }
    }
    #undef SLOT
}
