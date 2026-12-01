"""
Консольный генератор vanity-адресов. ETH и TRON ищутся теми же движками, что и
в приложении (видеокарта — metalvanity-evm, без неё для ETH — ethvanity),
остальные сети и условия — CPU-процессами на Python.
"""
import asyncio
import ctypes
import multiprocessing as mp
import os
import sys
import threading
import time
from datetime import datetime
from multiprocessing import Queue, Value
from pathlib import Path
from typing import List

from eth import ETH
from networks import NETWORKS
import rules

try:
    from web3 import Web3
    _TO_CHECKSUM = Web3.to_checksum_address
except ImportError:
    _TO_CHECKSUM = None

# Куда сохраняются находки. Приложение передаёт постоянную папку
# (~/Library/Application Support/VanityForge/results) через переменную
# окружения — внутри .app их хранить нельзя: пересборка бандла стирает его
# целиком. Путь абсолютный, чтобы filepath в событиях открывался откуда угодно.
RESULTS_DIR = Path(os.environ.get("VANITYFORGE_RESULTS_DIR") or "results").absolute()
STATS_UPDATE_INTERVAL = 2

def save_result(
    network_name: str, address: str, private_key: str,
    matched: List[str], conditions_str: str,
) -> str:
    if len(matched) == 1:
        folder_name = matched[0].replace(":", "_").replace("/", "_")
    else:
        folder_name = "combo"
    save_dir = RESULTS_DIR / network_name / folder_name
    save_dir.mkdir(parents=True, exist_ok=True)
    timestamp = datetime.now().strftime("%Y%m%d_%H%M%S")
    safe_addr = address[:12].replace("/", "_").replace(":", "_")
    filename = f"{timestamp}_{safe_addr}.txt"
    filepath = save_dir / filename
    with open(filepath, "w") as f:
        f.write(f"Network:    {NETWORKS[network_name].name()}\n")
        f.write(f"Address:    {address}\n")
        f.write(f"Private:    {private_key}\n")
        f.write(f"Conditions: {conditions_str}\n")
        f.write(f"Found:      {datetime.now().strftime('%Y-%m-%d %H:%M:%S')}\n")
    return str(filepath)


def show_result(
    found_count: int, network_name: str,
    address: str, private_key: str,
    conditions_str: str, matched: List[str],
    filepath: str,
):
    """Вывод результата с проверкой баланса."""
    balance_line = ""
    if network_name == "eth":
        try:
            balances = asyncio.run(ETH().get_all_balances(address))
            if balances:
                parts = [f"{v:.6f} {k}" for k, v in sorted(balances.items(), key=lambda x: -x[1])]
                balance_line = f"💰 Balance:    {' | '.join(parts)}"
            else:
                balance_line = "💰 Balance:    N/A (RPC error)"
        except:
            balance_line = "💰 Balance:    N/A (RPC error)"

    network_full = NETWORKS[network_name].name()
    if network_name == "eth" and _TO_CHECKSUM:
        checksum_addr = _TO_CHECKSUM(address)
    else:
        checksum_addr = ""

    print(f"\n\n{'='*80}")
    print(f"  НАЙДЕН #{found_count} | {network_full}")
    print(f"{'='*80}")
    print(f"  Address:    {address}")
    if checksum_addr and checksum_addr != address:
        print(f"  Checksum:   {checksum_addr}")
    print(f"  Private:    {private_key[:20]}...{private_key[-8:]}")
    print(f"  Conditions: {conditions_str}")
    if balance_line:
        print(f"  {balance_line}")
    print(f"  Saved:      {filepath}")
    print(f"{'='*80}\n")


# ============================================================
# CPU workers (same as v2)
# ============================================================

def cpu_worker(
    network_name: str,
    result_queue: "mp.Queue",
    stats_counter: "mp.Value",
    worker_id: int,
):
    """CPU воркер для сетей без GPU: условия — rules.ACTIVE (ставит вызывающий)."""
    network = NETWORKS[network_name]
    table = rules.ACTIVE.get(network_name, {})
    attempts = 0

    while True:
        attempts += 1
        try:
            address, private_key = network.generate()
        except Exception:
            continue

        matched = [name for name, (_, pred) in table.items() if pred(address)]
        if matched:
            result_queue.put((network_name, address, private_key, matched, attempts))

        if attempts % 1000 == 0:
            with stats_counter.get_lock():
                stats_counter.value += 1000


