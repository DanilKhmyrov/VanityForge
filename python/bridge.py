"""
JSON-мост между генератором (main.py) и внешним UI (VanityForge.app).

Переиспользует воркеры и утилиты из main.py как есть — не меняет
алгоритмы поиска/паттерны. Единственная разница: вместо print в терминал
эмитит построчный JSON (JSON Lines) в stdout и слушает stdin на команду
остановки {"cmd": "stop"}.

Использование:
    python3 python/bridge.py <networks> --rule eth:run:edge:9 [--rule trx:word:Moon ...]
    python3 python/bridge.py <networks> --fake-found <interval_seconds>
Условия — правила rules.py по сетям; без --rule — шаблоны rules.TEMPLATES.
Улов: --catch <сеть>:<серия> и --catch-word <сеть>:<слово> (--bycatch — по умолчанию).
"""
import asyncio
import ctypes
import json
import multiprocessing as mp
import os
import re
import signal
import subprocess
import sys
import threading
import time
from collections import deque
from datetime import datetime
from multiprocessing import Queue, Value
from typing import Dict, List, Optional, Tuple

import avatar
import btc
import bycatch
import create2
import engines
import main as core
import rules
import splitkey
import tonsub
from eth import ETH
from main import cpu_worker, save_result
from networks import NETWORKS

rules.CHECKSUM = core._TO_CHECKSUM

STATS_UPDATE_INTERVAL = 1.0
# Скорость считается по скользящему окну (не по мгновенной дельте): апстрим
# отдаёт прогресс рывками, окно в несколько тиков сглаживает
# это естественным образом, без искусственной задержки отклика на реальный тренд.
SPEED_WINDOW_TICKS = 6

# Поиск по аватарке blockies (avatar.py) — условие только для EVM.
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


# Режимы шаблона подкошелька TON (--custom «режим:паттерн»).
_CUSTOM_MODE_LABELS = {"prefix": "начало", "suffix": "конец", "contains": "содержит"}
_CUSTOM_MODE_LABELS_EN = {"prefix": "starts with", "suffix": "ends with", "contains": "contains"}


def install_avatar_preset(spec: "avatar.AvatarSpec", lang: str = "ru") -> None:
    """Аватарка — единственное условие EVM (AvatarSpec.matches ждёт 0x…)."""
    rules.ACTIVE["eth"] = {AVATAR_KEY: (spec.describe(lang), spec.matches)}


def conditions_text(specs_by_net: Dict[str, List[str]], lang: str = "ru") -> str:
    """Описание условий для started/истории: без повторов, в порядке сетей."""
    seen: List[str] = []
    for table in rules.ACTIVE.values():
        for desc, _ in table.values():
            if desc not in seen:
                seen.append(desc)
    return "; ".join(seen) or ("Custom condition" if lang == "en" else "Своё условие")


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


def _matched_desc(network_name: str, matched: List[str]) -> List[str]:
    table = rules.ACTIVE.get(network_name, {})
    return [table[n][0] for n in matched if n in table]


def _highlights(network_name: str, address: str, matched: List[str], words_only: bool = False) -> List[str]:
    """Куски адреса, совпавшие с условиями, — приложение их подсвечивает
    (words_only — только слова и текст, без серий: их показывает бейдж)."""
    parts: List[str] = []
    for spec in matched:
        try:
            rule = rules.parse(spec)
        except ValueError:
            continue
        if words_only and rule.kind == "run":
            continue
        for part in rules.highlight_parts(rule, network_name, address):
            if part and part not in parts:
                parts.append(part)
    return parts


def build_found_event(seq: int, network_name: str, address: str, private_key: str,
                       matched: List[str], is_fake: bool = False) -> dict:
    matched_desc = _matched_desc(network_name, matched)
    conditions_str = "; ".join(matched_desc)
    found_words = _highlights(network_name, address, matched, words_only=True)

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
        "highlights": _highlights(network_name, address, matched),
        "filepath": filepath,
        "found_at": datetime.now().isoformat(timespec="seconds"),
    }


def build_split_event(seq: int, network_name: str, address: str, tweak: str,
                      matched: List[str], client_pub: str) -> dict:
    """Находка split-key: вместо приватного ключа — добавка k для заказчика."""
    matched_desc = _matched_desc(network_name, matched)
    conditions_str = "; ".join(matched_desc)
    folder = matched[0].replace(":", "_") if len(matched) == 1 else "combo"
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
        "found_words": _highlights(network_name, address, matched, words_only=True),
        "highlights": _highlights(network_name, address, matched),
        "filepath": filepath,
        "found_at": datetime.now().isoformat(timespec="seconds"),
        "tweak": tweak,
        "client_pubkey": client_pub,
    }


