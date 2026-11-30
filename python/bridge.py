"""
JSON-мост между генератором (main.py) и внешним UI (VanityForge.app).

Переиспользует воркеры и утилиты из main.py как есть — не меняет
алгоритмы поиска/паттерны. Единственная разница: вместо print в терминал
эмитит построчный JSON (JSON Lines) в stdout и слушает stdin на команду
остановки {"cmd": "stop"}.

Использование:
    python3 python/bridge.py <networks> <preset>
    python3 python/bridge.py <networks> <preset> --fake-found <interval_seconds>
"""
import asyncio
import ctypes
import json
import math
import multiprocessing as mp
import os
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
from collections import deque
from datetime import datetime
from multiprocessing import Queue, Value
from typing import List, Optional, Tuple

import avatar
import btc
import bycatch
import create2
import engines
import main as core
import splitkey
import tonsub
import patterns
from eth import ETH
from main import cpu_worker, save_result
from networks import NETWORKS
from patterns import NETWORK_PRESETS, PRESET_DESC_EN, PRESETS, contains_word, _body

STATS_UPDATE_INTERVAL = 1.0
# Скорость считается по скользящему окну (не по мгновенной дельте): апстрим
# отдаёт прогресс рывками, окно в несколько тиков сглаживает
# это естественным образом, без искусственной задержки отклика на реальный тренд.
SPEED_WINDOW_TICKS = 6

CUSTOM_KEY = "_custom"
# Поиск по аватарке blockies (avatar.py) — пресет только для EVM.
AVATAR_KEY = "_avatar"
# Побочный улов (bycatch.py) — не условие поиска, а отдельная лента находок.
BYCATCH_KEY = "bycatch"
BYCATCH_SEQ_BASE = 1_000_000
# Потолок находок, для которых пишем файл/эмитим детальное событие/дёргаем
# баланс за один запуск — защита от слишком "широких" паттернов (короткий
# префикс и т.п.), которые иначе заваливают диск и UI тысячами находок в
# секунду. found_count при этом продолжает расти точно, просто без деталей.
MAX_DETAILED_FINDS = 300
# Подкошельки TON: у одного ключа под шаблон подходят сотни номеров, а нужен
# один — показываем первые, остальные только считаем (в stopped — сколько всего).
MAX_TONSUB_FINDS = 20


def emit(obj: dict) -> None:
    print(json.dumps(obj, ensure_ascii=False), flush=True)


def stdin_listener(stop_event) -> None:
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            cmd = json.loads(line)
        except json.JSONDecodeError:
            continue
        if cmd.get("cmd") == "stop":
            stop_event.set()
            break
    # stdin закрылся — значит, приложение ушло (закрыли, упало, убили).
    # Без этого воркеры и ethvanity продолжали бы жечь CPU сиротами, а
    # находки было бы некому показать.
    stop_event.set()


def apply_language(lang: str) -> None:
    """Переписывает описания встроенных пресетов на нужный язык — один раз
    на процесс, до первого чтения NETWORK_PRESETS/PRESETS. Предикаты (вторые
    элементы кортежей) от языка не зависят и не трогаются."""
    if lang != "en":
        return
    seen = set()
    for presets in NETWORK_PRESETS.values():
        if id(presets) in seen:
            continue
        seen.add(id(presets))
        for key, (desc, pred) in list(presets.items()):
            presets[key] = (PRESET_DESC_EN.get(key, desc), pred)


def preset_description(preset_key: str, networks: List[str], lang: str = "ru") -> str:
    for net in networks:
        presets = NETWORK_PRESETS.get(net, PRESETS)
        if preset_key in presets:
            return presets[preset_key][0]
    return "Custom condition" if lang == "en" else "Пользовательское условие"


_CUSTOM_MODE_LABELS = {"prefix": "начало", "suffix": "конец", "contains": "содержит"}
_CUSTOM_MODE_LABELS_EN = {"prefix": "starts with", "suffix": "ends with", "contains": "contains"}


def make_custom_predicate(pattern: str, mode: str, case_sensitive: bool = False):
    """Предикат для введённого пользователем паттерна.

    Один и тот же предикат ставится во ВСЕ сети сразу (sol/eth/trx делят один
    физический словарь NETWORK_PRESETS — см. install_custom_preset), поэтому
    сеть внутри него определяется по самому адресу (0x-префикс = ETH), а не
    передаётся параметром. Для ETH с учётом регистра сравниваем не сырой
    адрес (он всегда в нижнем регистре при генерации), а его EIP-55
    checksum-представление — только там регистр вообще что-то значит.
    """
    def check(addr: str) -> bool:
        if case_sensitive:
            if addr.startswith("0x") and core._TO_CHECKSUM:
                try:
                    body = core._TO_CHECKSUM(addr)[2:]
                except Exception:
                    body = _body(addr)
            else:
                body = _body(addr)
            p = pattern
        else:
            body = _body(addr).lower()
            p = pattern.lower()

        if mode == "suffix":
            return body.endswith(p)
        if mode == "contains":
            return p in body
        return body.startswith(p)

    return check


def install_custom_preset(pattern: str, mode: str, case_sensitive: bool = False, lang: str = "ru") -> None:
    """Регистрирует пользовательский паттерн под ключом CUSTOM_KEY во всех
    словарях NETWORK_PRESETS — дальше cpu_worker и движки подхватывают
    его как обычный пресет, без единой правки в main.py."""
    predicate = make_custom_predicate(pattern, mode, case_sensitive=case_sensitive)
    case_note = " [Aa]" if case_sensitive else ""
    if lang == "en":
        label = _CUSTOM_MODE_LABELS_EN.get(mode, mode)
        desc = f'Custom pattern: "{pattern}" ({label}){case_note}'
    else:
        label = _CUSTOM_MODE_LABELS.get(mode, mode)
        desc = f'Свой паттерн: "{pattern}" ({label}){case_note}'
    seen = set()
    for presets in NETWORK_PRESETS.values():
        if id(presets) in seen:
            continue
        seen.add(id(presets))
        presets[CUSTOM_KEY] = (desc, predicate)


def install_avatar_preset(spec: "avatar.AvatarSpec", lang: str = "ru") -> None:
    """Аватарка как пресет AVATAR_KEY: словарь пресетов у сетей общий, поэтому
    предикат сам отбрасывает не-EVM адреса (AvatarSpec.matches ждёт 0x…)."""
    seen = set()
    for presets in NETWORK_PRESETS.values():
        if id(presets) in seen:
            continue
        seen.add(id(presets))
        presets[AVATAR_KEY] = (spec.describe(lang), spec.matches)


def install_word_list(words: List[str]) -> None:
    """Подменяет patterns.SEARCH_WORDS на выбор пользователя (чекбоксы +
    свои слова в UI). Мутирует атрибут модуля, а не локальную привязку —
    предикат пресета "word" в patterns.py и все места в этом файле читают
    его через `patterns.SEARCH_WORDS`, так что подмена видна сразу везде,
    где к ней обращаются по имени модуля."""
    patterns.SEARCH_WORDS = tuple(w for w in words if w)


# Баланс ETH-адреса — запрос к публичным RPC-узлам, то есть адрес уходит третьим
# лицам. Поэтому только по явной просьбе: приложение запускает
# `bridge.py --balance <адрес>` по кнопке на карточке, а не на каждую находку
# (на широких паттернах это были бы сотни запросов).
def fetch_balance_and_emit(seq: int, address: str) -> None:
    try:
        balances = asyncio.run(ETH().get_all_balances(address))
    except Exception:
        balances = None
    emit({
        "type": "balance",
        "seq": seq,
        "address": address,
        "balances": balances,
    })


