#!/bin/bash
# 记忆检索的**分档回归**（需求 §4.3 N2 后半：「不能靠杀改写题来实现（L2 不得因此掉）」）。
#
#   bash scripts/verify-memory-tiers.sh
#
# 为什么单开一个台子（而不是并进 APP/Tests/MemorySession）：
#   · 那条线验的是 N1/N3/N4（写入 / 诚实负分支 / 长程有界），**N2 后半没人在看**（O-18）；
#   · 本台只问一件事：**N3 那道闸门有没有把改写题一起挡掉**。
# 它只读 APP/**、不改任何产品代码，也不动别人的 run.sh。
#
# ## 判据（数字全从脚本输出取，不手抄）
#   P1 档定义前置：字面题含闭集标签、改写题一个都不含
#   J1 非退化    ：对照臂两档都得有命中（否则下限是空集）
#   J2 **不挤掉**：生产臂 R@1 **逐档 ≥** 对照臂 —— **下限取自对照臂**（= 加闸门之前的行为），
#                  不是我们挑的数（O-16 的教训：阈值不能取自别的状态的观测值）
#   J3 逐条不漏  ：对照臂命中的每一条，生产臂也必须命中
#   J4 改写题真的绕开字面路：裸 BM25 拿不到正确事实（否则它不该算改写题）
#   + 两条反例自检（档定义能被打假 / 变量确实只有闸门）
#
# 绝对召回率**只报数、不设门槛**：App 侧没有 L2 的绝对值基准，要设门槛需要 RAG 线的分档产物。
#
# 按 bash 3.2 写（macOS 自带）：不用 mapfile、不依赖空数组展开。
set -uo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"
APP_DIR="$ROOT/APP"
BENCH="$APP_DIR/Tests/MemorySession"
CACHE="$APP_DIR/.build-dd/mcache"
OUT="$APP_DIR/.build-dd/verify-memory-tiers"
WORK="$OUT/work"

rm -rf "$OUT"; mkdir -p "$CACHE" "$OUT" "$WORK"
export CLANG_MODULE_CACHE_PATH="$CACHE"
export SWIFT_MODULE_CACHE_PATH="$CACHE"

# ── 编译清单从**别人那台子**的清单文件里取，不在这儿重抄一份 ────────────────────
#
# 坑（本项目踩过）：验收台的 swiftc 清单是逐文件列举的，谁改了什么文件，谁的清单就静默过期。
# **手抄一份必然腐烂**，所以直接读 `APP/Tests/MemorySession/sources.env` —— 那台子自己
# source 的**同一份**清单（O-14 收敛之后，清单只有一个事实源）。
# 旧写法是 `sed` 从 run.sh 的 swiftc 块里刨 `"$SRC/xxx.swift"`：形状一改就抽空 ——
# 现在改成 source 那份清单，形状变了也不会静默抽空，下面那条下限仍在。
LIST="$OUT/sources.txt"
( cd "$BENCH" && source ./sources.env >/dev/null 2>&1 && for f in "${SOURCES[@]}"; do echo "$f"; done ) > "$LIST"
N_SRC=$(wc -l < "$LIST" | tr -d ' ')
if [ "$N_SRC" -lt 20 ]; then
    echo "❌ 从 $BENCH/sources.env 取编译清单失败（只取到 $N_SRC 个文件）"
    echo "   它大概被改过形状或坏了。本台宁可红，也不手抄一份会腐烂的清单。"
    exit 1
fi
echo "编译清单：从 APP/Tests/MemorySession/sources.env 取到 $N_SRC 个 APP 源文件"

ARGS=()
while IFS= read -r abs; do
    ARGS+=("$abs")            # 清单里已经是绝对路径（由那份 sources.env 展开）
done < "$LIST"

echo "==> 1/2 编译探针（xcrun swiftc，$N_SRC 个 APP 源 + 别人台子的 Stubs.swift + HeadlessChatStubs.swift + 本台 main.swift）"
xcrun swiftc -disable-sandbox \
    -module-cache-path "$CACHE" \
    -o "$OUT/probe" \
    "${ARGS[@]}" \
    "$BENCH/Stubs.swift" \
    "$BENCH/HeadlessChatStubs.swift" \
    "$(dirname "$0")/memory-tier-probe/main.swift"
if [ $? -ne 0 ]; then
    echo "❌ 探针编译失败"
    exit 1
fi

echo
echo "==> 2/2 跑分档回归"
"$OUT/probe" "$ROOT" "$WORK"
STATUS=$?
if [ "$STATUS" -eq 0 ]; then
    echo "✅ ALL PASS（scripts/verify-memory-tiers.sh）"
else
    echo "❌ 分档回归失败（exit ${STATUS}）"
fi
exit "$STATUS"
