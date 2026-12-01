"""
Условия поиска и побочного улова — правила из конструктора в приложении.

Правило — строка-спецификация (она же его ключ):
  run:<где>:<N>          N одинаковых символов подряд
  text:<где>:<текст>     текст; ":cs" в конце — с учётом регистра
  word:<слово>           слово из списка: в начале или в конце, как написано
  pair:<начало>:<конец>  разный текст в начале и в конце; ":cs" — с учётом регистра
где: start — в начале, end — в конце, edge — в начале или в конце,
     both — в начале и в конце, anywhere — где угодно.

Правила смотрят на адрес без того, что есть у каждого адреса сети: «0x» у EVM,
«T» у TRON, «1» у Bitcoin 1…, «bc1q» у Bitcoin bc1q…, тег «UQ»/«EQ» у TON.
«7 одинаковых в начале» у TRON — это T и за ней 7 одинаковых. Исключение —
слова из списка: «TRON» в начале адреса TRON — это «TRON…», а не «TTRON…».

Для видеокарты правило превращается в цели движка (targets) — надмножество
совпадений, точную проверку делает matches().
"""
from dataclasses import dataclass
from typing import Callable, Dict, Iterable, List, Optional, Tuple

B58 = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"
BECH32 = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"
B64URL = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
HEX = "0123456789abcdef"

CHARS = {"eth": HEX, "trx": B58, "sol": B58, "btc1": B58, "btc": BECH32, "ton": B64URL}
# Сколько символов в начале адреса есть у всех адресов сети (их правило не видит).
LEAD = {"eth": 2, "trx": 1, "sol": 0, "btc1": 1, "btc": 4, "ton": 2}
LEAD_CHAR = {"trx": "T", "btc1": "1"}

KINDS = ("run", "text", "word", "pair")
WHERES = ("start", "end", "edge", "both", "anywhere")
MAX_RUN = 24
MAX_TEXT = 46
MAX_ENGINE_TARGETS = 256

# Конец адреса на GPU у base58 (TRON, Bitcoin 1…, Solana) — до 10 символов:
# длиннее ищется как «где угодно», точное условие проверяет matches().
MAX_B58_SUFFIX = 10

# Слова EVM пишутся «хакерским» hex: o → 0, i и l → 1, s → 5, t → 7, g → 9, z → 2.
LEET = {**{c: c for c in HEX}, "o": "0", "i": "1", "l": "1", "s": "5", "t": "7", "g": "9", "z": "2"}

# EIP-55 для правил «с учётом регистра» на EVM — ставит bridge.py (web3 есть не всегда).
CHECKSUM: Optional[Callable[[str], str]] = None


def leet(word: str) -> Optional[str]:
    """Слово в hex EVM или None, если какую-то букву так не записать."""
    word = word.lower()
    if not word or not all(c in LEET for c in word):
        return None
    return "".join(LEET[c] for c in word)


@dataclass(frozen=True)
class Rule:
    kind: str
    where: str = "edge"
    n: int = 0
    text: str = ""
    case: bool = False
    text2: str = ""   # у pair — текст в конце

    @property
    def spec(self) -> str:
        if self.kind == "pair":
            return f"pair:{self.text}:{self.text2}" + (":cs" if self.case else "")
        if self.kind == "run":
            return f"run:{self.where}:{self.n}"
        if self.kind == "word":
            return f"word:{self.text}"
        return f"text:{self.where}:{self.text}" + (":cs" if self.case else "")


def parse(spec: str) -> Rule:
    parts = spec.strip().split(":")
    kind = parts[0]
    if kind == "run" and len(parts) == 3 and parts[1] in WHERES:
        n = int(parts[2])
        if not 2 <= n <= MAX_RUN:
            raise ValueError(f"run length must be 2..{MAX_RUN}: {spec}")
        return Rule("run", parts[1], n=n)
    if kind == "word" and len(parts) == 2 and 0 < len(parts[1]) <= MAX_TEXT:
        return Rule("word", "edge", text=parts[1])
    if kind == "pair" and len(parts) in (3, 4) and all(0 < len(x) <= MAX_TEXT for x in parts[1:3]):
        if len(parts) == 4 and parts[3] != "cs":
            raise ValueError(f"bad rule: {spec}")
        return Rule("pair", "both", text=parts[1], text2=parts[2], case=len(parts) == 4)
    if kind == "text" and len(parts) in (3, 4) and parts[1] in WHERES and 0 < len(parts[2]) <= MAX_TEXT:
        if len(parts) == 4 and parts[3] != "cs":
            raise ValueError(f"bad rule: {spec}")
        return Rule("text", parts[1], text=parts[2], case=len(parts) == 4)
    raise ValueError(f"bad rule: {spec}")


