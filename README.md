**English** | [Русский](README.ru.md)

# VanityForge

A generator for "vanity" crypto addresses: **EVM (ETH, BSC, Polygon, etc.)**, **Bitcoin** (bc1q… and 1…), **Tron**, **Solana**, **TON**, plus vanity **smart-contract addresses** (CREATE2/CREATE3). A native macOS app and a CLI, both on the same engines; EVM, Bitcoin, TRON and Solana search runs on the Apple Silicon GPU.

![VanityForge finding vanity addresses on the GPU](docs/demo.gif)

## Features

- **Wallets — a condition builder:** each network has its own presets sized to its speed (7 identical characters for TRON, 6 for Solana, 9–11 for EVM), popular words of its own, and your own conditions: N identical characters or a text at the start, at the end, at either edge, at both edges or anywhere, with or without case sensitivity. Check any number of them — an address matching any one is a find; rarity and time are shown for each line and for the whole set
- **GPU (Metal):** EVM, TRON and Bitcoin at tens of millions of addresses per second, Solana at ~6 million (about 80× the CPU); the load can be capped at 25/50/75%
- **Contracts:** mining a salt for CREATE2 or CREATE3 (CreateX) — leading zeros, zero bytes, a prefix, Uniswap v4 hook flags
- **Split-key:** mine a vanity EVM/TRON address for a client who sends only a public key — only they will know the private key
- **Avatar:** draw an 8×8 blockies icon (the one Etherscan shows) and pick its colors, or pick a round MetaMask icon (jazzicon) from a gallery — the GPU finds an address with that icon; the tolerance can be fitted to a target time
- **Bycatch, configurable per network:** while the GPU searches for your condition it also catches addresses that are pretty on their own — long runs at an edge and words at the start or end. For each network (EVM, Solana, TRON, Bitcoin) choose the run length, uncheck words you don't need and add your own; the estimated frequency is shown right there. Free for EVM, −13% for Solana; for TRON and Bitcoin it adds GPU targets, so it's off by default
- **TON subwallet:** a vanity address for a wallet you already have — same key and seed phrase, only the subwallet number changes; the GPU checks all 4.29 billion numbers in about a minute
- **Address rating:** paste any address to see what makes it pretty, how rare that is and how long it would take to find on your Mac; save the result as an image
- Exact rarity and time estimates, the chance of having found something by now; impossible patterns are flagged before the start
- Find cards with the matching part highlighted, a QR code, a block-explorer link; history of all finds
- The Mac doesn't sleep during a search, a find counter on the Dock icon, notifications; UI in English and Russian

## Installation

**From a release:** download `VanityForge.dmg` from [Releases](../../releases) and drag the app into `Applications`. The app isn't notarized: on first launch go to System Settings → Privacy & Security → Open Anyway. The Python runtime and all engines are inside the `.app`.

