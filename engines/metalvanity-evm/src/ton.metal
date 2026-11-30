// TON: красивый адрес кошелька v4r2 для существующего ключа — перебор 32-битного
// номера подкошелька (wallet_id) на GPU. Ключ и сид-фраза владельца не меняются.
//
// Хеш данных   = sha256(00 51 ++ seqno(0) ++ wallet_id ++ pubkey ++ 40)       — 1 блок
// Хеш StateInit = sha256(02 01 34 ++ глубина ++ 0000 ++ хеш_кода ++ хеш_данных) — 2 блока
// Адрес = base64url(флаг ++ 00 ++ хеш StateInit ++ crc16) — 48 символов.
//
// cfg: [0] потоков, [1] номеров на поток K, [2] ёмкость out, [3] режим (0 начало,
//      1 конец, 2 где угодно), [4] длина шаблона, [5] 1 — с учётом регистра,
//      [6] флаг адреса (0x51 или 0x11), [7..22] блок данных (16 слов big-endian,
//      wallet_id = 0), [23..38] первый блок StateInit (хеш данных = 0),
//      [39..50] шаблон — ASCII по байту (без учёта регистра — в нижнем регистре).
// params: [0] первый номер запуска (младшие 32 бита), [1] старшие.
// out: номера совпавших подкошельков.

#include <metal_stdlib>
using namespace metal;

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

constant uint SHA256_IV[8] = { 0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19 };

constant uchar B64[64] = {
    'A','B','C','D','E','F','G','H','I','J','K','L','M','N','O','P','Q','R','S','T','U','V','W','X','Y','Z',
    'a','b','c','d','e','f','g','h','i','j','k','l','m','n','o','p','q','r','s','t','u','v','w','x','y','z',
    '0','1','2','3','4','5','6','7','8','9','-','_',
};

static inline uint rotr32(uint x, uint n) { return (x >> n) | (x << (32 - n)); }

// Один блок SHA-256: st — состояние (вход и выход), w — 16 слов big-endian (портятся).
static inline void sha256_compress(thread uint *st, thread uint *w) {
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
    st[0] += a; st[1] += b; st[2] += c; st[3] += d; st[4] += e; st[5] += f; st[6] += g; st[7] += hh;
}

// Байт j (0..35) адреса до base64: флаг, 00, хеш StateInit, crc16.
static inline uint raw_byte(uint j, uint flag, thread const uint *H, uint crc) {
    if (j == 0) return flag;
    if (j == 1) return 0;
    if (j >= 34) return j == 34 ? (crc >> 8) : (crc & 0xffu);
    uint k = j - 2;
    return (H[k >> 2] >> (24 - 8 * (k & 3))) & 0xffu;
}

// CRC-16/XMODEM первых 34 байт.
static inline uint crc16(uint flag, thread const uint *H) {
    uint crc = 0;
    for (uint j = 0; j < 34; j++) {
        crc ^= raw_byte(j, flag, H, 0) << 8;
        for (int b = 0; b < 8; b++) crc = (crc & 0x8000u) ? ((crc << 1) ^ 0x1021u) : (crc << 1);
        crc &= 0xffffu;
    }
    return crc;
}

// Символ i (0..47) адреса — биты [6i, 6i + 6) из 36 байт.
static inline uchar addr_char(uint i, uint flag, thread const uint *H, uint crc, bool fold) {
    uint bit = 6 * i, j = bit >> 3, shift = bit & 7;
    uint pair = (raw_byte(j, flag, H, crc) << 8) | (j + 1 < 36 ? raw_byte(j + 1, flag, H, crc) : 0);
    uchar c = B64[(pair >> (10 - shift)) & 63u];
    if (fold && c >= 'A' && c <= 'Z') c += 32;
    return c;
}

kernel void ton_step(constant uint *cfg       [[buffer(0)]],
                     constant uint *params    [[buffer(1)]],
                     device atomic_uint *hits [[buffer(2)]],
                     device uint *out         [[buffer(3)]],
                     uint t [[thread_position_in_grid]]) {
    uint threads = cfg[0], per = cfg[1];
    if (t >= threads) return;
    uint mode = cfg[3], len = cfg[4], flag = cfg[6];
    bool fold = cfg[5] == 0;
    constant uint *pattern = cfg + 39;
    // Символы адреса, которые смотрит шаблон: начало — 2..2+len, конец — 48−len..48.
    uint first = mode == 1 ? 48 - len : 2;
    uint last = mode == 0 ? 2 + len : 48;   // не включая
    bool need_crc = last > 45;               // символы 45..47 задевают crc16
    ulong base = (ulong(params[1]) << 32 | params[0]) + ulong(t) * per;

    for (uint k = 0; k < per; k++) {
        ulong id64 = base + k;
        if (id64 > 0xFFFFFFFFUL) return;
        uint id = uint(id64);

        uint w[16];
        for (int i = 0; i < 16; i++) w[i] = cfg[7 + i];
        w[1] |= id >> 16;
        w[2] |= id << 16;
        uint D[8];
        for (int i = 0; i < 8; i++) D[i] = SHA256_IV[i];
        sha256_compress(D, w);

        uint H[8];
        for (int i = 0; i < 8; i++) H[i] = SHA256_IV[i];
        for (int i = 0; i < 16; i++) w[i] = cfg[23 + i];
        w[9] |= D[0] >> 24;
        for (int j = 0; j < 6; j++) w[10 + j] = (D[j] << 8) | (D[j + 1] >> 24);
        sha256_compress(H, w);
        w[0] = (D[6] << 8) | (D[7] >> 24);
        w[1] = (D[7] << 8) | 0x80u;
        for (int i = 2; i < 15; i++) w[i] = 0;
        w[15] = 71 * 8;
        sha256_compress(H, w);

        uint crc = need_crc ? crc16(flag, H) : 0;
        bool hit = false;
        if (mode != 2) {
            hit = true;
            for (uint i = first; i < last && hit; i++)
                hit = addr_char(i, flag, H, crc, fold) == ((pattern[(i - first) >> 2] >> (8 * ((i - first) & 3))) & 0xffu);
        } else {
            uchar body[46];
            for (uint i = 0; i < 46; i++) body[i] = addr_char(2 + i, flag, H, crc, fold);
            for (uint pos = 0; pos + len <= 46 && !hit; pos++) {
                bool same = true;
                for (uint j = 0; j < len && same; j++)
                    same = body[pos + j] == ((pattern[j >> 2] >> (8 * (j & 3))) & 0xffu);
                hit = same;
            }
        }
        if (hit) {
            uint idx = atomic_fetch_add_explicit(hits, 1, memory_order_relaxed);
            if (idx < cfg[2]) out[idx] = id;
        }
    }
}