# ---------------------------------------------------------------------------
# Проверка адреса
# ---------------------------------------------------------------------------

def body(network: str, address: str, case: bool = True) -> str:
    """Адрес без общего для сети начала. EVM без учёта регистра — hex в нижнем
    регистре, с учётом — EIP-55 (регистр есть только там)."""
    if network == "eth":
        if case and CHECKSUM:
            try:
                return CHECKSUM(address)[2:]
            except Exception:
                pass
        return address[2:].lower()
    rest = address[LEAD.get(network, 0):]
    return rest if case else rest.lower()


def _run_at(text: str, from_end: bool) -> int:
    if not text:
        return 0
    s = text[::-1] if from_end else text
    return len(s) - len(s.lstrip(s[0]))


def longest_run(text: str) -> int:
    best = cur = 0
    prev = None
    for c in text:
        cur = cur + 1 if c == prev else 1
        prev = c
        best = max(best, cur)
    return best


def _where(where: str, at_start: bool, at_end: bool) -> bool:
    if where == "start":
        return at_start
    if where == "end":
        return at_end
    if where == "edge":
        return at_start or at_end
    if where == "both":
        return at_start and at_end
    return False


def _word_parts(network: str, word: str) -> Tuple[Optional[str], Optional[str]]:
    """Слово из списка → (что должно стоять в начале тела, что — в конце);
    None — так не бывает. EVM — hex, bech32 — строчные, остальное — как написано."""
    if network == "eth":
        h = leet(word)
        return h, h
    if network == "btc":
        w = word.lower()
        return w, w
    lead = LEAD_CHAR.get(network)
    if lead and word.startswith(lead):
        # «TRON» в начале TRON — это «T» + «RON»; в конце — слово целиком.
        return (word[1:] or None), word
    return word, word


def _pair_parts(rule: Rule, network: str) -> Tuple[str, str]:
    """Начало и конец pair так, как их сравнивает matches: без «0x» / «bc1q» в начале."""
    start, end = rule.text, rule.text2
    if network == "eth":
        start = start.lower().removeprefix("0x")
        end = end.lower()
    elif network == "btc":
        start = start.lower().removeprefix("bc1q")
        end = end.lower()
    return start, end


def matches(rule: Rule, network: str, address: str) -> bool:
    if rule.kind == "run":
        raw = body(network, address, case=False) if network in ("eth", "btc") else body(network, address)
        if rule.where == "anywhere":
            return longest_run(raw) >= rule.n
        return _where(rule.where, _run_at(raw, False) >= rule.n, _run_at(raw, True) >= rule.n)
    if rule.kind == "word":
        start, end = _word_parts(network, rule.text)
        b = body(network, address, case=network not in ("eth", "btc"))
        return bool((start and b.startswith(start)) or (end and b.endswith(end)))
    case = rule.case and network != "btc"
    b = body(network, address, case=case)
    if rule.kind == "pair":
        start, end = _pair_parts(rule, network)
        if not case:
            start, end = start.lower(), end.lower()
        return b.startswith(start) and b.endswith(end)
    t = rule.text if case else rule.text.lower()
    if network == "btc":
        t = t.removeprefix("bc1q") if rule.where in ("start", "both") else t
    if network == "eth":
        t = t.removeprefix("0x")
    if rule.where == "anywhere":
        return t in b
    return _where(rule.where, b.startswith(t), b.endswith(t))


