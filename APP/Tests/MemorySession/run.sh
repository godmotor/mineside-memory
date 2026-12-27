#!/bin/bash
# M1 会话主干验收台（app-core 线）
#
#   bash APP/Tests/MemorySession/run.sh
#
# 六段：
#   1 编译          —— xcrun swiftc 直编（-disable-sandbox + 模块缓存重定向进工作区）
#   2 词典自检      —— 从 DevelopTools/rag 重新生成基础词典 + 普通偏好扩展，与 Cells/Memory 资源逐字节比对（不许手抄/挑词）
#   3 起假后端      —— 本地 SSE 服务端（验「取消后上游真断连」+「图片不被静默丢」）
#   4 跑验收台      —— 十七节断言（记忆写入/召回/隔离/删除/停止/埋点/图片/事件层/
#                        分类路由/摘要压缩/N4 库增长/只读外观/四条反例自检）
#   5 消解对拍      —— Swift SlotResolver vs Python resolve_slot 逐条一致
#   6 反例自检      —— 注入必失败断言 + 复核四条反例的产物（门控必须能失败）
set -euo pipefail
cd "$(dirname "$0")"

APP_DIR="$(cd ../.. && pwd)"
ROOT="$(cd "$APP_DIR/.." && pwd)"
SRC="$APP_DIR/Mineside"
# 每次验收在 Hermes scratch 下新建独立工作区；不清理/复用仓库内已有的验证产物。
SCRATCH_ROOT="${MINESIDE_TEST_SCRATCH:-${TMPDIR:-/tmp}}"
mkdir -p "$SCRATCH_ROOT"
export TMPDIR="$SCRATCH_ROOT"
RUN_DIR="$(mktemp -d "$SCRATCH_ROOT/mineside-memorysession.XXXXXX")"
echo "RUN_DIR=$RUN_DIR"
CACHE="$RUN_DIR/mcache"
OUT="$RUN_DIR"
WORK="$RUN_DIR/work"
ART="$WORK/artifacts"
mkdir -p "$CACHE" "$WORK" "$ART"
export CLANG_MODULE_CACHE_PATH="$CACHE"
export SWIFT_MODULE_CACHE_PATH="$CACHE"

# 编译清单在 sources.env（O-14）：run.sh 不再手抄一长串 .swift。
# 那串清单以前散在 14 个文件里，谁改了共享文件、谁的清单就静默过期（踩过 5 次）。
source sources.env

# 定向回归先于整台编译运行，避免无关的共享源清单漂移遮住抽取测试。
echo "==> 定向事件抽取回归（LoCoMo 长轮）"
xcrun swiftc -disable-sandbox -module-cache-path "$CACHE" \
    -o "$OUT/event-extraction" \
    "$SRC/Cells/Memory/FactExtractor.swift" \
    "$SRC/Cells/Memory/MemoryRouter.swift" \
    EventExtractionHarness.swift
"$OUT/event-extraction"

echo "==> 定向摘要表示回归（双侧 + 有界）"
xcrun swiftc -disable-sandbox -module-cache-path "$CACHE" \
    -o "$OUT/summary-extraction" \
    "$SRC/Cells/Memory/MemorySummarizer.swift" \
    SummaryExtractionHarness.swift
"$OUT/summary-extraction"

echo "==> 定向摘要渲染预算回归（剥离标记后十三条完整候选 + 有界）"
xcrun swiftc -disable-sandbox -module-cache-path "$CACHE" \
    -o "$OUT/summary-prompt-budget" \
    "$SRC/Cells/Memory/MemorySummarizer.swift" \
    "$SRC/Cells/Memory/MemoryPrompt.swift" \
    SummaryPromptBudgetHarness.swift
"$OUT/summary-prompt-budget"

echo "==> 定向查询 trigram 回归（长问句 + 中英混合）"
xcrun swiftc -disable-sandbox -module-cache-path "$CACHE" -o "$OUT/query-trigram" "$SRC/Cells/Memory/MemoryStore.swift" QueryTrigramHarness.swift -lsqlite3
"$OUT/query-trigram"

