#!/usr/bin/env python3
"""计算跨链套利的最小价差阈值（bps），并（可选）下发到 Reactive 合约。

对应 doc/arbitrage_threshold.md 的成本模型（简化版：固定假设 + 实时抓 gas）。

用法：
  set -a; source .env; set +a
  python3 offchain/arbitrage_threshold.py          # 只看计算结果
  python3 offchain/arbitrage_threshold.py --send   # 计算并下发 setMinSpreadBps
"""

import math
import os
import subprocess
import sys

# ---- 固定假设（demo 简化，见 doc 第四节）----
Q = 10 * 10**18                 # 单笔名义规模 10 枚 token（与 DEPLOY.md 的 capTrade 一致）
PRICE = 1.0                     # 初始价格 ≈ 1，NotionalValue ≈ Q
ETH_PRICE_A = 1.0               # numeraire 约掉，固定 1
ETH_PRICE_B = 1.0
REACT_PRICE = 1.0               # lREACT 折算（demo 固定 1）
P_SUCCESS = 0.9                 # 双腿均成交预估成功率
BRIDGE_FEE = 0
BRIDGE_GAS_SRC = 0
BRIDGE_GAS_DST = 0
N_BRIDGE = 1
PROFIT_MIN = 0                  # 最低期望净利润 Π_min
C_SUBSCRIPTION_PER_TX = 0       # 订阅费均摊（demo 0）
BUFFER_SLIPPAGE = 0
BUFFER_INVENTORY = 0
N_REACT = 4                     # 一轮套利 react 次数（2 价格信号 + 2 闭环确认）

GAS_USED_SWAP = 220_000         # TODO 实测：callback 执行 swap 的 gas（占位 220k）
GAS_USED_REACT = 250_000        # TODO 实测：触发那次 react 的 gas（占位 250k）
GAS_USED_CB = 100_000           # TODO 实测：callback proxy 投递 gas（占位 100k）
EXTRA_GAS_R = 100_000           # 已读链：系统合约 _extraGas=100000
COEFF_R = 1.0                   # 已读链：系统合约 _gasPriceCoeffPer1000=1000 → /1000=1.0
COEFF_CB = 1.1                  # 已读链：两链 proxy _gasPriceCoeffPer1000=1100 → /1000=1.1
EXTRA_GAS_CB_A = 150_000        # 已读链：Sepolia proxy _extraGas=150000
EXTRA_GAS_CB_B = 80_000         # 已读链：Unichain proxy _extraGas=80000

DEX_FEE_A = 3000                # 池费率（pips，3000 = 0.3% = 30 bps）
DEX_FEE_B = 3000


def cast(*args):
    """调用 cast，返回 stdout（去空白）。"""
    r = subprocess.run(["cast", *args], capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"cast {' '.join(args)} 失败: {r.stderr.strip()}")
    return r.stdout.strip()


def env(name):
    return os.environ.get(name, "")


def gas_price_1559(rpc):
    """EIP-1559：返回 (baseFee, priorityFee) wei。"""
    base = int(cast("block", "latest", "-r", rpc, "--field", "baseFeePerGas"), 0)
    try:
        prio = int(cast("rpc", "-r", rpc, "eth_maxPriorityFeePerGas"), 0)
    except Exception:
        prio = 1_000_000_000  # 1 gwei 兜底
    return base, prio


def main():
    sepolia_rpc = env("SEPOLIA_RPC_URL")
    unichain_rpc = env("UNICHAIN_RPC_URL")
    lasna_rpc = env("LASNA_RPC_URL")
    reactive = env("REACTIVE_ADDR")
    private_key = env("PRIVATE_KEY")

    for name, val in (("SEPOLIA_RPC_URL", sepolia_rpc), ("UNICHAIN_RPC_URL", unichain_rpc), ("LASNA_RPC_URL", lasna_rpc)):
        if not val:
            print(f"缺少环境变量 {name}，请先 source .env")
            return

    # ---- 实时抓 gas ----
    base_a, prio_a = gas_price_1559(sepolia_rpc)
    base_b, prio_b = gas_price_1559(unichain_rpc)
    base_r = int(cast("block", "latest", "-r", lasna_rpc, "--field", "baseFeePerGas"), 0)
    gasprice_r = base_r  # 简化：gasprice 用 basefee 代替

    # L1 数据费：demo 简化取 0（正式需调 GasPriceOracle 0x4200...000F getL1Fee）
    l1_fee_b = 0

    # ---- 各项成本（wei，原生币计价）----
    c_gas_a = (base_a + prio_a) * GAS_USED_SWAP * ETH_PRICE_A
    c_gas_b = ((base_b + prio_b) * GAS_USED_SWAP + l1_fee_b) * ETH_PRICE_B
    c_reactive_per = max(gasprice_r, base_r) * COEFF_R * (GAS_USED_REACT + EXTRA_GAS_R) * REACT_PRICE
    c_reactive = c_reactive_per * N_REACT
    # callback：目标链原生币，两条链各一次
    c_cb_a = (base_a + prio_a) * COEFF_CB * (GAS_USED_CB + EXTRA_GAS_CB_A) * ETH_PRICE_A
    c_cb_b = (base_b + prio_b) * COEFF_CB * (GAS_USED_CB + EXTRA_GAS_CB_B) * ETH_PRICE_B
    c_callback = c_cb_a + c_cb_b
    c_bridge = (BRIDGE_FEE + BRIDGE_GAS_SRC * ETH_PRICE_A + BRIDGE_GAS_DST * ETH_PRICE_B) / N_BRIDGE
    c_revert_avg = c_reactive_per + c_gas_a  # 保守：失败至少付一次 react + 一次 swap gas
    c_risk = (1 - P_SUCCESS) / P_SUCCESS * c_revert_avg + BUFFER_SLIPPAGE + BUFFER_INVENTORY

    total = c_gas_a + c_gas_b + c_reactive + c_callback + c_bridge + c_risk + PROFIT_MIN + C_SUBSCRIPTION_PER_TX

    notional = Q * PRICE
    dex_fee_bps = (DEX_FEE_A + DEX_FEE_B) // 100  # fee(pips)/100 = bps（3000 → 30 bps，整除）
    min_spread_bps = math.ceil(total / notional * 10000) + dex_fee_bps

    # ---- 输出 ----
    print(f"baseFee_A={base_a} priorityFee_A={prio_a}")
    print(f"baseFee_B={base_b} priorityFee_B={prio_b} l1DataFee_B={l1_fee_b}")
    print(f"basefee_R={base_r}")
    print(f"C_gas_A={c_gas_a:.0f}")
    print(f"C_gas_B={c_gas_b:.0f}")
    print(f"C_reactive={c_reactive:.0f} (x{N_REACT})")
    print(f"C_callback={c_callback:.0f} (x2)")
    print(f"C_bridge={c_bridge:.0f}")
    print(f"C_risk={c_risk:.0f}")
    print(f"TotalCostThreshold={total:.0f}")
    print(f"NotionalValue={notional:.0f}")
    print(f"minSpreadBps={min_spread_bps}")

    if "--send" in sys.argv:
        if not reactive or not private_key:
            print("缺少 REACTIVE_ADDR 或 PRIVATE_KEY，跳过下发")
            return
        print(f"下发 setMinSpreadBps({min_spread_bps}) 到 {reactive} ...")
        out = cast("send", "-r", lasna_rpc, reactive, "setMinSpreadBps(uint256)", str(min_spread_bps),
                   "--private-key", private_key)
        print(out)


if __name__ == "__main__":
    main()