def matched_part(rule: Rule, network: str, address: str) -> Tuple[str, str]:
    """(где, совпавший кусок адреса) — для подсветки и описания улова."""
    raw = body(network, address, case=True)
    low = raw.lower()
    if rule.kind == "run":
        source = raw.lower() if network in ("eth", "btc") else raw
        s, e = _run_at(source, False), _run_at(source, True)
        return ("start", raw[:s]) if s >= e else ("end", raw[-e:])
    start, end = _word_parts(network, rule.text) if rule.kind == "word" else (rule.text, rule.text)
    for where, part in (("start", start), ("end", end)):
        if not part:
            continue
        p = part.lower()
        if where == "start" and low.startswith(p):
            return where, raw[:len(p)]
        if where == "end" and low.endswith(p):
            return where, raw[-len(p):]
    return "start", ""


def highlight_parts(rule: Rule, network: str, address: str) -> List[str]:
    """Куски адреса, которые сделали его подходящим, — для подсветки в карточке.
    Слово с ведущей T/1 у TRON и Bitcoin 1… — вместе с ней («TRON…»)."""
    lead = LEAD.get(network, 0)
    raw = address[lead:]
    low = raw.lower()
    out: List[str] = []
    if rule.kind == "run":
        source = low if network in ("eth", "btc") else raw
        s, e = _run_at(source, False), _run_at(source, True)
        if rule.where in ("start", "edge", "both") and s >= rule.n:
            out.append(raw[:s])
        if rule.where in ("end", "edge", "both") and e >= rule.n:
            out.append(raw[-e:])
        if rule.where == "anywhere":
            best, at, cur = 0, 0, 0
            for i, c in enumerate(source):
                cur = cur + 1 if i and source[i - 1] == c else 1
                if cur > best:
                    best, at = cur, i - cur + 1
            if best >= rule.n:
                out.append(raw[at:at + best])
        return out
    if rule.kind == "word":
        start, end = _word_parts(network, rule.text)
        if start and low.startswith(start.lower()):
            lead_char = LEAD_CHAR.get(network, "")
            out.append(address[:lead + len(start)] if lead_char and rule.text.startswith(lead_char) else raw[:len(start)])
        if end and low.endswith(end.lower()):
            out.append(raw[-len(end):])
        return out
    if rule.kind == "pair":
        start, end = (x.lower() for x in _pair_parts(rule, network))
        if low.startswith(start) and low.endswith(end):
            out += [raw[:len(start)], raw[-len(end):]]
        return out
    t = rule.text.lower().removeprefix("0x") if network == "eth" else rule.text.lower()
    if network == "btc":
        t = t.removeprefix("bc1q")
    if rule.where == "anywhere":
        i = low.find(t)
        return [raw[i:i + len(t)]] if i >= 0 else []
    if rule.where in ("start", "edge", "both") and low.startswith(t):
        out.append(raw[:len(t)])
    if rule.where in ("end", "edge", "both") and low.endswith(t):
        out.append(raw[-len(t):])
    return out


# ---------------------------------------------------------------------------
# Активные условия поиска
# ---------------------------------------------------------------------------
# Сеть → {спецификация: (описание, предикат)}. Каждый процесс-воркер заполняет
# его сам (install) до начала перебора: macOS запускает их через spawn, и
# состояние родителя туда не попадает.

ACTIVE: Dict[str, Dict[str, Tuple[str, Callable[[str], bool]]]] = {}


def _predicate(rule: Rule, network: str) -> Callable[[str], bool]:
    return lambda address: matches(rule, network, address)


def install(specs_by_net: Dict[str, List[str]], lang: str = "ru") -> None:
    ACTIVE.clear()
    for network, specs in specs_by_net.items():
        table = {}
        for spec in specs:
            rule = parse(spec)
            table[rule.spec] = (describe(rule, lang), _predicate(rule, network))
        ACTIVE[network] = table


def matched_specs(network: str, address: str) -> List[str]:
    return [key for key, (_, pred) in ACTIVE.get(network, {}).items() if pred(address)]


# ---------------------------------------------------------------------------
# Описания (как в приложении: RuleText в Swift)
# ---------------------------------------------------------------------------

_WHERE_RU = {"start": "в начале", "end": "в конце", "edge": "в начале или в конце",
             "both": "в начале и в конце", "anywhere": "подряд"}