echo "==> 定向摘要排序回归（FTS 池内整词 + 原样渲染）"
# 仅为定向台从共享组取当前 Cells/Memory 切片；不改下面的全量 SOURCES。
focused_memory_sources=()
for rel in "${SRC_MEMORY[@]}"; do
    case "${rel##*/}" in
        MemoryInspector.swift|ChatMemoryAdapter.swift) continue ;; # 依赖 App UI
    esac
    case "$rel" in Services/Memory/*) rel="Cells/Memory/${rel#Services/Memory/}" ;; esac
    focused_memory_sources+=( "$SRC/$rel" )
done
for rel in "${SRC_PERSISTENCE[@]}"; do
    if [ "${rel##*/}" = PersistenceStore.swift ]; then focused_memory_sources+=( "$SRC/$rel" ); fi
done
xcrun swiftc -parse-as-library -disable-sandbox -module-cache-path "$CACHE" \
    -o "$OUT/summary-ranking" "${focused_memory_sources[@]}" SummaryRankingHarness.swift -lsqlite3
"$OUT/summary-ranking" "$SRC/Cells/Memory"

echo "==> 定向事件召回回归（家人参与不等于偏好槽位）"
mkdir -p "$WORK/family-event-recall"
xcrun swiftc -parse-as-library -disable-sandbox -module-cache-path "$CACHE" \
    -o "$OUT/family-event-recall" "${focused_memory_sources[@]}" FamilyEventRecallHarness.swift -lsqlite3
"$OUT/family-event-recall" "$SRC/Cells/Memory" "$WORK/family-event-recall"

echo "==> 定向因果词表与跨词召回回归（读↔书等动作—对象关系）"
xcrun swiftc -parse-as-library -disable-sandbox -module-cache-path "$CACHE" \
    -o "$OUT/causal-lexicon" "${focused_memory_sources[@]}" CausalLexiconHarness.swift -lsqlite3
"$OUT/causal-lexicon" "$SRC/Cells/Memory"

echo "==> 定向抽取器词法/语法回归（小时候最爱读/限定词对齐）"
xcrun swiftc -parse-as-library -disable-sandbox -module-cache-path "$CACHE" \
    -o "$OUT/extractor-grammar" "${focused_memory_sources[@]}" ExtractorGrammarHarness.swift -lsqlite3
"$OUT/extractor-grammar" "$SRC/Cells/Memory"

echo "==> 1/6 编译验收台"
# -disable-sandbox：swift-plugin-server 自己要套 sandbox-exec，DSH 沙箱内会失败
xcrun swiftc -disable-sandbox \
    -module-cache-path "$CACHE" \
    -o "$OUT/verify" \
    "${SOURCES[@]}" "${LOCAL_SOURCES[@]}"

echo "==> 2/6 词典自检：从 DevelopTools/rag 重新生成，与仓内资源逐字节比对"
python3 -I gen_memory_lexicon.py "$ART/lexicon_regen" >"$ART/lexicon_regen.log" 2>&1 || {
    echo "❌ 词典重新生成失败"; cat "$ART/lexicon_regen.log"; exit 1; }
cat "$ART/lexicon_regen.log"
for f in slots_closed_set.tsv objects_taxonomy.tsv value_align.tsv memory_slot_extensions.tsv memory_slot_extensions.manifest.json; do
    if ! cmp -s "$ART/lexicon_regen/$f" "$SRC/Cells/Memory/$f"; then
        echo "❌ $f 与生成结果不一致：Cells/Memory 资源与词表源不一致（不许手抄/按语料挑词）"
        exit 1
    fi
    echo "  ✅ $f 与生成结果逐字节一致 ($(wc -c < "$SRC/Cells/Memory/$f") B)"
done

echo "==> 词典自检：因果词表重新生成并逐字节比对"
python3 -I "$ROOT/DevelopTools/causal_lexicon.py" "$ART/causal_regen" >"$ART/causal_regen.log" 2>&1 || {
    echo "❌ 因果词表重新生成失败"; cat "$ART/causal_regen.log"; exit 1; }
