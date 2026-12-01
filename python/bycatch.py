"""
Побочный улов: пока видеокарта ищет заданное условие, она проверяет миллиарды
адресов, и среди выброшенных попадаются красивые сами по себе — серия
одинаковых символов на краю или слово из словаря в начале либо в конце.

Здесь — словари и настройки улова по умолчанию для каждой сети; в приложении
их можно менять (длина серии, какие слова ловить, свои слова). Проверка адреса
и цели движка — в rules.py.

EVM: слова английские, записанные «хакерским» hex (o → 0, i и l → 1, s → 5,
t → 7, g → 9, z → 2: deadc0ffee, 5ca1ab1e…), не короче 9 символов — слово из 8
встречается у 90 млн адресов/с примерно раз в минуту на каждое слово. Серия —
от 9 одинаковых символов (раз в ~25 с на M4).

Solana: серия от 6 символов попадается при ~6 млн адресов/с примерно раз в
минуту; слова — без учёта регистра, только те, что встречаются не чаще ~15 раз
в час.

TRON и Bitcoin: улов — дополнительные цели движка, их проверка стоит заметной
доли скорости (контрольная сумма base58 на каждый адрес), поэтому по умолчанию
выключен. Слова — с учётом регистра, как написаны.
"""
from typing import Dict, List

import rules

# Слово (как читается) — hex получается заменами rules.LEET.
_EVM_WORDS = (
    # мемы и фразы
    "deadcoffee", "badcoffee", "coffeebabe", "coffeecode", "goodcoffee", "decafcoffee", "deadbeefcafe",
    "cafebabe1337", "1337c0de", "facefeedbabe", "feedfacecafe", "acefacade", "boldbeef", "goodfood1337",
    # числа
    "0123456789", "123456789", "1234567890", "987654321", "9876543210", "0123456789abcdef", "fedcba9876543210",
    # английские слова
    "accessible", "associate", "associated", "celestial", "classical", "classified", "classless",
    "collected", "collectable", "collectible", "debatable", "decidable", "dedicated", "defeatist",
    "deletable", "desiccate", "detectable", "detestable", "dialectic", "dislocated", "dissected",
    "facilitate", "flagellate", "floodgate", "lifeblood", "satisfied", "sabbatical", "selectable",
    "sidesaddle", "steadfast", "stateside", "battlefield", "closefisted", "falsifiable", "disaffected",
    "localizable", "tessellated", "decolletage", "ecclesiastic", "gibblegabble", "fiddledeedee",
    "afflicted", "affiliate", "adiabatic", "calcified", "castigate", "bellicose", "ceaseless",
    "deflected", "disbelief", "effaceable", "delectable", "defoliate", "toastable", "scaffolded",
    "fossilized", "bottlefed", "tasteless", "blissless", "cascaded", "accolades", "decodable",
    "fabledfoe", "cabbaged", "basicallyfee",
)
MIN_EVM_WORD = 9

# hex → слово; только слова, которые записываются целиком и не короче MIN_EVM_WORD.
WORDS: Dict[str, str] = {}
for _w in _EVM_WORDS:
    _h = rules.leet(_w)
    if _h and len(_h) >= MIN_EVM_WORD and _h not in WORDS:
        WORDS[_h] = _w

DEFAULTS: Dict[str, dict] = {
    "eth": {"on": True, "run": 9, "words": list(WORDS.values())},
    "sol": {"on": True, "run": 6, "words": [
        "solana", "phantom", "solflare", "backpack", "jupiter", "raydium", "metaplex",
        "bitcoin", "satoshi", "ethereum", "airdrop", "diamond", "mainnet", "hodler",
        "memecoin", "moonshot", "pumppump", "bonkbonk",
    ]},
    "trx": {"on": False, "run": 7, "words": [
        "Satoshi", "Bitcoin", "Binance", "Tether", "Justin", "Dragon", "Rocket",
        "Diamond", "Crypto", "Jackpot", "Fortune", "Winner",
    ]},
    "btc": {"on": False, "run": 8, "words": [
        "cypherpunk", "satsstack", "hashrate", "kraken", "wealth", "heaven", "nuclear", "thunder",
    ]},
    "btc1": {"on": False, "run": 7, "words": [
        "Satoshi", "Bitcoin", "Nakamoto", "Genesis", "Freedom", "Crypto",
    ]},
}


def default_config(network: str) -> "rules.Bycatch":
    d = DEFAULTS[network]
    return rules.Bycatch(network, d["run"], tuple(d["words"]))


def defaults_on() -> List[str]:
    return [net for net, d in DEFAULTS.items() if d["on"]]