_WHERE_EN = {"start": "at the start", "end": "at the end", "edge": "at the start or end",
             "both": "at the start and end", "anywhere": "in a row"}


def describe(rule: Rule, lang: str = "ru") -> str:
    en = lang == "en"
    if rule.kind == "run":
        where = (_WHERE_EN if en else _WHERE_RU)[rule.where]
        return f"{rule.n} same chars {where}" if en else f"{rule.n} одинаковых {where}"
    if rule.kind == "word":
        return f"Word «{rule.text}»" if en else f"Слово «{rule.text}»"
    if rule.kind == "pair":
        a, b = f"«{rule.text}»", f"«{rule.text2}»"
        case = " [Aa]" if rule.case else ""
        return (f"{a} at the start and {b} at the end" if en else f"{a} в начале и {b} в конце") + case
    t = f"«{rule.text}»"
    case = (" [Aa]" if rule.case else "")
    if rule.where == "start":
        return (f"Starts with {t}" if en else f"Начало {t}") + case
    if rule.where == "end":
        return (f"Ends with {t}" if en else f"Конец {t}") + case
    if rule.where == "anywhere":
        return (f"Contains {t}" if en else f"Содержит {t}") + case
    where = (_WHERE_EN if en else _WHERE_RU)[rule.where]
    return f"{t} {where}{case}"


# ---------------------------------------------------------------------------
# Цели для видеокарты
# ---------------------------------------------------------------------------

def _spellings(text: str, chars: str, case: bool) -> Optional[List[str]]:
    """Написания текста, допустимые в алфавите; [] — ни одного, None — слишком много."""
    if case:
        return [text] if all(c in chars for c in text) else []
    out = [""]
    for c in text:
        options = sorted({x for x in (c.lower(), c.upper()) if x in chars})
        if not options:
            return []
        out = [v + o for v in out for o in options]
        if len(out) > MAX_ENGINE_TARGETS:
            return None
    return out


# Все адреса TRON лежат между этими строками (base58 от 0x41 ++ 20 байт ++ контрольная сумма).
_TRON_MIN = "T9yD14Nj9j7xAB4dbGeiX9h8unkKDDv9ZR"
_TRON_MAX = "TZJozAg1ruapycCicgz31GxvYJ1FvTVysk"


def tron_prefix_possible(prefix: str) -> bool:
    """Бывает ли адрес TRON с таким началом (строки base58 одной длины
    сравниваются как числа: алфавит идёт в порядке ASCII)."""
    if len(prefix) > 34:
        return False
    fill = 34 - len(prefix)
    return prefix + "z" * fill >= _TRON_MIN and prefix + "1" * fill <= _TRON_MAX


class _Targets:
    """Набор целей одной сети: «начало:конец» и «где угодно» — в движке это
    разные списки, у каждого свой предел."""

    def __init__(self) -> None:
        self.anchored: List[str] = []
        self.contains: List[str] = []

    def add(self, target: str) -> None:
        (self.contains if target[:1] in "*?=" else self.anchored).append(target)

    def result(self) -> Optional[List[str]]:
        anchored, contains = prune(self.anchored), sorted(set(self.contains))
        if len(anchored) > MAX_ENGINE_TARGETS or len(contains) > MAX_ENGINE_TARGETS:
            return None
        return anchored + contains


def prune(targets: List[str]) -> List[str]:
    """Убирает цели «начало:конец», покрытые более общими: «aaaaaa:» покрывает
    «aaaaaaaaaa:», «:pump» — «abc:pump»."""
    pairs = [(t, *t.split(":", 1)) for t in set(targets)]
    out = []
    for t, pre, suf in sorted(pairs):
        if any(o != t and pre.startswith(op) and suf.endswith(os_) for o, op, os_ in pairs):
            continue
        out.append(t)
    return out