cat "$ART/causal_regen.log"
if ! cmp -s "$ART/causal_regen/causal_lexicon.tsv" "$SRC/Cells/Memory/causal_lexicon.tsv"; then
    echo "❌ causal_lexicon.tsv 与生成结果不一致：Cells/Memory 资源与词表源不一致（不许手抄/按语料挑词）"
    exit 1
fi
echo "  ✅ causal_lexicon.tsv 与生成结果逐字节一致 ($(wc -c < "$SRC/Cells/Memory/causal_lexicon.tsv") B)"

echo "==> 3/6 起本地假后端（SSE 慢流 + 不支持视觉的端点）"
PORT="$(python3 -I -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
STATUS="$ART/sse_status.json"
python3 -I sse_server.py "$PORT" "$STATUS" >"$ART/sse_server.log" 2>&1 &
SSE_PID=$!
cleanup() { kill "$SSE_PID" 2>/dev/null || true; }
trap cleanup EXIT
for _ in $(seq 1 40); do
    if python3 -I -c "
import socket,sys
s=socket.socket(); s.settimeout(0.2)
sys.exit(0 if s.connect_ex(('127.0.0.1',$PORT))==0 else 1)
" 2>/dev/null; then break; fi
    sleep 0.1
done
echo "  假后端 127.0.0.1:$PORT (pid $SSE_PID)"

echo "==> 4/6 跑验收台"
MINESIDE_SSE_PORT="$PORT" MINESIDE_SSE_STATUS="$STATUS" \
    "$OUT/verify" "$ROOT" "$WORK"

echo "==> 5/6 槽位消解对拍（Swift vs Python 唯一事实源）"
python3 -I check_slot_resolution.py "$ROOT/DevelopTools/rag" "$ART/slot_resolution.json"

echo "==> 6/6 反例自检：注入必失败断言，断言门控真的会红"
set +e
MINESIDE_SELFTEST_INJECT_FAILURE=1 MINESIDE_SSE_PORT="$PORT" MINESIDE_SSE_STATUS="$STATUS" \
    "$OUT/verify" "$ROOT" "$WORK" >"$OUT/selftest.log" 2>&1
INJECT_STATUS=$?
set -e
if [ "$INJECT_STATUS" -eq 0 ]; then
    echo "❌ 反例自检失败：注入失败后验收台仍以 0 退出 → 判据恒真，整台验收无效"
    exit 1
fi
if ! grep -q "注入的必失败断言" "$OUT/selftest.log"; then
    echo "❌ 反例自检失败：验收台以非 0 退出，但看不出是注入的那条断言导致（可能崩了）"
    tail -15 "$OUT/selftest.log"
    exit 1
fi
echo "  ✅ 注入失败后退出码 ${INJECT_STATUS}，且失败清单里有那条注入断言"