def build_found_event(seq: int, network_name: str, address: str, private_key: str,
                       matched: List[str], is_fake: bool = False) -> dict:
    network_presets = NETWORK_PRESETS.get(network_name, PRESETS)
    matched_desc = [network_presets[n][0] for n in matched if n in network_presets]
    conditions_str = "; ".join(matched_desc)

    found_words = []
    if "word" in matched:
        found_words = [w for w in patterns.SEARCH_WORDS if contains_word(address, w, case_sensitive=False)]

    checksum_address = None
    if network_name == "eth" and core._TO_CHECKSUM:
        try:
            checksum = core._TO_CHECKSUM(address)
            checksum_address = checksum if checksum != address else None
        except Exception:
            checksum_address = None

    # Фейковые находки (--fake-found) не проверены на реальное совпадение паттерна —
    # пишем их в отдельную поддиректорию, чтобы не засорять настоящую историю results/.
    original_results_dir = core.RESULTS_DIR
    if is_fake:
        core.RESULTS_DIR = original_results_dir / "_fake_debug"
    try:
        filepath = save_result(network_name, address, private_key, matched, conditions_str)
    finally:
        core.RESULTS_DIR = original_results_dir

    return {
        "type": "found",
        "seq": seq,
        "network": network_name,
        "network_full": NETWORKS[network_name].name(),
        "address": address,
        "checksum_address": checksum_address,
        "private_key": private_key,
        "matched": matched,
        "matched_desc": matched_desc,
        "conditions_str": conditions_str,
        "found_words": found_words,
        "filepath": filepath,
        "found_at": datetime.now().isoformat(timespec="seconds"),
    }


def build_split_event(seq: int, network_name: str, address: str, tweak: str,
                      matched: List[str], client_pub: str) -> dict:
    """Находка split-key: вместо приватного ключа — добавка k для заказчика."""
    network_presets = NETWORK_PRESETS.get(network_name, PRESETS)
    matched_desc = [network_presets[n][0] for n in matched if n in network_presets]
    conditions_str = "; ".join(matched_desc)
    folder = matched[0] if len(matched) == 1 else "combo"
    filepath = splitkey.save_result(core.RESULTS_DIR, network_name, address, tweak, client_pub,
                                    folder, conditions_str)
    checksum = None
    if network_name == "eth" and core._TO_CHECKSUM:
        try:
            checksum = core._TO_CHECKSUM(address)
        except Exception:
            checksum = None
    return {
        "type": "found",
        "seq": seq,
        "network": network_name,
        "network_full": NETWORKS[network_name].name(),
        "address": address,
        "checksum_address": checksum,
        "private_key": "",
        "matched": matched,
        "matched_desc": matched_desc,
        "conditions_str": conditions_str,
        "found_words": [],
        "filepath": filepath,
        "found_at": datetime.now().isoformat(timespec="seconds"),
        "tweak": tweak,
        "client_pubkey": client_pub,
    }


def build_bycatch_event(seq: int, address: str, private_key: str, info: dict, lang: str = "ru",
                        network: str = "eth") -> dict:
    """Побочный улов: адрес не подходит под цель, но красив сам по себе."""
    desc = bycatch.describe(info, lang)
    filepath = save_result(network, address, private_key, [BYCATCH_KEY], desc)
    checksum = None
    if network == "eth" and core._TO_CHECKSUM:
        try:
            checksum = core._TO_CHECKSUM(address)
        except Exception:
            checksum = None
    return {
        "type": "found",
        "seq": seq,
        "network": network,
        "network_full": NETWORKS[network].name(),
        "address": address,
        "checksum_address": checksum if checksum != address else None,
        "private_key": private_key,
        "matched": [BYCATCH_KEY],
        "matched_desc": [desc],
        "conditions_str": desc,
        "found_words": [],
        "filepath": filepath,
        "found_at": datetime.now().isoformat(timespec="seconds"),
        "bycatch": {**info, "desc": desc},
    }


def cpu_worker_with_custom(network_name: str, preset_key: str, result_queue: "mp.Queue",
                            stats_counter, worker_id: int,
                            custom_pattern: Optional[Tuple[str, str, bool]] = None,
                            words: Optional[List[str]] = None,
                            avatar_spec: Optional[str] = None) -> None:
    """Обёртка над cpu_worker для mp.Process-воркеров.

    macOS использует multiprocessing 'spawn': каждый дочерний процесс —
    свежий интерпретатор, заново импортирующий patterns.py, поэтому
    install_custom_preset()/install_word_list(), вызванные в родителе, туда
    не долетают. Устанавливаем их здесь же, внутри воркера, до cpu_worker.
    """
    if custom_pattern:
        pattern, mode, case_sensitive = custom_pattern
        install_custom_preset(pattern, mode, case_sensitive=case_sensitive)
    if words is not None:
        install_word_list(words)
    if avatar_spec:
        install_avatar_preset(avatar.AvatarSpec.parse(avatar_spec))
    cpu_worker(network_name, preset_key, result_queue, stats_counter, worker_id)


def find_ethvanity() -> Optional[str]:
    """ethvanity — Rust-движок кошельков EVM на CPU (engines/ethvanity)."""
    return engines.find("ethvanity")


def ethvanity_worker(
    binary_path: str,
    preset_key: str,
    result_queue: "mp.Queue",
    stats_counter,
    stop_event,
    targets: List[str],
    worker_override: Optional[int] = None,
    split_key: Optional[str] = None,
) -> None:
    """Встроенный ethvanity (Rust, CPU): построчный JSON на выходе. Цели —
    «начало:конец» в hex, как у GPU-движка (см. eth_hex_targets)."""
    threads = worker_override or (os.cpu_count() or 4)

    cmd = [binary_path, "--threads", str(threads)]
    if split_key:
        cmd += ["--split-key", split_key]
    for target in targets:
        cmd += ["--target", target]

    _pump_eth_engine(cmd, preset_key, result_queue, stats_counter, stop_event, split_key=split_key)


def _engine_address(network: str, key_hex: str, split_key: Optional[str]) -> Optional[str]:
    """Адрес, который даёт ключ из находки движка, пересчитанный независимо
    (coincurve). В split-key вместо ключа приходит добавка k — адрес тогда у
    точки P_заказчика + k·G."""
    try:
        import coincurve
        if split_key:
            point = coincurve.PublicKey.combine_keys([
                splitkey.parse_public_key(split_key),
                coincurve.PublicKey.from_secret(bytes.fromhex(key_hex)),
            ])
        else:
            point = coincurve.PrivateKey(bytes.fromhex(key_hex)).public_key
        return splitkey.address_for(network, point)
    except Exception:
        return None


def _sol_keypair(seed_hex: str):
    """Keypair Solana из seed (hex) — пересчитан независимо от движка (solders)."""
    try:
        from solders.keypair import Keypair
        return Keypair.from_seed(bytes.fromhex(seed_hex))
    except Exception:
        return None


def _pump_eth_engine(cmd: List[str], preset_key: str, result_queue: "mp.Queue", stats_counter, stop_event,
                     split_key: Optional[str] = None) -> None:
    """Запускает ETH-движок с построчным JSON (ethvanity / metalvanity-evm) и
    перекачивает его события: stats — в общий счётчик, found — в очередь, если
    адрес проходит Python-предикат выбранного пресета. Ключ находки независимо
    пересчитывается в адрес (coincurve): кошелёк с неверным ключом хуже, чем
    никакого. GPU-движок присылает и TRON-находки (поле network)."""
    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, bufsize=1)

    def _kill_on_stop() -> None:
        stop_event.wait()
        proc.kill()

    threading.Thread(target=_kill_on_stop, daemon=True).start()

    last_checked = 0

    for line in iter(proc.stdout.readline, ""):
        if not line:
            break
        try:
            payload = json.loads(line)
        except json.JSONDecodeError:
            continue

        event_type = payload.get("type")
        if event_type == "stats":
            checked = payload.get("checked", 0)
            delta = checked - last_checked
            if delta > 0:
                with stats_counter.get_lock():
                    stats_counter.value += delta
                last_checked = checked
        elif event_type == "found":
            network = str(payload.get("network", "eth"))
            address = str(payload.get("address", ""))
            if network == "eth":
                address = address.lower()
            private_key = str(payload.get("private_key", ""))
            if network == "sol":
                # Solana: движок присылает 32-байтный seed; кошельки ждут base58
                # от seed ++ публичный ключ — так же, как SolanaGenerator.
                keypair = _sol_keypair(private_key)
                if keypair is None or str(keypair.pubkey()) != address:
                    emit({"type": "error", "message": f"engine returned a wrong key for {address}", "fatal": False})
                    continue
                private_key = str(keypair)
            elif _engine_address(network, private_key, split_key) != address:
                emit({"type": "error", "message": f"engine returned a wrong key for {address}", "fatal": False})
                continue
            if network in btc.NETWORKS and not split_key:
                private_key = btc.wif(bytes.fromhex(private_key))
            if payload.get("bycatch"):
                info = bycatch.classify_for(network, address)
                if info:
                    result_queue.put((network, address, private_key, [BYCATCH_KEY], info))
                continue
            presets = NETWORK_PRESETS.get(network, PRESETS)
            matched = [
                name for name, (_, pred) in presets.items()
                if name != "all" and pred(address)
            ]
            if matched and (preset_key == "all" or preset_key in matched):
                result_queue.put((network, address, private_key, matched, 0))
        elif event_type == "error":
            emit({"type": "error", "message": str(payload.get("message", "engine error")), "fatal": False})

    proc.kill()