def _hex_targets(rule: Rule, out: _Targets) -> bool:
    """EVM: hex в нижнем регистре (регистр EIP-55 проверяет matches)."""
    if rule.kind == "run":
        n = rule.n
        if rule.where in ("start", "edge", "both"):
            for c in HEX:
                out.add(f"{c * n}:")
        if rule.where in ("end", "edge"):
            for c in HEX:
                out.add(f":{c * n}")
        if rule.where == "anywhere":
            out.add(f"={n}")   # серия где угодно — одна цель, ядро считает её само
        return True
    if rule.kind == "word":
        h = leet(rule.text)
        if not h or len(h) > 40:
            return False
        out.add(f"{h}:")
        out.add(f":{h}")
        return True
    if rule.kind == "pair":
        start, end = _pair_parts(rule, "eth")
        if any(c not in HEX for c in start + end) or len(start) + len(end) > 40:
            return False
        out.add(f"{start}:{end}")
        return True
    t = rule.text.lower().removeprefix("0x")
    if not t or len(t) > 40 or any(c not in HEX for c in t):
        return False
    if rule.where in ("start", "edge"):
        out.add(f"{t}:")
    if rule.where in ("end", "edge"):
        out.add(f":{t}")
    if rule.where == "both":
        out.add(f"{t}:{t}")
    if rule.where == "anywhere":
        out.add(f"*{t}")
    return True


def _bech32_targets(rule: Rule, out: _Targets) -> bool:
    """bc1q…: символы после «bc1q», только «начало:» / «:конец» / «*где угодно»."""
    if rule.kind == "run":
        n = rule.n
        if rule.where in ("start", "edge", "both"):
            for c in BECH32:
                out.add(f"{c * n}:")
        if rule.where in ("end", "edge"):
            for c in BECH32:
                out.add(f":{c * n}")
        if rule.where == "anywhere":
            out.add(f"={n}")
        return True
    if rule.kind == "pair":
        # У bc1q цель — либо начало, либо конец: берём более длинную часть
        # (надмножество, второе проверит matches).
        start, end = _pair_parts(rule, "btc")
        if any(c not in BECH32 for c in start + end) or len(start) > 32 or len(end) > 38:
            return False
        out.add(f"{start}:" if len(start) >= len(end) else f":{end}")
        return True
    t = rule.text.lower()
    if rule.kind == "text" and rule.where in ("start", "both"):
        t = t.removeprefix("bc1q")
    if not t or any(c not in BECH32 for c in t) or len(t) > 38:
        return False
    where = "edge" if rule.kind == "word" else rule.where
    if where in ("start", "edge", "both") and len(t) <= 32:
        out.add(f"{t}:")
    elif where in ("start", "both"):
        return False
    if where in ("end", "edge"):
        out.add(f":{t}")
    if where == "anywhere":
        out.add(f"*{t}")
    return True