**From source:** you need Xcode Command Line Tools (`xcode-select --install`) and [Rust](https://rustup.rs) for the engines. Python is downloaded by the build script as a self-contained runtime.

```bash
git clone git@github.com:DanilKhmyrov/VanityForge.git
cd VanityForge/app
./scripts/make_app.sh      # VanityForge.app (./scripts/make_dmg.sh — the .dmg)
open VanityForge.app
```

## Speed (MacBook Air M4)

| What | Engine | Addresses/s |
|---|---|---|
| EVM: start / end / anywhere | GPU, `metalvanity-evm` | ~90M |
| TRON: start | GPU | ~60M |
| TRON: end / anywhere | GPU | ~25M |
| EVM, GPU off | CPU, `ethvanity` | ~10M |
| Bitcoin: bc1q… / 1… | GPU, `metalvanity-evm` | ~65M |
| Solana | GPU, `metalvanity-evm` | ~6M |
| Solana, GPU off | CPU, 10 processes | ~50–90K |
| TON, new wallet | CPU, 10 processes | ~120 |
| TON, subwallet of an existing key | GPU, `metalvanity-evm` | ~75M (all 2^32 in a minute) |
| TON, subwallet, GPU off | CPU, `ethvanity` | ~7.5M |
| Contracts CREATE2 / CREATE3 | GPU, `metalvanity` | ~170M / ~60M |

Figures are for a cool machine: a fanless MacBook Air slows down after a few minutes under load (we saw the GPU drop from ~90M to 40–60M).

## How the search works

EVM and TRON go to the GPU; with the GPU off, EVM is searched by `ethvanity` (Rust, CPU, the same window trick with one batched inversion per 1025 points). TON runs on the CPU. Python is only a fallback for when the engines aren't built.

- **`metalvanity-evm`** ([engines/metalvanity-evm](engines/metalvanity-evm)) — secp256k1 and keccak in a Metal kernel. Each thread checks a window of points Q ± j·G with one batched inversion per 513 points. The same pass checks TRON: a base58 prefix becomes a numeric range, the end and the middle of the address are checked via sha256d and base58 on the GPU.
- **Solana** ([sol.metal](engines/metalvanity-evm/src/sol.metal)) is a separate kernel in the same engine. Wallets store a 32-byte seed and the curve key is SHA-512 of it, so the "next key = previous + G" trick doesn't apply: every candidate costs a full SHA-512 and a scalar multiplication. The multiplication uses a precomputed table of 12-bit windows (22 point additions, no doublings) and one batched inversion per 32 keys; a base58 prefix becomes a range of 256-bit numbers. Each run gets fresh random seeds from the OS; at most one find per GPU thread per run is reported, so no two finds have related keys.
- Every find is re-derived from its private key on the CPU twice (libsecp256k1, then coincurve; for Solana ed25519-dalek, then solders) before it is shown. Each GPU thread starts from its own random key, all starts are reseeded every 30 s.
- **TON:** a new key is derived from a mnemonic (PBKDF2), so only ~120 addresses/s. It is much faster to search a vanity address for an existing wallet by its subwallet number: the key and the mnemonic stay the same, and the GPU ([ton.metal](engines/metalvanity-evm/src/ton.metal): three SHA-256 blocks per number) goes through all 2^32 options in about a minute (10 minutes on the CPU). In the app: select only TON and turn on "Subwallet of my wallet"; from the CLI: `python3 python/bridge.py --ton-subwallet <public key or address> --custom prefix:ABC`. The first character after `UQ`/`EQ` can only be A–D (its top bits are always zero).

## Contracts (CREATE2 / CREATE3)

The address of a CREATE2 contract is `keccak256(0xff ++ factory ++ salt ++ keccak256(code))[12:]`; VanityForge iterates the salt. **CREATE3** via CreateX doesn't depend on the code: mine a salt once, deploy any contract later. There are no private keys: the result is a salt, which can be handed to the client as is. The first 20 bytes of the salt are the client's wallet, so nobody else can use the salt (or front-run it).

```bash
python3 python/create2.py --init-code-hash 0x… --caller 0x… --goal leading --min 4
python3 python/create2.py --kind create3 --caller 0x… --goal leading --min 4
```

`--goal`: `leading`, `zeros`, `prefix` (with `--prefix dead`), `hook` (with `--hook-flags 00C0`); `--factory`: `immutable` (default), `arachnid` or any address.

## Split-key

The client runs `python3 python/splitkey.py new` and sends only the public key. The app looks for a tweak k such that the address of P + k·G is pretty; the client builds the key themselves: `python3 python/splitkey.py combine <their private key> <k> [eth|trx]`. Works for EVM and TRON, on the GPU too.

## CLI

```bash
python3 -m venv venv && source venv/bin/activate
pip install -r python/requirements.txt
python3 python/main.py eth run:start:10            # EVM, 10 identical characters at the start
python3 python/main.py trx run:end:7,word:Satoshi   # Tron: 7 identical at the end or the word Satoshi
```

Networks: `eth`, `trx`, `sol`, `ton`, `btc`, `btc1`, `all`. Conditions are comma-separated rules: `run:<where>:<N>` (N identical characters), `text:<where>:<text>` (`:cs` at the end — case-sensitive), `word:<word>`; where is `start`, `end`, `edge`, `both` or `anywhere`. Without a condition each network uses its presets. The CLI uses the same engines as the app.

## Where finds are saved

The app keeps them in `~/Library/Application Support/VanityForge/results/` (the "Results folder" button), the CLI in `results/` in the current folder: one file per find with the network, address, key (or salt / tweak k), conditions and time.

**Private keys are stored in plain text.** This is a generator, not a wallet: move the keys you need into secure storage and don't keep `results/` longer than necessary.

## Repository layout

```
app/                     macOS app (SwiftUI) and build scripts (app/scripts)
engines/ethvanity/       Rust, CPU: EVM wallets, CREATE2/CREATE3, TON subwallets
engines/metalvanity/     Swift + Metal, GPU: CREATE2/CREATE3
engines/metalvanity-evm/ Rust + Metal, GPU: EVM and TRON wallets
python/                  bridge.py (app ↔ engines), CLI main.py, create2/splitkey/tonsub
docs/                    roadmap, demo
```

## License

[GPL-3.0](LICENSE)