def build_bycatch_event(seq: int, address: str, private_key: str, info: dict, lang: str = "ru",
                        network: str = "eth") -> dict:
    """Побочный улов: адрес не подходит под цель, но красив сам по себе."""
    desc = rules.describe_bycatch(info, lang)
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


def cpu_worker_with_rules(network_name: str, result_queue: "mp.Queue", stats_counter, worker_id: int,
                          specs_by_net: Dict[str, List[str]], lang: str = "ru",
                          avatar_spec: Optional[str] = None) -> None:
    """Обёртка над cpu_worker для mp.Process-воркеров.

    macOS использует multiprocessing 'spawn': каждый дочерний процесс —
    свежий интерпретатор, и условия, поставленные в родителе (rules.ACTIVE),
    туда не долетают. Ставим их здесь же, внутри воркера, до cpu_worker.
    """
    rules.install(specs_by_net, lang)
    if avatar_spec:
        install_avatar_preset(avatar.AvatarSpec.parse(avatar_spec), lang)
    cpu_worker(network_name, result_queue, stats_counter, worker_id)


def find_ethvanity() -> Optional[str]:
    """ethvanity — Rust-движок кошельков EVM на CPU (engines/ethvanity)."""
    return engines.find("ethvanity")


def ethvanity_worker(
    binary_path: str,
    result_queue: "mp.Queue",
    stats_counter,
    stop_event,
    targets: List[str],
    worker_override: Optional[int] = None,
    split_key: Optional[str] = None,
) -> None:
    """Встроенный ethvanity (Rust, CPU): построчный JSON на выходе. Цели —
    «начало:конец» в hex, как у GPU-движка (см. rules.targets)."""
    threads = worker_override or (os.cpu_count() or 4)

    cmd = [binary_path, "--threads", str(threads)]
    if split_key:
        cmd += ["--split-key", split_key]
    for target in targets:
        cmd += ["--target", target]

    _pump_eth_engine(cmd, result_queue, stats_counter, stop_event, split_key=split_key)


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