def find_gpu_eth() -> Optional[str]:
    """metalvanity-evm — перебор кошельков EVM и TRON на видеокарте (engines/metalvanity-evm)."""
    return engines.find("metalvanity-evm")


def eth_hex_targets(preset_key: str, custom_pattern: Optional[Tuple[str, str, bool]],
                    allow_contains: bool = False) -> Optional[List[str]]:
    """Цели для ETH-движков (GPU и ethvanity) в виде "начало:конец" (hex) — ровно
    под выбранный пресет, включая условия на конец адреса. None — условие так не
    выразить (не-hex; подстрока — только для GPU, allow_contains: цель «*abc»),
    нужен перебор на Python.
    Цели — надмножество: регистр (EIP-55) и остальное проверяет предикат."""
    hex_re = re.compile(r"[0-9a-f]+")
    if preset_key == CUSTOM_KEY:
        if not custom_pattern:
            return None
        pattern, mode, _ = custom_pattern
        pattern = pattern.lower()
        if not hex_re.fullmatch(pattern) or len(pattern) > 40:
            return None
        if mode == "contains":
            return [f"*{pattern}"] if allow_contains else None
        return [f"{pattern}:"] if mode == "prefix" else [f":{pattern}"]

    same = [h * 10 for h in "0123456789abcdef"]
    words = sorted({w.lower() for w in patterns.SEARCH_WORDS if hex_re.fullmatch(w.lower()) and len(w) <= 40})
    by_preset = {
        "prefix10": [f"{x}:" for x in same],
        "suffix10": [f":{x}" for x in same],
        "deadprefixsuffix": ["dead:dead"],
        "word": [f"{w}:" for w in words] + [f":{w}" for w in words],
    }
    if preset_key == "all":
        targets = sorted({t for group in by_preset.values() for t in group})
    else:
        targets = by_preset.get(preset_key)
    return targets or None


MAX_ENGINE_TARGETS = 256


def _case_variants(pattern: str, chars: set) -> Optional[List[str]]:
    """Все написания pattern без учёта регистра, допустимые в алфавите;
    None — вариантов больше, чем движок принимает целей."""
    variants = [""]
    for c in pattern:
        options = sorted({x for x in (c.lower(), c.upper()) if x in chars})
        variants = [v + o for v in variants for o in options]
        if len(variants) > MAX_ENGINE_TARGETS:
            return None
    return variants


def tron_targets(preset_key: str, custom_pattern: Optional[Tuple[str, str, bool]],
                 lead: str = "T") -> Optional[List[str]]:
    """Цели для GPU-движка на TRON: "начало:конец" в base58. Адрес TRON всегда
    начинается с T (и предикаты смотрят на строку целиком, с T), конец на GPU —
    до 10 символов, «*abc» — подстрока где угодно, «?abc» — она же без учёта
    регистра. None — условие так не выразить, TRON ищется на CPU.
    lead="1" — то же для Bitcoin 1… (Base58Check с версией 0x00): там пресеты
    смотрят на адрес после ведущей «1» (patterns.PRESETS_BTC_LEGACY)."""
    chars = ALPHABET_CHARS["trx"]
    valid = lambda s: bool(s) and all(c in chars for c in s)
    if preset_key == CUSTOM_KEY:
        if not custom_pattern:
            return None
        pattern, mode, case_sensitive = custom_pattern
        if mode not in ("prefix", "suffix", "contains"):
            return None
        if mode == "contains" and not case_sensitive:
            # Без учёта регистра GPU сравнивает классы символов (A и a — один),
            # одной целью вместо 2^n написаний.
            folded = all(any(x in chars for x in (c.lower(), c.upper())) for c in pattern)
            return [f"?{pattern.lower()}"] if folded and len(pattern) <= 34 else None
        variants = [pattern] if case_sensitive else _case_variants(pattern, chars)
        if variants is None:
            return None
        variants = [v for v in variants if valid(v)]
        if mode == "prefix":
            targets = [f"{v}:" for v in variants if v.startswith(lead) and len(v) <= 34]
        elif mode == "contains":
            targets = [f"*{v}" for v in variants if len(v) <= 34]
        else:
            if any(len(v) > 10 for v in variants):
                return None
            targets = [f":{v}" for v in variants]
        return targets if 0 < len(targets) <= MAX_ENGINE_TARGETS else None

    words = [w for w in patterns.SEARCH_WORDS if valid(w)]
    if preset_key in ("word", "all") and any(len(w) > 10 for w in words):
        return None
    alphabet = "".join(sorted(chars))
    if lead == "1":
        by_preset = {
            "prefix10": [f"1{c * 10}:" for c in alphabet],
            "suffix10": [f":{c * 10}" for c in alphabet],
            "word": [f"1{w}:" for w in words if len(w) <= 33] + [f":{w}" for w in words],
            "deadprefixsuffix": ["1dead:dead"],
            "edge7": [f"1{c * 7}:" for c in alphabet] + [f":{c * 7}" for c in alphabet],
        }
    else:
        by_preset = {
            "prefix10": ["TTTTTTTTTT:"],
            "suffix10": [f":{c * 10}" for c in alphabet],
            "word": [f"{w}:" for w in words if w.startswith("T")] + [f":{w}" for w in words],
            "deadprefixsuffix": [],  # адрес TRON начинается с T — «dead» в начале невозможен
        }
    if preset_key == "all":
        targets = _prune_targets([t for group in by_preset.values() for t in group])
    else:
        targets = by_preset.get(preset_key) or []
    return targets if 0 < len(targets) <= MAX_ENGINE_TARGETS else None


def bech32_targets(preset_key: str, custom_pattern: Optional[Tuple[str, str, bool]]) -> Optional[List[str]]:
    """Цели для GPU на Bitcoin bc1q…: символы после «bc1q» (bech32, только
    строчные) — "abc:" начало (до 32), ":xyz" конец, "*abc" где угодно (до 38).
    Цели — надмножество, точное условие проверяет предикат."""
    chars = set(btc.BECH32_CHARS)
    valid = lambda s: bool(s) and all(c in chars for c in s)
    if preset_key == CUSTOM_KEY:
        if not custom_pattern:
            return None
        pattern, mode, _ = custom_pattern
        pattern = pattern.lower().removeprefix("bc1q")
        if not valid(pattern):
            return None
        if mode == "prefix":
            return [f"{pattern}:"] if len(pattern) <= 32 else None
        if mode == "suffix":
            return [f":{pattern}"] if len(pattern) <= 38 else None
        return [f"*{pattern}"] if len(pattern) <= 38 else None

    words = sorted({w.lower() for w in patterns.SEARCH_WORDS if valid(w.lower())})
    by_preset = {
        "prefix10": [f"{c * 10}:" for c in btc.BECH32_CHARS],
        "suffix10": [f":{c * 10}" for c in btc.BECH32_CHARS],
        "word": [f"{w}:" for w in words if len(w) <= 32] + [f":{w}" for w in words if len(w) <= 38],
        "deadprefixsuffix": ["dead:"],
        "edge8": [f"{c * 8}:" for c in btc.BECH32_CHARS] + [f":{c * 8}" for c in btc.BECH32_CHARS],
    }
    if preset_key == "all":
        targets = _prune_targets([t for group in by_preset.values() for t in group])
    else:
        targets = by_preset.get(preset_key) or []
    return targets if 0 < len(targets) <= MAX_ENGINE_TARGETS else None