def _b58_targets(rule: Rule, network: str, out: _Targets, fold: bool) -> bool:
    """TRON, Bitcoin 1… (начало цели — с ведущей T / 1) и Solana. fold — текст
    без учёта регистра искать одной целью «?текст» (где угодно), а не всеми
    написаниями: так меньше целей, остальное отсеет matches()."""
    lead = LEAD_CHAR.get(network, "")
    max_prefix = 44 if network == "sol" else 34

    def start_ok(v: str) -> bool:
        if network == "sol":
            return not v.startswith("1")   # «1» в начале — нулевой байт ключа, GPU так не ищет
        if network == "trx":
            return tron_prefix_possible(lead + v)
        return len(lead + v) <= max_prefix

    def end_target(v: str) -> str:
        return f":{v}" if len(v) <= MAX_B58_SUFFIX else f"*{v}"

    if rule.kind == "run":
        n = rule.n
        if rule.where in ("start", "edge", "both"):
            for c in B58:
                if start_ok(c * n):
                    out.add(f"{lead}{c * n}:")
        if rule.where in ("end", "edge"):
            for c in B58:
                out.add(end_target(c * n))
        if rule.where == "anywhere":
            if network == "sol":
                for c in B58:
                    out.add(f"*{c * n}")
            else:
                out.add(f"={n}")
        return True

    if rule.kind == "word":
        start, end = _word_parts(network, rule.text)
        if end is None or any(c not in B58 for c in end):
            return False
        if start and start_ok(start):
            out.add(f"{lead}{start}:")
        out.add(end_target(end))
        return True

    if rule.kind == "pair":
        starts = _spellings(rule.text, B58, rule.case)
        ends = _spellings(rule.text2, B58, rule.case)
        if starts is None or ends is None:
            return False
        starts = [v for v in starts if start_ok(v)]
        if not starts or not ends:
            return True   # так не бывает — целей нет
        if len(starts) * len(ends) <= 64 and all(len(v) <= MAX_B58_SUFFIX for v in ends):
            for a in starts:
                for b in ends:
                    out.add(f"{lead}{a}:{b}")
        else:
            for a in starts:
                out.add(f"{lead}{a}:")   # надмножество: конец проверит matches()
        return True

    text = rule.text
    if not rule.case and (fold or rule.where == "anywhere"):
        if not all(any(x in B58 for x in (c.lower(), c.upper())) for c in text) or len(text) > max_prefix:
            return False
        out.add(f"?{text.lower()}")
        return True
    variants = _spellings(text, B58, rule.case)
    if variants is None:
        return False
    if not variants:
        return True   # ни одного написания — правило в этой сети не встречается
    for v in variants:
        if rule.where == "anywhere":
            out.add(f"*{v}")
        if rule.where in ("start", "edge") and start_ok(v):
            out.add(f"{lead}{v}:")
        if rule.where in ("end", "edge"):
            out.add(end_target(v))
    if rule.where == "both":
        starts = [v for v in variants if start_ok(v)]
        if len(starts) * len(variants) <= 64 and all(len(v) <= MAX_B58_SUFFIX for v in variants):
            for a in starts:
                for b in variants:
                    out.add(f"{lead}{a}:{b}")
        else:
            for a in starts:
                out.add(f"{lead}{a}:")   # надмножество: конец проверит matches()
    return True


def targets(network: str, rules: Iterable[Rule]) -> Optional[List[str]]:
    """Цели движка metalvanity-evm для сети: «начало:конец», «*где угодно»,
    «?где угодно без учёта регистра», «=N» — N одинаковых подряд где угодно
    (кроме Solana). None — правила так не выразить (или целей
    больше, чем принимает движок), сеть ищется на процессоре."""
    rules = list(rules)
    if network not in ("eth", "trx", "sol", "btc1", "btc") or not rules:
        return None
    # Сначала — точные цели; не вышло (слишком много написаний без учёта
    # регистра) — текст без учёта регистра одной целью «?текст».
    for fold in (False, True):
        out = _Targets()
        ok = True
        for rule in rules:
            if network == "eth":
                ok = _hex_targets(rule, out)
            elif network == "btc":
                ok = _bech32_targets(rule, out)
            else:
                ok = _b58_targets(rule, network, out, fold)
            if not ok:
                break
        result = out.result() if ok else None
        if result:
            return result
        if network in ("eth", "btc"):
            break
    return None


def engine_flag(network: str) -> str:
    return {"eth": "--target", "trx": "--tron-target", "btc1": "--btc-target",
            "btc": "--bech32-target", "sol": "--sol-target"}[network]


# ---------------------------------------------------------------------------
# Шаблоны: условия поиска и слова, свои у каждой сети
# ---------------------------------------------------------------------------

# Условия подобраны под скорость видеокарты (M4): от секунд до часов. «10
# одинаковых» у base58 — годы, поэтому у TRON и Bitcoin свои длины.
TEMPLATES: Dict[str, List[str]] = {
    "eth": ["run:edge:9", "run:start:10", "run:end:10", "text:both:dead", "run:edge:11"],
    "trx": ["run:edge:6", "run:start:7", "run:end:7", "run:edge:7", "run:edge:8"],
    "sol": ["run:edge:6", "run:start:6", "run:end:6", "text:end:pump:cs", "text:start:solana", "run:edge:7"],
    "btc": ["run:edge:7", "run:start:8", "run:end:8", "run:edge:8", "run:edge:9"],
    "btc1": ["run:edge:6", "run:start:7", "run:end:7", "run:edge:7", "run:edge:8"],
    "ton": ["run:start:4", "run:end:4", "run:edge:5", "run:anywhere:6"],
}