# 反例自检的第二条：把「召回判据」单独拎出来，确认它在抽取器空转时确实为假
NEG=$(python3 -I -c "
import json,pathlib
p = pathlib.Path('$ART/falsifiability.json')
d = json.loads(p.read_text())
print('PASS' if (d['positive_recall'] and not d['negative_recall']) else 'FAIL')
")
if [ "$NEG" != "PASS" ]; then
    echo "❌ 反例自检失败：正例/反例的召回判据没有出现「成立 → 失败」的落差"
    cat "$ART/falsifiability.json"; exit 1
fi
echo "  ✅ 反例自检：同一判据在正常抽取下成立、在抽取器空转下失败"

# 反例自检的第三组：长程三件。**复核产物里的数字**，不是重跑断言——
# 意思是「红在哪一条、红到多少」这句话必须能拿产物对上，避免只留下一句"已自检"。
LONGCHECK=$(python3 -I -c "
import json,pathlib
out = pathlib.Path('$ART')
longr = json.loads((out / 'long_range.json').read_text())
routing = json.loads((out / 'routing.json').read_text())
checks = {
  # 关掉压缩 → prompt 记忆块必须越界（比值与绝对值两条都要越）
  'ctrl_block_over_ratio': longr['ctrl_block_120'] / max(longr['ctrl_block_20'], 1) > longr['block_ratio_bound'],
  'ctrl_block_over_abs':   longr['ctrl_block_120'] > longr['absolute_block_bound'],
  # 开着压缩 → 两条都不越（否则判据恒假，等于没判）
  'treat_block_under':     longr['treat_block_120'] <= longr['absolute_block_bound'],
  # 旧轮次仍可召回（第 1 轮的内容在 prompt 里回得来）
  'turn1_recallable':      bool(longr['treat_prompt_has_turn1']),
  # 压缩不是堆积：摘要行数 < 轮数且 > 0
  'compressed_not_piled':  0 < longr['treat_summaries_120'] < 120,
  # 路由写错 → 不串层判据必须为假
  'routing_good':          bool(routing['layered_ok']),
  'routing_wrong_red':     not bool(routing['wrong_router_ok']),
}
bad = [k for k, v in checks.items() if not v]
print('PASS' if not bad else 'FAIL ' + ','.join(bad))
")
if [ "$LONGCHECK" != "PASS" ]; then
    echo "❌ 长程反例自检失败：$LONGCHECK"
    cat "$ART/long_range.json"; cat "$ART/routing.json"; exit 1
fi
echo "  ✅ 长程反例自检：压缩关→块越界、压缩开→块在界内、第 1 轮可召回、路由写错→不串层为假"

# 反例自检的第四组：N3 诚实负分支（O-17）。同样**复核产物里的数字**。
NEGCHECK=$(python3 -I -c "
import json,pathlib
d = json.loads((pathlib.Path('$ART') / 'honest_negative.json').read_text())
nv = d['negatives']; pv = d['positives']
checks = {
  # 库外探针集：≥6 条、其中硬负例 ≥3、命中经历意图的 ≥2
  'probe_count':      len(nv) >= 6,
  'hard_count':       len([n for n in nv if n['hard']]) >= 3,
  'intent_count':     len([n for n in nv if n['intent']]) >= 2,
  # 每条库外探针：检索段里不能出现**超出允许集**的库内特征词
  # （.slotOnly 那条允许出现它点名那个槽位的值；其余一律不许出现任何库内特征词）
  'no_leak':          all(set(n['leaked']) <= set(n['allowed_tokens']) for n in nv),
  # 期望「整条空」的那些，检索段必须一字不差就是诚实负分支
  'empty_is_negative': all(n['section'] == '（本轮无相关检索结果）'
                           for n in nv if n['expect_kind'] == 'empty'),
  # 反向对照：库内问题必须带回库内内容（只有 0 不算测量）
  'reverse_control':  all(p['tokens'] for p in pv),
  # 反例：闸门关掉后成片泄漏（判据不是恒真），且时间路反例单独成立
  'gate_off_red':     d['gate_off_leak_count'] >= 6,
  'timepath_off_red': d['gate_off_intent_leak_count'] >= 2,
  # 端到端：经 VM 发出去的那条 prompt 的检索段也是负分支
  'e2e_clean':        d['e2e_clean'] > 0 and not d['e2e_leaks'],
  # 词面重叠分不开两类（这是「闸门为什么不是词面阈值」的实测依据）
  'lexical_inseparable': d['positive_overlap_min'] < d['negative_overlap_max'],
}
bad = [k for k, v in checks.items() if not v]
print('PASS' if not bad else 'FAIL ' + ','.join(bad))
")
if [ "$NEGCHECK" != "PASS" ]; then
    echo "❌ N3 诚实负分支自检失败：$NEGCHECK"
    python3 -I -c "
import json,pathlib
d = json.loads((pathlib.Path('$ART')/'honest_negative.json').read_text())
for n in d['negatives']:
    print(' ', n['query'], '→ hits', n['hits'], 'leaked', n['leaked'])
"
    exit 1
fi
echo "  ✅ N3 负分支反例自检：库外探针逐条不泄漏、反向对照带回库内内容、闸门关掉成片泄漏、时间路反例成立"

echo ""
echo "✅ ALL PASS（APP/Tests/MemorySession）"