def _prune_targets(targets: List[str]) -> List[str]:
    """Убирает цели «начало:конец», которые покрыты более общими: «aaaaaa:»
    покрывает «aaaaaaaaaa:», «:pump» — «abc:pump». Нужно для «любого условия»,
    иначе целей больше, чем принимает движок."""
    pairs = [(t, *t.split(":", 1)) for t in targets if ":" in t and t[:1] not in "*?"]
    out = []
    for t in sorted(set(targets)):
        if ":" in t and t[:1] not in "*?":
            pre, suf = t.split(":", 1)
            if any(o != t and pre.startswith(op) and suf.endswith(os_) for o, op, os_ in pairs):
                continue
        out.append(t)
    return out


def sol_targets(preset_key: str, custom_pattern: Optional[Tuple[str, str, bool]]) -> Optional[List[str]]:
    """Цели для GPU на Solana (base58, адрес целиком): "начало:конец" (конец до
    10 символов), «*abc» — где угодно, «?abc» — где угодно без учёта регистра.
    Начало на «1» — это нулевой байт ключа, такое ищется на CPU. None — условие
    так не выразить."""
    chars = ALPHABET_CHARS["sol"]
    valid = lambda s: bool(s) and all(c in chars for c in s)
    if preset_key == CUSTOM_KEY:
        if not custom_pattern:
            return None
        pattern, mode, case_sensitive = custom_pattern
        if mode == "contains" and not case_sensitive:
            folded = all(any(x in chars for x in (c.lower(), c.upper())) for c in pattern)
            return [f"?{pattern.lower()}"] if folded and 0 < len(pattern) <= 44 else None
        variants = [pattern] if case_sensitive else _case_variants(pattern, chars)
        if variants is None:
            return None
        variants = [v for v in variants if valid(v)]
        if mode == "prefix":
            targets = [f"{v}:" for v in variants if not v.startswith("1") and len(v) <= 44]
            if len(targets) != len(variants):
                return None
        elif mode == "contains":
            targets = [f"*{v}" for v in variants if len(v) <= 44]
        elif mode == "suffix":
            if any(len(v) > 10 for v in variants):
                return None
            targets = [f":{v}" for v in variants]
        else:
            return None
        return targets if 0 < len(targets) <= MAX_ENGINE_TARGETS else None

    words = [w for w in patterns.SEARCH_WORDS if valid(w)]
    alphabet = "".join(sorted(chars))
    dead = _case_variants("dead", chars) or []
    by_preset = {
        # «1111111111» в начале — 10 нулевых байт ключа: не бывает.
        "prefix10": [f"{c * 10}:" for c in alphabet if c != "1"],
        "suffix10": [f":{c * 10}" for c in alphabet],
        "word": [f"{w}:" for w in words if not w.startswith("1")] + [f":{w}" for w in words if len(w) <= 10],
        "deadprefixsuffix": [f"{a}:{b}" for a in dead for b in dead],
        "edge6": [f"{c * 6}:" for c in alphabet if c != "1"] + [f":{c * 6}" for c in alphabet],
        "pump": [":pump"],
        "solana": [f"{v}:" for v in _case_variants("solana", chars) or []],
    }
    if preset_key == "all":
        # dead…dead — 256 пар написаний; тут хватит начала (надмножество, точное
        # условие проверяет предикат), иначе целей больше, чем принимает движок.
        rest = {t for key, group in by_preset.items() if key != "deadprefixsuffix" for t in group}
        targets = _prune_targets(list(rest | {f"{a}:" for a in dead}))
    else:
        targets = by_preset.get(preset_key) or []
    if preset_key in ("word", "all") and any(len(w) > 10 for w in words):
        # Длинные слова в конце GPU не умеет — тогда только начало и только
        # пресет word: остальное (концы длиннее 10) проверит CPU-поиск.
        return None
    return targets if 0 < len(targets) <= MAX_ENGINE_TARGETS else None


def gpu_limit_args(args: List[str]) -> Tuple[str, ...]:
    """--gpu-load / --max-speed из аргументов bridge.py — как есть передаются GPU-движкам."""
    out: List[str] = []
    for flag in ("--gpu-load", "--max-speed"):
        if flag in args and args.index(flag) + 1 < len(args):
            try:
                value = float(args[args.index(flag) + 1])
            except ValueError:
                continue
            out += [flag, str(int(value)) if value.is_integer() else str(value)]
    return tuple(out)


def metal_eth_worker(binary_path: str, eth_targets: Optional[List[str]], trx_targets: Optional[List[str]],
                     preset_key: str, result_queue: "mp.Queue", stats_counter, stop_event,
                     gpu_limits: Tuple[str, ...] = (), split_key: Optional[str] = None,
                     avatar_spec: Optional[str] = None, with_bycatch: bool = False,
                     btc1_targets: Optional[List[str]] = None, btc_targets: Optional[List[str]] = None) -> None:
    """GPU-движок проверяет ETH и TRON на одних и тех же кандидатах: у обеих
    сетей из одного ключа одинаковые 20 байт адреса. Там же — аватарка,
    побочный улов (его находки приходят с пометкой bycatch) и Bitcoin
    (hash160 сжатого ключа: 1… и bc1q…)."""
    cmd = [binary_path] + list(gpu_limits)
    for target in btc1_targets or []:
        cmd += ["--btc-target", target]
    for target in btc_targets or []:
        cmd += ["--bech32-target", target]
    if split_key:
        cmd += ["--split-key", split_key]
    if avatar_spec:
        cmd += ["--avatar", avatar_spec]
    if with_bycatch and not split_key:
        cmd += bycatch.engine_args()
    for target in eth_targets or []:
        cmd += ["--target", target]
    for target in trx_targets or []:
        cmd += ["--tron-target", target]
    _pump_eth_engine(cmd, preset_key, result_queue, stats_counter, stop_event, split_key=split_key)


def metal_sol_worker(binary_path: str, targets: List[str], preset_key: str, result_queue: "mp.Queue",
                     stats_counter, stop_event, gpu_limits: Tuple[str, ...] = (), with_bycatch: bool = False) -> None:
    """Solana на видеокарте: тот же движок в режиме ed25519 (--sol-target)."""
    cmd = [binary_path] + list(gpu_limits)
    if with_bycatch:
        cmd += bycatch.sol_engine_args()
    for target in targets:
        cmd += ["--sol-target", target]
    _pump_eth_engine(cmd, preset_key, result_queue, stats_counter, stop_event)


def fake_found_worker(networks: List[str], preset_key: str, result_queue: "mp.Queue",
                       stats_counter, interval: float) -> None:
    """Отладочный воркер: генерирует реальные адреса случайных сетей и объявляет их
    "найденными" без проверки паттерна — нужен только чтобы прогнать UI на живых
    событиях, не дожидаясь настоящей редкой находки."""
    import random

    while True:
        time.sleep(interval)
        net = random.choice(networks)
        try:
            address, private_key = NETWORKS[net].generate()
        except Exception:
            continue

        presets = NETWORK_PRESETS.get(net, PRESETS)
        keys = [k for k in presets if k != "all"]
        if preset_key != "all" and preset_key in presets:
            matched = [preset_key]
        elif keys:
            matched = [random.choice(keys)]
        else:
            matched = ["all"]

        result_queue.put((net, address, private_key, matched, 0))
        with stats_counter.get_lock():
            stats_counter.value += random.randint(2000, 8000)