# Популярные слова — для условия «Слова из списка». Пишутся так, как должны
# выглядеть в адресе: у base58/base64 регистр важен, EVM — «хакерский» hex.
WORDS: Dict[str, List[str]] = {
    "eth": ["deadbeef", "cafebabe", "deadcode", "badcoffee", "feedface", "decafbad",
            "scalable", "baseball", "seafood", "bootable", "faceless", "coffeecafe"],
    "trx": ["Satoshi", "Bitcoin", "Tether", "Binance", "Justin", "Dragon",
            "Rocket", "Diamond", "Crypto", "Jackpot", "Fortune", "Winner"],
    "sol": ["Phantom", "Jupiter", "Raydium", "Degen", "Wagmi", "Moonshot",
            "Diamond", "Satoshi", "Bitcoin", "Crypto", "Rocket"],
    "btc": ["cypherpunk", "satsstack", "hashrate", "kraken", "wealth", "heaven",
            "nuclear", "thunder"],
    "btc1": ["Satoshi", "Bitcoin", "Nakamoto", "Genesis", "Crypto", "Freedom",
             "Lambo"],
    "ton": ["Durov", "Pavel", "Toncoin", "Notcoin", "Telegram", "Gram", "Wallet",
            "Crypto", "Dogs", "TON"],
}


def word_possible(network: str, word: str) -> bool:
    start, end = _word_parts(network, word)
    if end is None:
        return False
    chars = CHARS[network]
    return all(c in chars for c in end)


# ---------------------------------------------------------------------------
# Побочный улов
# ---------------------------------------------------------------------------
# Серия на краю и слова в начале или в конце. У EVM и Solana улов ловит само
# ядро (--bycatch-run / --bycatch-word), у TRON и Bitcoin — дополнительные цели
# движка. Словари и настройки по умолчанию — в bycatch.py.


@dataclass
class Bycatch:
    """Улов одной сети: серия от run символов на краю (0 — без серий) и слова."""
    network: str
    run: int = 0
    words: Tuple[str, ...] = ()

    def rules(self) -> List[Rule]:
        out = [Rule("run", "edge", n=self.run)] if self.run >= 2 else []
        return out + [bycatch_rule(self.network, w) for w in self.words]


def bycatch_rule(network: str, word: str) -> Rule:
    """Слово улова как правило: у Solana — без учёта регистра (так ловит ядро)."""
    if network == "sol":
        return Rule("text", "edge", text=word, case=False)
    return Rule("word", "edge", text=word)


def classify(network: str, address: str, config: Bycatch) -> Optional[dict]:
    """Чем красив адрес по настройкам улова, или None. Из нескольких причин —
    самая редкая. rarity_1_in — шанс именно этого вида у случайного адреса."""
    alphabet = len(CHARS[network])
    options = []
    raw = body(network, address, case=network not in ("eth", "btc"))
    if config.run >= 2:
        for where, from_end in (("start", False), ("end", True)):
            run = _run_at(raw, from_end)
            if run >= config.run:
                text = raw[-run:] if from_end else raw[:run]
                options.append({"kind": "run", "where": where, "text": text, "word": None, "length": run,
                                "rarity_1_in": alphabet ** (run - 1)})
    for word in config.words:
        rule = bycatch_rule(network, word)
        if not matches(rule, network, address):
            continue
        where, text = matched_part(rule, network, address)
        if not text:
            continue
        options.append({"kind": "word", "where": where, "text": text, "word": word, "length": len(text),
                        "rarity_1_in": alphabet ** len(text)})
    if not options:
        return None
    return max(options, key=lambda o: o["rarity_1_in"])


def describe_bycatch(info: dict, lang: str = "ru") -> str:
    where_ru = {"start": "в начале", "end": "в конце"}[info["where"]]
    where_en = {"start": "at the start", "end": "at the end"}[info["where"]]
    if info["kind"] == "run":
        n, ch = info["length"], info["text"][0]
        return f"{n} × «{ch}» {where_en if lang == 'en' else where_ru}"
    word = info["word"] or info["text"]
    return f"«{word}» {where_en if lang == 'en' else where_ru}"