# ============================================================
# Stats
# ============================================================

def stats_monitor(
    stats_counter: "mp.Value",
    networks: List[str],
    workers_total: int,
    stop_event: threading.Event,
):
    start_time = time.time()
    last_count = 0

    while not stop_event.is_set():
        time.sleep(STATS_UPDATE_INTERVAL)
        current = stats_counter.value
        elapsed = time.time() - start_time
        if elapsed > 0:
            delta = current - last_count
            speed = delta / STATS_UPDATE_INTERVAL
            total = f"{current:,}".replace(",", " ")
            spd = f"{int(speed):,}".replace(",", " ")
            nets = ", ".join([NETWORKS[n].name() for n in networks])
            print(
                f"\r\033[K  {total} addr | {spd} addr/s | {int(elapsed)}s | {workers_total} workers ({nets})",
                end="", flush=True,
            )
            last_count = current


# ============================================================
# Main
# ============================================================

def generate_vanity(networks: List[str], condition: str = "all"):
    """condition — правила rules.py через запятую (run:edge:9,word:Moon) для всех
    сетей или «all» — шаблоны каждой сети (rules.TEMPLATES)."""
    if condition == "all":
        specs = {net: list(rules.TEMPLATES.get(net, [])) for net in networks}
    else:
        try:
            parsed = [rules.parse(s) for s in condition.split(",") if s.strip()]
        except ValueError as error:
            print(f"Ошибка: {error}")
            return
        specs = {net: [r.spec for r in parsed] for net in networks}
    rules.install(specs)

    # Движки — из bridge.py (импорт здесь: bridge сам импортирует этот модуль).
    import bridge

    gpu_path = bridge.find_gpu_eth()
    gpu = {}
    if gpu_path:
        for net in networks:
            if net != "ton" and specs.get(net):
                found = rules.targets(net, [rules.parse(s) for s in specs[net]])
                if found:
                    gpu[net] = found
    gpu_sol = gpu.pop("sol", None)
    ethvanity_path = bridge.find_ethvanity() if "eth" in networks and "eth" not in gpu else None
    eth_targets = rules.targets("eth", [rules.parse(s) for s in specs["eth"]]) if ethvanity_path and specs.get("eth") else None
    if eth_targets and any(t.startswith(("*", "=")) for t in eth_targets):
        eth_targets = None
    accelerated = set(gpu) | ({"sol"} if gpu_sol else set()) | ({"eth"} if eth_targets else set())
    cpu_nets = [n for n in networks if n not in accelerated]

    print(f"  Условия: {'; '.join(desc for t in rules.ACTIVE.values() for desc, _ in t.values())}")
    print(f"  Сети: {', '.join(NETWORKS[n].name() for n in networks)}")
    print(f"  CPU: {os.cpu_count()} ядер")
    if gpu or gpu_sol:
        print(f"  Видеокарта: {', '.join(list(gpu) + (['sol'] if gpu_sol else []))}")
    if eth_targets:
        print("  ETH: ethvanity (CPU)")

    RESULTS_DIR.mkdir(exist_ok=True)

    result_queue: Queue = mp.Queue()
    stats_counter = Value(ctypes.c_ulonglong, 0)
    stop_event = mp.Event()

    procs = []

    if gpu:
        t = threading.Thread(target=bridge.metal_eth_worker, daemon=True,
                             args=(gpu_path, gpu, result_queue, stats_counter, stop_event))
        t.start()
        procs.append(t)
    if gpu_sol:
        t = threading.Thread(target=bridge.metal_sol_worker, daemon=True,
                             args=(gpu_path, gpu_sol, result_queue, stats_counter, stop_event))
        t.start()
        procs.append(t)
    if eth_targets:
        t = threading.Thread(target=bridge.ethvanity_worker, daemon=True,
                             args=(ethvanity_path, result_queue, stats_counter, stop_event, eth_targets))
        t.start()
        procs.append(t)

    # CPU-процессы на Python — для сетей, которые движки не покрыли
    for net in cpu_nets:
        workers = max(1, (os.cpu_count() or 8) // len(cpu_nets))
        for i in range(workers):
            p = mp.Process(target=bridge.cpu_worker_with_rules, args=(net, result_queue, stats_counter, i, specs))
            p.start()
            procs.append(p)

    total_workers = len(procs)
    print(f"  Всего воркеров: {total_workers}")
    print(f"\n  Запуск (Ctrl+C для выхода)...\n")

    # Статистика (в основном процессе, чтобы не было гонок с print)
    def stats_loop():
        start_time = time.time()
        last_count = 0
        while not stop_event.is_set():
            time.sleep(STATS_UPDATE_INTERVAL)
            current = stats_counter.value
            elapsed = time.time() - start_time
            if elapsed > 0:
                delta = current - last_count
                speed = delta / STATS_UPDATE_INTERVAL
                total = f"{current:,}".replace(",", " ")
                spd = f"{int(speed):,}".replace(",", " ")
                nets = ", ".join([NETWORKS[n].name() for n in networks])
            print(
                f"\r\033[K  {total} addr | {spd} addr/s | {int(elapsed)}s | {total_workers} workers ({nets})",
                end="", flush=True,
            )
            last_count = current

    stats_thread = threading.Thread(target=stats_loop, daemon=True)
    stats_thread.start()

    found_count = 0
    try:
        while not stop_event.is_set():
            try:
                network_name, address, private_key, matched, _ = result_queue.get(timeout=0.5)
            except Exception:
                continue

            found_count += 1

            table = rules.ACTIVE.get(network_name, {})
            matched_desc = [table[n][0] for n in matched if n in table]
            conditions_str = "; ".join(matched_desc)

            filepath = save_result(network_name, address, private_key, matched, conditions_str)
            show_result(found_count, network_name, address, private_key, conditions_str, matched, filepath)

    except Exception:
        pass
    finally:
        stop_event.set()
        for p in procs:
            if isinstance(p, mp.Process):
                p.terminate()

        total = stats_counter.value
        print(f"\n\n  Финальная статистика:")
        print(f"    Проверено: {total:,} адресов")
        print(f"    Найдено:   {found_count}")
        if found_count > 0 and total > 0:
            print(f"    Редкость:  1 из {total // found_count:,}")


def main():
    if len(sys.argv) < 2:
        print("Использование:")
        print("  python3 python/main.py <сети> [условие]")
        print()
        print("Сети:")
        print("  sol     - Solana")
        print("  ton     - TON")
        print("  eth     - EVM: ETH, BSC, Polygon и т.п.")
        print("  trx     - Tron")
        print("  btc     - Bitcoin SegWit (bc1q…)")
        print("  btc1    - Bitcoin Legacy (1…)")
        print("  all     - Все сети")
        print()
        print("Условия — правила через запятую (без условия — шаблоны каждой сети):")
        print("  run:<где>:<N>        N одинаковых символов")
        print("  text:<где>:<текст>   текст (:cs в конце — с учётом регистра)")
        print("  word:<слово>         слово в начале или в конце")
        print("  где: start, end, edge (начало или конец), both (и там, и там), anywhere")
        print()
        print("Примеры:")
        print("  python3 python/main.py eth run:end:10          # ETH, на видеокарте")
        print("  python3 python/main.py trx run:start:7,word:Moon")
        return

    networks_arg = sys.argv[1].lower()
    preset = sys.argv[2] if len(sys.argv) > 2 else "all"

    if networks_arg == "all":
        networks = list(NETWORKS.keys())
    else:
        networks = [n.strip() for n in networks_arg.split(",")]
        invalid = [n for n in networks if n not in NETWORKS]
        if invalid:
            print(f"Ошибка: неизвестные сети {invalid}")
            print(f"Доступные: {list(NETWORKS.keys())}")
            return

    generate_vanity(networks, preset)


if __name__ == "__main__":
    main()