def generate_vanity_json(networks: List[str], preset_key: str,
                          fake_found_interval: Optional[float] = None,
                          worker_override: Optional[int] = None,
                          custom_pattern: Optional[Tuple[str, str, bool]] = None,
                          lang: str = "ru",
                          words: Optional[List[str]] = None,
                          split_key: Optional[str] = None,
                          engine_pref: str = "auto",
                          gpu_limits: Tuple[str, ...] = (),
                          avatar_spec: Optional[str] = None,
                          with_bycatch: bool = False) -> None:
    if avatar_spec:
        try:
            spec = avatar.AvatarSpec.parse(avatar_spec)
        except ValueError as error:
            emit({"type": "error", "message": str(error), "fatal": True})
            return
        if networks != ["eth"] or split_key:
            message = ("Аватарка ищется только для EVM, без split-key" if lang != "en"
                       else "Avatars are searched for EVM only, without split-key")
            emit({"type": "error", "message": message, "fatal": True})
            return
        install_avatar_preset(spec, lang=lang)
        preset_key = AVATAR_KEY
    if split_key:
        unsupported = [n for n in networks if n not in splitkey.NETWORKS_SUPPORTED]
        try:
            splitkey.parse_public_key(split_key)
        except ValueError as error:
            emit({"type": "error", "message": str(error), "fatal": True})
            return
        if unsupported or fake_found_interval:
            message = ("Split-key работает только для EVM и TRON" if lang != "en"
                       else "Split-key works only for EVM and TRON")
            emit({"type": "error", "message": message, "fatal": True})
            return
    if custom_pattern:
        pattern, mode, case_sensitive = custom_pattern
        install_custom_preset(pattern, mode, case_sensitive=case_sensitive, lang=lang)
        preset_key = CUSTOM_KEY
    # Цели ускорителей (eth_hex_targets / tron_targets) строятся ниже из
    # patterns.SEARCH_WORDS на момент запуска — то есть уже из слов, выбранных
    # в приложении (install_word_list), а не из списка по умолчанию.

    valid_preset = preset_key == "all" or any(
        preset_key in NETWORK_PRESETS.get(n, PRESETS) for n in networks
    )
    if not valid_preset:
        emit({
            "type": "error",
            "message": f"unknown preset '{preset_key}' for networks {networks}",
            "fatal": True,
        })
        return

    stop_event = mp.Event()
    signal.signal(signal.SIGINT, lambda *_: stop_event.set())
    signal.signal(signal.SIGTERM, lambda *_: stop_event.set())

    # Первым — GPU (metalvanity-evm): в разы быстрее CPU-ускорителей, умеет
    # условия на конец адреса и проверяет ETH и TRON на одних кандидатах. Для
    # каждой сети — только если её условие выражается целями движка.
    gpu_path: Optional[str] = None
    gpu_eth_targets: Optional[List[str]] = None
    gpu_trx_targets: Optional[List[str]] = None
    gpu_btc_targets: Optional[List[str]] = None   # bc1q…
    gpu_btc1_targets: Optional[List[str]] = None  # 1…
    gpu_sol_targets: Optional[List[str]] = None
    if not fake_found_interval and engine_pref != "cpu":
        if "eth" in networks:
            gpu_eth_targets = eth_hex_targets(preset_key, custom_pattern, allow_contains=True)
        if "trx" in networks:
            gpu_trx_targets = tron_targets(preset_key, custom_pattern)
        if "btc" in networks:
            gpu_btc_targets = bech32_targets(preset_key, custom_pattern)
        if "btc1" in networks:
            gpu_btc1_targets = tron_targets(preset_key, custom_pattern, lead="1")
        if "sol" in networks and not split_key and not avatar_spec:
            gpu_sol_targets = sol_targets(preset_key, custom_pattern)
        if gpu_eth_targets or gpu_trx_targets or gpu_btc_targets or gpu_btc1_targets or gpu_sol_targets or avatar_spec:
            gpu_path = find_gpu_eth()
        if not gpu_path:
            gpu_eth_targets = gpu_trx_targets = gpu_btc_targets = gpu_btc1_targets = gpu_sol_targets = None
    gpu_nets = [n for n, t in (("eth", gpu_eth_targets), ("trx", gpu_trx_targets),
                               ("btc", gpu_btc_targets), ("btc1", gpu_btc1_targets)) if t]
    if avatar_spec and gpu_path:
        gpu_nets = ["eth"]
    # Solana — отдельный процесс того же движка (своё ядро, ed25519).
    sol_on_gpu = bool(gpu_sol_targets)
    # Улов EVM — только если GPU и так считает keccak: при поиске только Bitcoin
    # он стоил бы −30% скорости. У Solana — свой улов в её ядре (−13%).
    sol_bycatch = with_bycatch and sol_on_gpu
    with_bycatch = with_bycatch and bool({"eth", "trx"} & set(gpu_nets))

    # ETH без GPU: ethvanity (Rust, CPU) — по тем же целям «начало:конец», что и GPU.
    eth_tool_path: Optional[str] = None
    eth_tool_name: Optional[str] = None
    eth_targets: Optional[List[str]] = None
    if not fake_found_interval and "eth" in networks and "eth" not in gpu_nets:
        eth_targets = eth_hex_targets(preset_key, custom_pattern)
        ethvanity_path = find_ethvanity() if eth_targets else None
        if ethvanity_path:
            eth_tool_path, eth_tool_name = ethvanity_path, "ethvanity"
        # Подстрока / не-hex паттерн: обычная CPU-генерация с полной
        # Python-проверкой предиката, она матчит любой режим корректно.

    accelerated = set(gpu_nets) | ({"eth"} if eth_tool_path else set()) | ({"sol"} if sol_on_gpu else set())
    eth_accelerated = bool(accelerated)
    cpu_nets = [n for n in networks if n not in accelerated]
    gpu_info = {
        "available": eth_accelerated,
        "path": gpu_path or eth_tool_path,
        "tool": "metal" if gpu_nets or sol_on_gpu else eth_tool_name,
    }

    result_queue: Queue = mp.Queue()
    stats_counter = Value(ctypes.c_ulonglong, 0)

    procs: List = []
    # «Эффективный» параллелизм для UI: у ethvanity это его потоки, а не один
    # Python-поток, который им управляет; у GPU-движка — 1.
    effective_workers = 0

    if fake_found_interval:
        t = threading.Thread(
            target=fake_found_worker,
            args=(networks, preset_key, result_queue, stats_counter, fake_found_interval),
            daemon=True,
        )
        t.start()
        procs.append(t)
        effective_workers = 1
    else:
        worker_pool = worker_override if worker_override else (os.cpu_count() or 8)

        if gpu_nets:
            t = threading.Thread(target=metal_eth_worker, daemon=True, args=(
                gpu_path, gpu_eth_targets, gpu_trx_targets, preset_key, result_queue, stats_counter,
                stop_event, gpu_limits, split_key, avatar_spec, with_bycatch, gpu_btc1_targets, gpu_btc_targets))
            t.start()
            procs.append(t)
            effective_workers += 1
        if sol_on_gpu:
            t = threading.Thread(target=metal_sol_worker, daemon=True, args=(
                gpu_path, gpu_sol_targets, preset_key, result_queue, stats_counter, stop_event, gpu_limits,
                sol_bycatch))
            t.start()
            procs.append(t)
            effective_workers += 1
        if eth_tool_name == "ethvanity":
            t = threading.Thread(target=ethvanity_worker, daemon=True, args=(
                eth_tool_path, preset_key, result_queue, stats_counter, stop_event, eth_targets,
                worker_override, split_key))
            t.start()
            procs.append(t)
            effective_workers += worker_pool

        for net in cpu_nets:
            workers = max(1, worker_pool // len(cpu_nets))
            for i in range(workers):
                if split_key:
                    p = mp.Process(
                        target=splitkey.split_worker,
                        args=(net, preset_key, result_queue, stats_counter, i, split_key, custom_pattern, words),
                    )
                else:
                    p = mp.Process(
                        target=cpu_worker_with_custom,
                        args=(net, preset_key, result_queue, stats_counter, i, custom_pattern, words, avatar_spec),
                    )
                p.start()
                procs.append(p)
            effective_workers += workers

    workers_total = effective_workers

    emit({
        "type": "started",
        "networks": networks,
        "networks_full": {n: NETWORKS[n].name() for n in networks},
        "preset": preset_key,
        "preset_desc": preset_description(preset_key, networks, lang=lang),
        "cpu_count": os.cpu_count() or 0,
        "workers_total": workers_total,
        "gpu": gpu_info,
        "fake": bool(fake_found_interval),
        "bycatch": bool((with_bycatch and gpu_nets and not split_key) or sol_bycatch),
    })

    stdin_thread = threading.Thread(target=stdin_listener, args=(stop_event,), daemon=True)
    stdin_thread.start()

    def stats_loop() -> None:
        start_time = time.time()
        # (время, счётчик) на момент старта — база для окна.
        window: "deque[Tuple[float, int]]" = deque([(start_time, 0)], maxlen=SPEED_WINDOW_TICKS + 1)
        while not stop_event.is_set():
            time.sleep(STATS_UPDATE_INTERVAL)
            now = time.time()
            current = stats_counter.value
            elapsed = now - start_time

            oldest_time, oldest_count = window[0]
            dt = now - oldest_time
            # Скорость — средняя за последние ~SPEED_WINDOW_TICKS секунд, а не
            # мгновенная дельта: сглаживает как рывки апстрима (движки отдают
            # прогресс пачками), так и дрожание планировщика под полной
            # нагрузкой CPU, без искусственной задержки реакции на тренд.
            speed = int((current - oldest_count) / dt) if dt > 0 else 0

            emit({
                "type": "stats",
                "elapsed_seconds": round(elapsed, 1),
                "total_checked": current,
                "speed": speed,
                "workers_total": workers_total,
            })
            window.append((now, current))

    stats_thread = threading.Thread(target=stats_loop, daemon=True)
    stats_thread.start()

    found_count = 0
    bycatch_count = 0
    detailed_emitted = 0
    throttled_notified = False
    start_time = time.time()
    try:
        while not stop_event.is_set():
            try:
                network_name, address, private_key, matched, extra = result_queue.get(timeout=0.5)
            except Exception:
                continue
            if matched == [BYCATCH_KEY]:
                # Улов не входит в счётчик находок и редкость цели.
                bycatch_count += 1
                if bycatch_count <= MAX_DETAILED_FINDS:
                    emit(build_bycatch_event(BYCATCH_SEQ_BASE + bycatch_count, address, private_key, extra, lang,
                                             network=network_name))
                continue
            found_count += 1

            # Слишком "широкий" паттерн (короткий префикс и т.п.) может давать
            # тысячи находок в секунду — запись файла + JSON на каждую забивает
            # диск и присылающий канал. После потолка продолжаем СЧИТАТЬ находки
            # (счётчик/редкость остаются точными), но перестаём писать файлы,
            # эмитить детальные события и дёргать RPC на баланс.
            if detailed_emitted < MAX_DETAILED_FINDS and split_key:
                detailed_emitted += 1
                emit(build_split_event(found_count, network_name, address, private_key, matched, split_key))
            elif detailed_emitted < MAX_DETAILED_FINDS:
                detailed_emitted += 1
                emit(build_found_event(found_count, network_name, address, private_key, matched,
                                        is_fake=bool(fake_found_interval)))
            elif not throttled_notified:
                throttled_notified = True
                if lang == "en":
                    message = (
                        f"Too many matches (pattern is very common) — "
                        f"showing the first {MAX_DETAILED_FINDS}, the rest are only counted"
                    )
                else:
                    message = (
                        f"Находок слишком много (паттерн очень широкий) — "
                        f"показаны первые {MAX_DETAILED_FINDS}, дальше только считаются"
                    )
                emit({
                    "type": "error",
                    "fatal": False,
                    "message": message,
                })
    finally:
        stop_event.set()
        for p in procs:
            if isinstance(p, mp.Process):
                p.terminate()

        total = stats_counter.value
        elapsed = time.time() - start_time
        emit({
            "type": "stopped",
            "reason": "user_stop",
            "total_checked": total,
            "found_count": found_count,
            "elapsed_seconds": round(elapsed, 1),
            "rarity_1_in": (total // found_count) if found_count > 0 else None,
        })


# ============================================================================
# Оценка редкости условий поиска — приблизительная (алфавит сети x длина
# паттерна), чтобы в UI было видно, чего ожидать от условия ДО запуска —
# как для встроенных пресетов, так и (на стороне Swift, по тем же константам)
# для собственного паттерна пользователя.
# ============================================================================

ALPHABET_SIZES = {"sol": 58, "eth": 16, "trx": 58, "ton": 64, "btc": 32, "btc1": 58}
BODY_LENGTHS = {"sol": 44, "eth": 40, "trx": 34, "ton": 46, "btc": 38, "btc1": 33}
_BASE58 = set("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz")
# Символы, которые вообще встречаются в адресе сети (ETH сравнивается в нижнем
# регистре): слово с другими символами никогда не совпадёт и в оценку не идёт.
ALPHABET_CHARS = {
    "eth": set("0123456789abcdef"),
    "sol": _BASE58,
    "trx": _BASE58,
    "ton": set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"),
    "btc": set("qpzry9x8gf2tvdw0s3jn54khce6mua7l"),
    "btc1": _BASE58,
}


def word_rarity(words, network: str) -> Optional[int]:
    """«1 из N» для условия «слово в начале или в конце» по данному списку слов."""
    alphabet = ALPHABET_SIZES.get(network, 58)
    chars = ALPHABET_CHARS.get(network)
    total_p = sum(2 * (alphabet ** -len(w)) for w in words if w and (chars is None or set(w) <= chars))
    return int(1 / total_p) if total_p > 0 else None


def _poisson_tail_rarity(mean: float, k: int) -> Optional[int]:
    """≈ 1/P(X ≥ k) для X ~ Poisson(mean) — ведущий член хвоста распределения."""
    if mean <= 0:
        return None
    try:
        p = (mean ** k) * math.exp(-mean) / math.factorial(k)
    except OverflowError:
        return None
    return int(1 / p) if p > 0 else None


_B58_ORDER = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"


def sol_prefix_rarity(prefix: str, case_sensitive: bool = True) -> Optional[int]:
    """Точное «1 из N» для начала адреса Solana. Первый символ 44-значного адреса —
    только 2…J, 43-значного — любой (как solPrefixProbability в приложении)."""
    value = lambda s: sum(_B58_ORDER.index(c) * 58 ** i for i, c in enumerate(reversed(s)))
    variants = [prefix] if case_sensitive else _case_variants(prefix, set(_B58_ORDER)) or []
    width = 0
    for v in variants:
        if v.startswith("1") or not v:
            continue
        for length, low, high in ((44, 58 ** 43, 2 ** 256 - 1), (43, 2 ** 248, 58 ** 43 - 1)):
            if len(v) > length:
                continue
            lo = max(value(v + "1" * (length - len(v))), low)
            hi = min(value(v + "z" * (length - len(v))), high)
            width += max(0, hi - lo + 1)
    return 2 ** 256 // width if width else None


def estimate_rarity(preset_key: str, network: str) -> Optional[int]:
    """Грубая оценка «1 из N» для встроенного пресета на конкретной сети."""
    alphabet = ALPHABET_SIZES.get(network, 58)
    body_len = BODY_LENGTHS.get(network, 40)

    def anchored_run(n: int) -> int:
        return alphabet ** (n - 1)

    if preset_key in ("suffix10", "prefix10"):
        return anchored_run(10)
    if preset_key in ("edge6", "edge7", "edge8"):
        return anchored_run(int(preset_key[4:])) // 2   # начало или конец
    if preset_key == "pump":
        return alphabet ** 4
    if preset_key == "solana":
        return sol_prefix_rarity("solana", case_sensitive=False)
    if preset_key == "prefix5":
        return anchored_run(5)
    if preset_key == "deadprefixsuffix":
        return alphabet ** 8
    if preset_key == "word":
        return word_rarity(patterns.SEARCH_WORDS, network)
    if preset_key == "same6":
        mean = body_len * (alphabet ** -5)
        return int(1 / mean) if mean > 0 else None
    if preset_key == "pairs8":
        return _poisson_tail_rarity(body_len / alphabet, 8)
    if preset_key == "repeat2x4":
        mean = body_len * (alphabet ** -6)
        return int(1 / mean) if mean > 0 else None
    if preset_key == "all":
        total_p = 0.0
        for k in NETWORK_PRESETS.get(network, PRESETS):
            if k == "all":
                continue
            r = estimate_rarity(k, network)
            if r:
                total_p += 1 / r
        return int(1 / total_p) if total_p > 0 else None
    return None


def emit_presets() -> None:
    """Самоописание доступных сетей/пресетов для UI — чтобы не дублировать
    и не рассинхронизировать этот список в Swift-коде."""
    presets_by_network = {
        net: [
            {"key": k, "description": desc, "rarity_1_in": estimate_rarity(k, net)}
            for k, (desc, _) in presets.items()
        ]
        for net, presets in NETWORK_PRESETS.items()
    }
    emit({
        "type": "presets",
        "network_order": list(NETWORKS.keys()),
        "networks": {k: NETWORKS[k].name() for k in NETWORKS},
        "presets_by_network": presets_by_network,
        "alphabet_sizes": ALPHABET_SIZES,
        "body_lengths": BODY_LENGTHS,
        "default_words": list(patterns.SEARCH_WORDS),
        "bycatch_words": [{"hex": h, "word": w} for h, w in bycatch.WORDS.items()],
    })


def generate_create2_json(params: "create2.Params", worker_override: Optional[int] = None,
                          lang: str = "ru", engine_pref: str = "auto",
                          gpu_limits: Tuple[str, ...] = ()) -> None:
    """Режим CREATE2 — подбор salt для адреса контракта. Протокол событий тот
    же, что у кошельков (started/stats/found/stopped), чтобы дашборд, график
    и живая лента работали без изменений; в found вместо приватного ключа
    приходит salt (он не секретный) и параметры развёртывания."""
    stop_event = threading.Event()
    signal.signal(signal.SIGINT, lambda *_: stop_event.set())
    signal.signal(signal.SIGTERM, lambda *_: stop_event.set())

    workers = worker_override or (os.cpu_count() or 8)
    result_queue: Queue = mp.Queue()
    stats_counter = Value(ctypes.c_ulonglong, 0)
    engine, procs = create2.start_search(params, workers, result_queue, stats_counter, stop_event, engine_pref,
                                         gpu_limits)
    network_full = params.network_full(lang)
    kind = params.kind

    emit({
        "type": "started",
        "networks": [kind],
        "networks_full": {kind: network_full},
        "preset": params.goal,
        "preset_desc": params.describe(lang),
        "cpu_count": os.cpu_count() or 0,
        "workers_total": workers,
        "gpu": {"available": engine in ("ethvanity", "metal"), "path": None,
                "tool": engine if engine in ("ethvanity", "metal") else None},
        "fake": False,
    })

    threading.Thread(target=stdin_listener, args=(stop_event,), daemon=True).start()

    start_time = time.time()

    def stats_loop() -> None:
        window: "deque[Tuple[float, int]]" = deque([(start_time, 0)], maxlen=SPEED_WINDOW_TICKS + 1)
        while not stop_event.is_set():
            time.sleep(STATS_UPDATE_INTERVAL)
            now = time.time()
            current = stats_counter.value
            oldest_time, oldest_count = window[0]
            dt = now - oldest_time
            emit({
                "type": "stats",
                "elapsed_seconds": round(now - start_time, 1),
                "total_checked": current,
                "speed": int((current - oldest_count) / dt) if dt > 0 else 0,
                "workers_total": workers,
            })
            window.append((now, current))

    threading.Thread(target=stats_loop, daemon=True).start()

    found_count = 0
    try:
        while not stop_event.is_set():
            try:
                address, salt = result_queue.get(timeout=0.5)
            except Exception:
                continue
            if address == "error":
                emit({"type": "error", "message": salt, "fatal": True})
                break
            found_count += 1
            if found_count > MAX_DETAILED_FINDS:
                continue
            filepath = create2.save_result(core.RESULTS_DIR, params, address, salt, lang=lang)
            emit({
                "type": "found",
                "seq": found_count,
                "network": kind,
                "network_full": network_full,
                "address": address,
                "checksum_address": create2.to_checksum(address),
                "private_key": "",
                "matched": [params.goal],
                "matched_desc": [params.describe(lang)],
                "conditions_str": params.describe(lang),
                "found_words": [],
                "filepath": filepath,
                "found_at": datetime.now().isoformat(timespec="seconds"),
                "salt": salt,
                "factory": create2.to_checksum(params.factory),
                "init_code_hash": params.init_code_hash if kind == "create2" else None,
                "caller": create2.to_checksum(params.caller),
                "leading_zero_bytes": create2.leading_zero_bytes(address),
                "zero_bytes": create2.zero_bytes(address),
            })
    finally:
        stop_event.set()
        for p in procs:
            if isinstance(p, mp.Process):
                p.terminate()
            else:
                p.kill()
        total = stats_counter.value
        emit({
            "type": "stopped",
            "reason": "user_stop",
            "total_checked": total,
            "found_count": found_count,
            "elapsed_seconds": round(time.time() - start_time, 1),
            "rarity_1_in": (total // found_count) if found_count > 0 else None,
        })


def generate_tonsub_json(raw_key: str, pattern: str, mode: str, case_sensitive: bool, bounceable: bool,
                         worker_override: Optional[int] = None, lang: str = "ru", engine_pref: str = "auto",
                         gpu_limits: Tuple[str, ...] = ()) -> None:
    """TON: перебор номера подкошелька v4r2 для существующего ключа. Протокол —
    как у остальных режимов; пространство конечное (2^32), поэтому поиск сам
    завершается с reason "exhausted"."""
    try:
        public_key = tonsub.resolve_public_key(raw_key)
    except ValueError as error:
        emit({"type": "error", "message": str(error), "fatal": True})
        return
    if not pattern or not re.fullmatch(r"[A-Za-z0-9_\-]+", pattern):
        message = ("Паттерн TON: только A-Z a-z 0-9 - _" if lang != "en"
                   else "TON pattern: only A-Z a-z 0-9 - _")
        emit({"type": "error", "message": message, "fatal": True})
        return

    stop_event = threading.Event()
    signal.signal(signal.SIGINT, lambda *_: stop_event.set())
    signal.signal(signal.SIGTERM, lambda *_: stop_event.set())
    workers = worker_override or (os.cpu_count() or 8)
    result_queue: Queue = mp.Queue()
    stats_counter = Value(ctypes.c_ulonglong, 0)
    engine, procs = tonsub.start_search(public_key, pattern, mode, case_sensitive, bounceable,
                                        workers, result_queue, stats_counter, stop_event, engine_pref, gpu_limits)
    if engine == "metal":
        workers = 1
    label = (_CUSTOM_MODE_LABELS_EN if lang == "en" else _CUSTOM_MODE_LABELS).get(mode, mode)
    conditions = f'"{pattern}" ({label})' + (" [Aa]" if case_sensitive else "")
    network_full = "TON · subwallet" if lang == "en" else "TON · подкошелёк"

    emit({
        "type": "started",
        "networks": ["tonsub"],
        "networks_full": {"tonsub": network_full},
        "preset": "_custom",
        "preset_desc": conditions,
        "cpu_count": os.cpu_count() or 0,
        "workers_total": workers,
        "gpu": {"available": engine in ("metal", "ethvanity"), "path": None,
                "tool": engine if engine in ("metal", "ethvanity") else None},
        "fake": False,
    })
    threading.Thread(target=stdin_listener, args=(stop_event,), daemon=True).start()
    start_time = time.time()

    def stats_loop() -> None:
        window: "deque[Tuple[float, int]]" = deque([(start_time, 0)], maxlen=SPEED_WINDOW_TICKS + 1)
        while not stop_event.is_set():
            time.sleep(STATS_UPDATE_INTERVAL)
            now, current = time.time(), stats_counter.value
            oldest_time, oldest_count = window[0]
            dt = now - oldest_time
            emit({
                "type": "stats",
                "elapsed_seconds": round(now - start_time, 1),
                "total_checked": current,
                "speed": int((current - oldest_count) / dt) if dt > 0 else 0,
                "workers_total": workers,
            })
            window.append((now, current))

    threading.Thread(target=stats_loop, daemon=True).start()

    found_count, finished_workers, reason = 0, 0, "user_stop"
    expected_done = 1 if engine in ("metal", "ethvanity") else workers
    try:
        while not stop_event.is_set():
            try:
                address, wallet_id = result_queue.get(timeout=0.5)
            except Exception:
                continue
            if address == "error":
                emit({"type": "error", "message": wallet_id, "fatal": True})
                break
            if address == "done":
                finished_workers += 1
                if finished_workers >= expected_done:
                    reason = "exhausted"
                    break
                continue
            found_count += 1
            if found_count > MAX_TONSUB_FINDS:
                continue
            filepath = tonsub.save_result(core.RESULTS_DIR, address, wallet_id, public_key, conditions)
            emit({
                "type": "found",
                "seq": found_count,
                "network": "tonsub",
                "network_full": network_full,
                "address": address,
                "checksum_address": None,
                "private_key": "",
                "matched": ["_custom"],
                "matched_desc": [conditions],
                "conditions_str": conditions,
                "found_words": [],
                "filepath": filepath,
                "found_at": datetime.now().isoformat(timespec="seconds"),
                "wallet_id": wallet_id,
                "owner_pubkey": public_key.hex(),
            })
    finally:
        stop_event.set()
        for p in procs:
            if isinstance(p, mp.Process):
                p.terminate()
            else:
                p.kill()
        total = stats_counter.value
        emit({
            "type": "stopped",
            "reason": reason,
            "total_checked": total,
            "found_count": found_count,
            "elapsed_seconds": round(time.time() - start_time, 1),
            "rarity_1_in": (total // found_count) if found_count > 0 else None,
        })


def main() -> None:
    args = sys.argv[1:]

    if "--ton-subwallet" in args:
        lang = "en" if "--lang" in args and args[args.index("--lang") + 1:][:1] == ["en"] else "ru"
        try:
            raw_key = args[args.index("--ton-subwallet") + 1]
        except IndexError:
            raw_key = ""
        mode, _, pattern = (args[args.index("--custom") + 1] if "--custom" in args else "").partition(":")
        workers = None
        if "--workers" in args:
            try:
                workers = max(1, int(args[args.index("--workers") + 1]))
            except (IndexError, ValueError):
                workers = None
        engine_pref = args[args.index("--engine") + 1] if "--engine" in args and args.index("--engine") + 1 < len(args) else "auto"
        generate_tonsub_json(raw_key, pattern.strip(), mode.strip().lower() or "prefix",
                             "--custom-case" in args, "--bounceable" in args, workers, lang=lang,
                             engine_pref=engine_pref, gpu_limits=gpu_limit_args(args))
        return

    if "--create2" in args:
        lang = "en" if "--lang" in args and args[args.index("--lang") + 1:][:1] == ["en"] else "ru"
        workers = None
        if "--workers" in args:
            try:
                workers = max(1, int(args[args.index("--workers") + 1]))
            except (IndexError, ValueError):
                workers = None
        try:
            params = create2.params_from_args(args)
        except ValueError as error:
            emit({"type": "error", "message": str(error), "fatal": True})
            sys.exit(1)
        engine_pref = args[args.index("--engine") + 1] if "--engine" in args and args.index("--engine") + 1 < len(args) else "auto"
        generate_create2_json(params, workers, lang=lang, engine_pref=engine_pref,
                              gpu_limits=gpu_limit_args(args))
        return

    positional = [a for a in args if not a.startswith("--")]

    lang = "ru"
    if "--lang" in args:
        idx = args.index("--lang")
        try:
            candidate = args[idx + 1].strip().lower()
            if candidate in ("en", "ru"):
                lang = candidate
        except IndexError:
            pass
    apply_language(lang)

    words_override: Optional[List[str]] = None
    if "--words" in args:
        idx = args.index("--words")
        try:
            raw = args[idx + 1]
        except IndexError:
            raw = ""
        words_override = [w.strip() for w in raw.split(",") if w.strip()]
        install_word_list(words_override)

    if "--list-presets" in args:
        emit_presets()
        return

    if "--balance" in args:
        idx = args.index("--balance")
        address = args[idx + 1].strip() if idx + 1 < len(args) else ""
        if not re.fullmatch(r"0x[0-9a-fA-F]{40}", address):
            emit({"type": "error", "message": "--balance needs an EVM address", "fatal": True})
            sys.exit(1)
        fetch_balance_and_emit(0, address)
        return

    fake_found_interval: Optional[float] = None
    if "--fake-found" in args:
        idx = args.index("--fake-found")
        try:
            fake_found_interval = float(args[idx + 1])
        except (IndexError, ValueError):
            fake_found_interval = 1.0

    worker_override: Optional[int] = None
    if "--workers" in args:
        idx = args.index("--workers")
        try:
            worker_override = max(1, int(args[idx + 1]))
        except (IndexError, ValueError):
            worker_override = None

    custom_pattern: Optional[Tuple[str, str, bool]] = None
    if "--custom" in args:
        idx = args.index("--custom")
        try:
            raw = args[idx + 1]  # формат "mode:pattern"
        except IndexError:
            raw = ""
        mode, _, pattern = raw.partition(":")
        mode = mode.strip().lower() if mode.strip().lower() in ("prefix", "suffix", "contains") else "prefix"
        pattern = pattern.strip()
        if pattern:
            custom_pattern = (pattern, mode, "--custom-case" in args)

    if not positional:
        emit({
            "type": "error",
            "message": "usage: bridge.py <networks> <preset> [--json] [--fake-found <seconds>] [--workers <n>]",
            "fatal": True,
        })
        sys.exit(1)

    networks_arg = positional[0].lower()
    preset_key = positional[1] if len(positional) > 1 else "all"

    if networks_arg == "all":
        networks = list(NETWORKS.keys())
    else:
        networks = [n.strip() for n in networks_arg.split(",")]
        invalid = [n for n in networks if n not in NETWORKS]
        if invalid:
            emit({"type": "error", "message": f"unknown networks: {invalid}", "fatal": True})
            sys.exit(1)

    split_key: Optional[str] = None
    if "--split-key" in args:
        try:
            split_key = args[args.index("--split-key") + 1].strip()
        except IndexError:
            split_key = None

    avatar_spec: Optional[str] = None
    if "--avatar" in args and args.index("--avatar") + 1 < len(args):
        avatar_spec = args[args.index("--avatar") + 1].strip() or None

    engine_pref = args[args.index("--engine") + 1] if "--engine" in args and args.index("--engine") + 1 < len(args) else "auto"
    generate_vanity_json(networks, preset_key, fake_found_interval, worker_override, custom_pattern,
                          lang=lang, words=words_override, split_key=split_key, engine_pref=engine_pref,
                          gpu_limits=gpu_limit_args(args), avatar_spec=avatar_spec,
                          with_bycatch="--bycatch" in args)


if __name__ == "__main__":
    main()