def _pump_eth_engine(cmd: List[str], result_queue: "mp.Queue", stats_counter, stop_event,
                     split_key: Optional[str] = None,
                     catch: Optional[Dict[str, "rules.Bycatch"]] = None) -> None:
    """Запускает ETH-движок с построчным JSON (ethvanity / metalvanity-evm) и
    перекачивает его события: stats — в общий счётчик, found — в очередь, если
    адрес проходит условия (rules.ACTIVE), иначе — в улов, если он красив по
    настройкам улова сети (цели движка — надмножество). Ключ находки независимо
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
            matched = rules.matched_specs(network, address)
            if matched:
                result_queue.put((network, address, private_key, matched, 0))
                continue
            config = (catch or {}).get(network)
            info = rules.classify(network, address, config) if config else None
            if info:
                result_queue.put((network, address, private_key, [BYCATCH_KEY], info))
        elif event_type == "error":
            emit({"type": "error", "message": str(payload.get("message", "engine error")), "fatal": False})

    proc.kill()


def find_gpu_eth() -> Optional[str]:
    """metalvanity-evm — перебор кошельков EVM и TRON на видеокарте (engines/metalvanity-evm)."""
    return engines.find("metalvanity-evm")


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


GPU_FLAGS = (("eth", "--target"), ("trx", "--tron-target"), ("btc1", "--btc-target"), ("btc", "--bech32-target"))
# Слово улова EVM ядро сравнивает по 8 крайним полубайтам; короче — обычные цели.
MIN_ENGINE_BYCATCH_WORD = 8


def metal_eth_worker(binary_path: str, targets: Dict[str, List[str]], result_queue: "mp.Queue",
                     stats_counter, stop_event, gpu_limits: Tuple[str, ...] = (),
                     split_key: Optional[str] = None, avatar_spec: Optional[str] = None,
                     catch: Optional[Dict[str, "rules.Bycatch"]] = None) -> None:
    """GPU-движок проверяет ETH и TRON на одних и тех же кандидатах: у обеих
    сетей из одного ключа одинаковые 20 байт адреса. Там же — аватарка,
    побочный улов EVM (серии и длинные слова ловит ядро, находки приходят с
    пометкой bycatch) и Bitcoin (hash160 сжатого ключа: 1… и bc1q…)."""
    cmd = [binary_path] + list(gpu_limits)
    for net, flag in GPU_FLAGS:
        for target in targets.get(net) or []:
            cmd += [flag, target]
    if split_key:
        cmd += ["--split-key", split_key]
    if avatar_spec:
        cmd += ["--avatar", avatar_spec]
    evm = (catch or {}).get("eth")
    if evm and not split_key:
        if evm.run >= 2:
            cmd += ["--bycatch-run", str(evm.run)]
        for word in evm.words:
            hex_word = rules.leet(word)
            if hex_word and MIN_ENGINE_BYCATCH_WORD <= len(hex_word) <= 40:
                cmd += ["--bycatch-word", hex_word]
    _pump_eth_engine(cmd, result_queue, stats_counter, stop_event, split_key=split_key, catch=catch)


def metal_sol_worker(binary_path: str, targets: List[str], result_queue: "mp.Queue", stats_counter,
                     stop_event, gpu_limits: Tuple[str, ...] = (),
                     catch: Optional[Dict[str, "rules.Bycatch"]] = None) -> None:
    """Solana на видеокарте: тот же движок в режиме ed25519 (--sol-target),
    улов — в её же ядре (серия на краю и слова без учёта регистра)."""
    cmd = [binary_path] + list(gpu_limits)
    sol = (catch or {}).get("sol")
    if sol:
        if sol.run >= 2:
            cmd += ["--bycatch-run", str(sol.run)]
        for word in sol.words:
            if 0 < len(word) <= 44 and all(any(x in rules.B58 for x in (c.lower(), c.upper())) for c in word):
                cmd += ["--bycatch-word", word]
    for target in targets:
        cmd += ["--sol-target", target]
    _pump_eth_engine(cmd, result_queue, stats_counter, stop_event, catch=catch)


def fake_found_worker(networks: List[str], result_queue: "mp.Queue", stats_counter, interval: float) -> None:
    """Отладочный воркер: генерирует реальные адреса случайных сетей и объявляет их
    "найденными" без проверки условий — нужен только чтобы прогнать UI на живых
    событиях, не дожидаясь настоящей редкой находки."""
    import random

    while True:
        time.sleep(interval)
        net = random.choice(networks)
        try:
            address, private_key = NETWORKS[net].generate()
        except Exception:
            continue
        keys = list(rules.ACTIVE.get(net, {}))
        result_queue.put((net, address, private_key, [random.choice(keys)] if keys else [], 0))
        with stats_counter.get_lock():
            stats_counter.value += random.randint(2000, 8000)


def custom_to_rules(networks: List[str], pattern: str, mode: str, case_sensitive: bool) -> Dict[str, List[str]]:
    """Старый --custom «режим:паттерн» как правило. Начало TRON и Bitcoin 1…
    правило смотрит после ведущей T / 1 — если она есть в паттерне, снимается."""
    where = {"prefix": "start", "suffix": "end", "contains": "anywhere"}.get(mode, "start")
    out: Dict[str, List[str]] = {}
    for net in networks:
        text = pattern
        lead = rules.LEAD_CHAR.get(net)
        if where == "start" and lead and text.startswith(lead) and len(text) > 1:
            text = text[1:]
        if where == "start" and net == "btc":
            text = text.lower().removeprefix("bc1q") or text
        out[net] = [rules.Rule("text", where, text=text, case=case_sensitive).spec]
    return out


def generate_vanity_json(networks: List[str], specs_by_net: Dict[str, List[str]],
                          fake_found_interval: Optional[float] = None,
                          worker_override: Optional[int] = None,
                          lang: str = "ru",
                          split_key: Optional[str] = None,
                          engine_pref: str = "auto",
                          gpu_limits: Tuple[str, ...] = (),
                          avatar_spec: Optional[str] = None,
                          catch: Optional[Dict[str, "rules.Bycatch"]] = None) -> None:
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
        specs_by_net = {}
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

    try:
        rules.install(specs_by_net, lang)
    except ValueError as error:
        emit({"type": "error", "message": str(error), "fatal": True})
        return
    if avatar_spec:
        install_avatar_preset(spec, lang=lang)
    missing = [n for n in networks if not rules.ACTIVE.get(n)]
    if missing:
        names = ", ".join(NETWORKS[n].name() for n in missing)
        emit({"type": "error", "fatal": True,
              "message": f"No conditions for {names}" if lang == "en" else f"Нет условий для сети {names}"})
        return
    parsed = {net: [rules.parse(s) for s in specs_by_net.get(net, [])] for net in networks}

    stop_event = mp.Event()
    signal.signal(signal.SIGINT, lambda *_: stop_event.set())
    signal.signal(signal.SIGTERM, lambda *_: stop_event.set())

    # Первым — GPU (metalvanity-evm): в разы быстрее CPU-ускорителей, умеет
    # условия на конец адреса и проверяет ETH, TRON и Bitcoin на одних
    # кандидатах. Для каждой сети — только если её условия выражаются целями движка.
    gpu_path: Optional[str] = None
    gpu_targets: Dict[str, List[str]] = {}
    if not fake_found_interval and engine_pref != "cpu":
        for net in networks:
            if net == "ton" or (net == "sol" and (split_key or avatar_spec)) or not parsed[net]:
                continue
            found = rules.targets(net, parsed[net])
            if found:
                gpu_targets[net] = found
        if gpu_targets or avatar_spec:
            gpu_path = find_gpu_eth()
        if not gpu_path:
            gpu_targets = {}
    gpu_nets = [n for n, _ in GPU_FLAGS if gpu_targets.get(n)]
    if avatar_spec and gpu_path:
        gpu_nets = ["eth"]
    # Solana — отдельный процесс того же движка (своё ядро, ed25519).
    sol_on_gpu = bool(gpu_targets.get("sol"))

    # Улов — только на видеокарте и без split-key (там ключ не наш), по сетям,
    # которые и так ищутся на ней. У TRON и Bitcoin это дополнительные цели
    # движка: условия поиска + улов, точную проверку делает _pump_eth_engine.
    active_catch: Dict[str, "rules.Bycatch"] = {}
    if catch and not split_key and not fake_found_interval:
        for net, config in catch.items():
            if not (net in gpu_nets or (net == "sol" and sol_on_gpu)):
                continue
            if not config.run and not config.words:
                continue
            extra = []
            if net in ("trx", "btc", "btc1"):
                extra = config.rules()
            elif net == "eth":
                extra = [rules.Rule("word", text=w) for w in config.words
                         if (rules.leet(w) or "") and len(rules.leet(w)) < MIN_ENGINE_BYCATCH_WORD]
            if extra:
                merged = rules.targets(net, parsed[net] + extra)
                if not merged:
                    message = (f"Too many bycatch words for {NETWORKS[net].name()}, bycatch is off for it"
                               if lang == "en" else
                               f"Слишком много слов улова для {NETWORKS[net].name()} — улов в этой сети выключен")
                    emit({"type": "error", "message": message, "fatal": False})
                    continue
                gpu_targets[net] = merged
            active_catch[net] = config

    # ETH без GPU: ethvanity (Rust, CPU) — по тем же целям «начало:конец», что и GPU
    # («где угодно» он не умеет — тогда перебор на Python).
    eth_tool_path: Optional[str] = None
    eth_tool_name: Optional[str] = None
    eth_targets: Optional[List[str]] = None
    if not fake_found_interval and "eth" in networks and "eth" not in gpu_nets and parsed["eth"]:
        eth_targets = rules.targets("eth", parsed["eth"])
        if eth_targets and any(t.startswith(("*", "?", "=")) for t in eth_targets):
            eth_targets = None
        ethvanity_path = find_ethvanity() if eth_targets else None
        if ethvanity_path:
            eth_tool_path, eth_tool_name = ethvanity_path, "ethvanity"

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
            args=(networks, result_queue, stats_counter, fake_found_interval),
            daemon=True,
        )
        t.start()
        procs.append(t)
        effective_workers = 1
    else:
        worker_pool = worker_override if worker_override else (os.cpu_count() or 8)

        if gpu_nets:
            t = threading.Thread(target=metal_eth_worker, daemon=True, args=(
                gpu_path, {n: gpu_targets[n] for n in gpu_nets if n in gpu_targets}, result_queue, stats_counter,
                stop_event, gpu_limits, split_key, avatar_spec, active_catch))
            t.start()
            procs.append(t)
            effective_workers += 1
        if sol_on_gpu:
            t = threading.Thread(target=metal_sol_worker, daemon=True, args=(
                gpu_path, gpu_targets["sol"], result_queue, stats_counter, stop_event, gpu_limits, active_catch))
            t.start()
            procs.append(t)
            effective_workers += 1
        if eth_tool_name == "ethvanity":
            t = threading.Thread(target=ethvanity_worker, daemon=True, args=(
                eth_tool_path, result_queue, stats_counter, stop_event, eth_targets,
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
                        args=(net, result_queue, stats_counter, i, split_key, specs_by_net, lang),
                    )
                else:
                    p = mp.Process(
                        target=cpu_worker_with_rules,
                        args=(net, result_queue, stats_counter, i, specs_by_net, lang, avatar_spec),
                    )
                p.start()
                procs.append(p)
            effective_workers += workers

    workers_total = effective_workers

    emit({
        "type": "started",
        "networks": networks,
        "networks_full": {n: NETWORKS[n].name() for n in networks},
        "preset": "rules",
        "preset_desc": conditions_text(specs_by_net, lang),
        "cpu_count": os.cpu_count() or 0,
        "workers_total": workers_total,
        "gpu": gpu_info,
        "fake": bool(fake_found_interval),
        "bycatch": bool(active_catch),
        "bycatch_networks": sorted(active_catch),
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
# Каталог для приложения
# ============================================================================

ALPHABET_SIZES = {"sol": 58, "eth": 16, "trx": 58, "ton": 64, "btc": 32, "btc1": 58}
# Длина адреса без того, что есть у всех адресов сети (0x, T, 1, bc1q, UQ) —
# это та часть, на которую смотрят правила (rules.body).
BODY_LENGTHS = {"sol": 44, "eth": 40, "trx": 33, "ton": 46, "btc": 38, "btc1": 33}


def emit_presets() -> None:
    """Самоописание для UI: сети, шаблоны условий и слова по сетям, настройки
    улова по умолчанию — чтобы не дублировать и не рассинхронизировать эти
    списки в Swift-коде. Описания и редкость правил считает приложение."""
    emit({
        "type": "presets",
        "network_order": list(NETWORKS.keys()),
        "networks": {k: NETWORKS[k].name() for k in NETWORKS},
        "alphabet_sizes": ALPHABET_SIZES,
        "body_lengths": BODY_LENGTHS,
        "templates": rules.TEMPLATES,
        "words": rules.WORDS,
        "bycatch_defaults": bycatch.DEFAULTS,
        "default_words": sorted({w for words in rules.WORDS.values() for w in words}),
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

    if not positional:
        emit({
            "type": "error",
            "message": "usage: bridge.py <networks> [--rule <net>:<rule> ...] [--fake-found <seconds>] [--workers <n>]",
            "fatal": True,
        })
        sys.exit(1)

    networks_arg = positional[0].lower()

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

    try:
        specs_by_net = rule_args(args, networks)
        catch = catch_args(args, networks)
    except ValueError as error:
        emit({"type": "error", "message": str(error), "fatal": True})
        sys.exit(1)

    engine_pref = args[args.index("--engine") + 1] if "--engine" in args and args.index("--engine") + 1 < len(args) else "auto"
    generate_vanity_json(networks, specs_by_net, fake_found_interval, worker_override,
                          lang=lang, split_key=split_key, engine_pref=engine_pref,
                          gpu_limits=gpu_limit_args(args), avatar_spec=avatar_spec, catch=catch)


def _values(args: List[str], flag: str) -> List[str]:
    return [args[i + 1] for i, a in enumerate(args[:-1]) if a == flag]


def rule_args(args: List[str], networks: List[str]) -> Dict[str, List[str]]:
    """Условия из --rule <сеть>:<правило>; без них — --custom «режим:паттерн»
    для всех сетей или шаблоны сетей (rules.TEMPLATES)."""
    specs: Dict[str, List[str]] = {}
    for raw in _values(args, "--rule"):
        net, _, spec = raw.partition(":")
        if net not in NETWORKS:
            raise ValueError(f"unknown network in --rule {raw}")
        specs.setdefault(net, []).append(rules.parse(spec).spec)
    if specs:
        return specs
    custom = _values(args, "--custom")
    if custom:
        mode, _, pattern = custom[0].partition(":")
        if pattern.strip():
            return custom_to_rules(networks, pattern.strip(), mode.strip().lower(), "--custom-case" in args)
    return {net: list(rules.TEMPLATES.get(net, [])) for net in networks}


def catch_args(args: List[str], networks: List[str]) -> Dict[str, "rules.Bycatch"]:
    """Улов: --catch <сеть>:<длина серии> (0 — без серий), --catch-word <сеть>:<слово>;
    --bycatch без них — настройки по умолчанию (bycatch.DEFAULTS)."""
    catch: Dict[str, "rules.Bycatch"] = {}
    for raw in _values(args, "--catch"):
        net, _, run = raw.partition(":")
        if net not in bycatch.DEFAULTS:
            raise ValueError(f"no bycatch for network {net}")
        catch[net] = rules.Bycatch(net, max(0, min(int(run or 0), rules.MAX_RUN)))
    for raw in _values(args, "--catch-word"):
        net, _, word = raw.partition(":")
        if net in catch and word:
            catch[net].words = catch[net].words + (word,)
    if not catch and "--bycatch" in args:
        catch = {net: bycatch.default_config(net) for net in bycatch.defaults_on() if net in networks}
    return {net: c for net, c in catch.items() if net in networks}


if __name__ == "__main__":
    main()
