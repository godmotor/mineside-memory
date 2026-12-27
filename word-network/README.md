# Mineside 三语词网：C 词形索引

当前实现是可移植的 C11 索引核心，不依赖 Apple/Mineside 框架。

## 设计

- 中、日、英共用一棵按原始 UTF-8 字节逐位（每字节高位到低位）展开的 bit-prefix trie；词形键不带语言前缀。
- 同一字串在终止节点挂多条 posting。每条 posting 保存 `const wn_lexical_entry_t *`，目标记录含语言、稳定 ID、词形、词元、读音、词性和释义；语言过滤读取目标结构体，不靠拆分 trie。
- 每个义项可用词形、词元、读音等多个键指向；同一键可对应跨语言同形词或多个义项。`WN_KEY_WORDFORM` / `LEMMA` / `READING` 会核对键与结构体字段完全相同；额外拼写使用 `WN_KEY_ALIAS` 显式插入。
- trie 拥有自己的节点/posting；词义结构体和其中的字符串由调用方拥有，地址必须在索引销毁前保持稳定。持久化只写稳定 ID，不写内存指针。API 不提供内部线程同步。
- 只接受严格有效的 UTF-8；首版不做 Unicode 规范化。规范化或别名需要作为额外键显式插入。
- 当前 trie 未压缩：每条唯一键路径按位分支，长词/大词典的内存应在完整语料导入前实测；未导入完整 Oxford/Wn-Ja/JMdict 数据。

## 基础分类森林

[二级分类审阅稿](euler_taxonomy_l2_review.md)和[三语单词类名表](euler_taxonomy_l2_draft.tsv)是独立草案：一级沿用词性根，二级区分上位义项候选与语法／语义维度。`verify_euler_taxonomy_l2.py` 可校验草稿并生成离线夹具；外部 Heart replay 不在本仓库，当前无运行时欧拉图自纠错。不接入生产，也不替换旧骨架。

`taxonomy_seed_trilingual.tsv` 提供中、日、英三套互相隔离的 POS 分类骨架：各 5 个词性根、4 个语义域、36 个分类节点。相同类别用 `concept_id` 对齐，但不建立跨语言树边；日英标签目前是待母语审校的工作译名。该文件不含词义叶节点或词典数据。

`classify_zh_seed_qwen3.py` 对现有中文种子义项做 Qwen3 Embedding 8B 试分，结果写入 `zh_seed_qwen3_embedding_assignments.tsv`，逐类审查写入 `zh_seed_qwen3_embedding_category_audit.tsv`。`taxonomy_class_review_notes.tsv` 逐项记录40类的暂定语义审查意见；它是本轮对现有树和小种子的初审，不是独立词典/母语审定，不会改写源种子。该试验是人工 curated 标签的一致性对照，不是准确率基准。复跑需要自行准备 Python 3.12 环境与 `mlx-embeddings==0.1.0`，并运行 `classify_zh_seed_qwen3.py`；脚本从 Hugging Face revision 固定的 MLX checkpoint 加载模型。仓库不包含虚拟环境与模型缓存。

固定 revision 自带的 `model.safetensors.index.json` 指向四个不存在于该 revision 的分片；`mlx-embeddings==0.1.0` 读取实际发布的两个 `.safetensors` 文件，不需要手改缓存索引。脚本会重写三个试验输出；对比历史结果时请在临时目录用输入副本复跑。

## API

头文件：`word_index.h`

- `wn_index_create` / `wn_index_destroy`
- `wn_index_insert(index, key, key_kind, entry)`
- `wn_index_visit_exact`：精确查找
- `wn_index_visit_prefix`：前缀流式枚举；空前缀枚举全索引
- `wn_index_record_count`

回调返回 `false` 可提前停止。查询可传 `WN_LANG_ANY` 或某一种语言。空精确键、错误 UTF-8、无效语言、重复的 `(key, key_kind, entry_pointer)` 会返回对应状态。

## 测试

需要 C11 编译器，并让 `TMPDIR` 指向可写的 scratch 目录：

```sh
make test
```

测试覆盖中日同形词、同语多义、精确查找与前缀查找的差别、语言过滤、多个别名键指向同一结构体、回调提前停止、无效 UTF-8、重复 posting 及指针身份。可选的本机 sanitizer 检查：

```sh
cc -std=c11 -Wall -Wextra -Werror -pedantic -O1 -g \
  -fsanitize=address,undefined -fno-omit-frame-pointer \
  word_index.c test_word_index.c -o "$TMPDIR/mineside-word-index-asan"
"$TMPDIR/mineside-word-index-asan"
```

## 尚未实现

词形索引不等于完整语义网络：尚未导入完整三语词典、计算三语 IDF、实现 hypernym DAG 最短路径/相似度衰减，也尚未连接 Mineside App、Heart 或 ESP32。语义 DAG 与翻译、单跳/一次性关联仍分层存储。
