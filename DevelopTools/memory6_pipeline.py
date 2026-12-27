"""Multilingual corpus expansion for Mineside memory extraction.

Pipeline shape:
source -> translate to the other two languages -> tokenize -> sentence pattern
-> teacher-generated examples -> exact de-duplication.

The module produces traceable corpus rows, not formal memory records.
"""
from __future__ import annotations

import hashlib
import json
import re
import urllib.request
from dataclasses import asdict, dataclass, field
from datetime import datetime, timezone
from functools import lru_cache
from typing import Any, Callable, Dict, Iterable, List, Optional, Sequence, Tuple

try:
    import jieba  # type: ignore
    import jieba.posseg as jieba_posseg  # type: ignore
    jieba.add_word("本书", freq=1000000, tag="n")
except ImportError:  # pragma: no cover - fallback is tested independently
    jieba = None
    jieba_posseg = None

try:
    from janome.tokenizer import Tokenizer as _JanomeTokenizer  # type: ignore
    _JANOME = _JanomeTokenizer()
except ImportError:  # pragma: no cover - optional tokenizer
    _JANOME = None

try:
    import nltk  # type: ignore
except ImportError:  # pragma: no cover - optional tagger
    nltk = None

LANGUAGES = ("zh", "ja", "en")
_TOKEN_RE_EN = re.compile(r"[\w]+(?:['’][\w]+)*|[^\w\s]", re.UNICODE)
_TOKEN_RE_MIXED = re.compile(
    r"[A-Za-z]+(?:['’][A-Za-z]+)*|"
    r"[\u3040-\u30ff\u31f0-\u31ff\u3400-\u4dbf\u4e00-\u9fff\uac00-\ud7af々〆]+|"
    r"\d+(?:[.,]\d+)?|[^\w\s]",
    re.UNICODE,
)
_PUNCT = set("，。！？；：、,.!?;:()（）[]【】《》\"'“”‘’—…～~")
_GENERATION_RETRY_PROMPTS = {
    "en": "Write {count} new English sentences as variations of the seed. Change content words, keeping the grammatical frame, including any pronouns, articles, prepositions, endings and punctuation needed for it. An inflected verb can be replaced with another verb of the same tense. Write exactly {count} lines, each beginning with 'en: ' followed by one sentence. Do not repeat the seed or write anything else.",
    "zh": "仿照原句，写{count}句不同的自然简体中文。逐个词替换部分内容词，不改变用词数量、虚词位置、量词结构和标点；原句有些连续的字是一个词，参照分词结果。不要照抄整句，不要添加新词或解释。只写{count}行，每行以‘zh: ’开头，随后是一句新句子。",
    "ja": "原文の文型を使って、自然な日本語の例文を{count}個作ってください。内容語を別の語に置き換えます。助詞、活用語尾、語順、句読点は維持し、原文そのままの文や中国語の単語は使わないでください。行頭に ja: と付け、1行につき1文、計{count}行だけを書いてください。説明は不要です。",
}


class TeacherProtocolError(RuntimeError):
    """The teacher did not produce usable corpus data."""


class TeacherRequestError(TeacherProtocolError):
    """A transport/HTTP failure, not a candidate that needs a new prompt."""


@dataclass(frozen=True)
class SourceRecord:
    source_id: str
    text: str
    language: str
    source_kind: str
    source_ref: str
    license: str
    observed_at: str
    metadata: Dict[str, Any] = field(default_factory=dict)


@dataclass(frozen=True)
class CorpusRecord:
    record_id: str
    text: str
    language: str
    stage: str
    source_id: str
    source_kind: str
    source_ref: str
    license: str
    observed_at: str
    created_at: str
    tokens: Tuple[str, ...]
    pattern: str
    lineage: Tuple[Dict[str, Any], ...]
    metadata: Dict[str, Any] = field(default_factory=dict)

    def to_dict(self) -> Dict[str, Any]:
        value = asdict(self)
        value["tokens"] = list(self.tokens)
        value["lineage"] = [dict(x) for x in self.lineage]
        return value


class Teacher:
    """Structural protocol used by MemoryCorpusPipeline.

    Concrete implementations only need these two methods and a ``model``
    attribute. Keeping this duck-typed makes the test client deterministic and
    keeps the pipeline independent of a particular HTTP SDK.
    """

    model = "unknown"

    def translate(self, text: str, source_language: str, target_language: str) -> str:
        raise NotImplementedError

    def generate_examples(
        self, pattern: str, language: str, seed_text: str, count: int
    ) -> Sequence[Any]:
        raise NotImplementedError


def _sha256_text(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


def _canonical_json(value: Any) -> str:
    return json.dumps(value, ensure_ascii=False, sort_keys=True, separators=(",", ":"))


def _now_iso() -> str:
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


def _normalise_text(text: str) -> str:
    return re.sub(r"\s+", "", text).strip().lower()


def _is_cjk(char: str) -> bool:
    return any(
        start <= char <= end
        for start, end in (
            ("\u3040", "\u30ff"),
            ("\u31f0", "\u31ff"),
            ("\u3400", "\u4dbf"),
            ("\u4e00", "\u9fff"),
            ("\uac00", "\ud7af"),
        )
    )


def _has_han(text: str) -> bool:
    return any("\u3400" <= char <= "\u4dbf" or "\u4e00" <= char <= "\u9fff" for char in text)


def _has_kana(text: str) -> bool:
    return any(
        "\u3040" <= char <= "\u30ff" or "\u31f0" <= char <= "\u31ff"
        for char in text
    )


def _validate_language_text(text: str, language: str) -> None:
    if language == "zh" and (not _has_han(text) or _has_kana(text)):
        raise TeacherProtocolError("text does not match Chinese script expectations")
    if language == "ja" and not _has_kana(text):
        raise TeacherProtocolError("text does not match Japanese script expectations")
    if language == "en" and not re.search(r"[A-Za-z]", text):
        raise TeacherProtocolError("text does not match English script expectations")


def _split_with_source_gaps(text: str) -> List[str]:
    """Use the Unicode fallback while retaining every unmatched source span."""
    result: List[str] = []
    cursor = 0
    for match in _TOKEN_RE_MIXED.finditer(text):
        if match.start() > cursor:
            result.append(text[cursor:match.start()])
        result.append(match.group(0))
        cursor = match.end()
    if cursor < len(text):
        result.append(text[cursor:])
    return result


def _preserve_source_gaps(text: str, tokens: Iterable[str]) -> List[str]:
    """Insert raw spans omitted by a segmenter so joining tokens is lossless."""
    result: List[str] = []
    cursor = 0
    for token in tokens:
        if not token:
            continue
        start = text.find(token, cursor)
        if start < 0:
            return _split_with_source_gaps(text)
        if start > cursor:
            result.append(text[cursor:start])
        result.append(token)
        cursor = start + len(token)
    if cursor < len(text):
        result.append(text[cursor:])
    return result


def tokenize(text: str, language: str) -> List[str]:
    """Tokenize enough structure for pattern extraction without model calls.

    Chinese uses jieba when present; Japanese uses Janome when present; English
    uses Unicode-aware word tokens. Omitted source spans, including whitespace,
    are reinserted so joining the returned tokens always recovers the input.
    Fallbacks preserve text but do not claim linguistic gold segmentation.
    """
    if language not in LANGUAGES:
        raise ValueError("unsupported language: %s" % language)
    if language == "en":
        tokens = _TOKEN_RE_EN.findall(text)
    elif language == "zh" and jieba_posseg is not None:
        tokens = [word for word, _ in jieba_posseg.cut(text)]
    elif language == "zh" and jieba is not None:
        tokens = jieba.lcut(text, cut_all=False)
    elif language == "ja" and _JANOME is not None:
        tokens = [token.surface for token in _JANOME.tokenize(text) if not token.surface.isspace()]
    else:
        tokens = _TOKEN_RE_MIXED.findall(text)
    return _preserve_source_gaps(text, tokens)


def _token_class(token: str) -> str:
    if token in _PUNCT or all(ch in _PUNCT for ch in token):
        return "PUNCT"
    if token.isdigit() or re.fullmatch(r"\d+(?:\.\d+)?", token):
        return "NUM"
    if any(_is_cjk(ch) for ch in token):
        return "CJK"
    if re.fullmatch(r"[\w]+(?:['’][\w]+)*", token, re.UNICODE):
        return "LATIN"
    return "OTHER"


@lru_cache(maxsize=1)
def _has_english_pos_model() -> bool:
    if nltk is None:
        return False
    try:
        nltk.data.find("taggers/averaged_perceptron_tagger_eng")
        return True
    except LookupError:
        return False


def _english_pos(tag: str) -> str:
    if tag in {"PRP", "PRP$", "WP", "WP$", "EX"}:
        return "PRON"
    if tag.startswith("NN"):
        return "NOUN"
    if tag.startswith("VB"):
        return "VERB"
    if tag.startswith("JJ"):
        return "ADJ"
    if tag.startswith("RB"):
        return "ADV"
    if tag in {"IN"}:
        return "ADP"
    if tag in {"TO", "POS", "RP"}:
        return "PART"
    if tag in {"DT", "PDT", "WDT"}:
        return "DET"
    if tag == "CC":
        return "CCONJ"
    if tag == "MD":
        return "AUX"
    if tag == "CD":
        return "NUM"
    if tag == "UH":
        return "INTJ"
    if tag in {".", ",", ":", "``", "''", "-LRB-", "-RRB-"}:
        return "PUNCT"
    return "X"


def _jieba_pos(flag: str) -> str:
    tag = flag.lower()
    if tag.startswith("r"):
        return "PRON"
    if tag.startswith("n") or tag[:1] in {"t", "f", "s", "l"}:
        return "NOUN"
    if tag.startswith("v"):
        return "VERB"
    if tag.startswith("a") or tag.startswith("b") or tag.startswith("z"):
        return "ADJ"
    if tag.startswith("d"):
        return "ADV"
    if tag.startswith("p"):
        return "ADP"
    if tag.startswith("c"):
        return "CCONJ"
    if tag.startswith("u"):
        return "PART"
    if tag.startswith("m") or tag.startswith("q"):
        return "NUM"
    if tag.startswith("e"):
        return "INTJ"
    if tag.startswith("w"):
        return "PUNCT"
    return "X"


def _janome_pos(part_of_speech: str) -> str:
    parts = part_of_speech.split(",")
    major = parts[0]
    if major == "名詞":
        return "PRON" if len(parts) > 1 and parts[1] == "代名詞" else "NOUN"
    return {
        "動詞": "VERB",
        "形容詞": "ADJ",
        "形状詞": "ADJ",
        "副詞": "ADV",
        "助詞": "PART",
        "助動詞": "AUX",
        "接続詞": "CCONJ",
        "連体詞": "DET",
        "感動詞": "INTJ",
        "記号": "PUNCT",
        "フィラー": "PART",
    }.get(major, "X")


def _pattern_method(language: str) -> str:
    if language == "zh" and jieba_posseg is not None:
        return "jieba.posseg"
    if language == "ja" and _JANOME is not None:
        return "Janome POS"
    if language == "en" and nltk is not None and _has_english_pos_model():
        return "NLTK averaged_perceptron_tagger_eng"
    return "token-class-v1"


def _pos_pattern(tokens: Sequence[str], language: str) -> Optional[List[str]]:
    if language == "zh" and jieba_posseg is not None:
        tagged = jieba_posseg.cut("".join(tokens))
        return [
            "PUNCT" if _token_class(word) == "PUNCT" else _jieba_pos(flag)
            for word, flag in tagged
            if word.strip()
        ]
    if language == "ja" and _JANOME is not None:
        tagged = _JANOME.tokenize("".join(tokens))
        return [
            _janome_pos(token.part_of_speech)
            for token in tagged
            if not token.surface.isspace()
        ]
    if language == "en" and nltk is not None and _has_english_pos_model():
        tagged = nltk.pos_tag([token for token in tokens if token.strip()])
        return [
            "PUNCT" if _token_class(word) == "PUNCT" else _english_pos(tag)
            for word, tag in tagged
        ]
    return None


def extract_pattern(tokens: Sequence[str], language: str) -> str:
    """Return a POS pattern when the language tagger is available.

    The fallback is an explicit token-class pattern, not a POS parse.
    """
    if language not in LANGUAGES:
        raise ValueError("unsupported language: %s" % language)
    classes = _pos_pattern(tokens, language)
    if classes is None:
        classes = [_token_class(token) for token in tokens if token.strip()]
    return ">".join(classes)


def _request_digest(operation: str, payload: Dict[str, Any]) -> str:
    return _sha256_text(_canonical_json({"operation": operation, **payload}))


def _record_id(
    source_id: str, stage: str, language: str, text: str, ordinal: int = 0
) -> str:
    raw = _canonical_json(
        {
            "source_id": source_id,
            "stage": stage,
            "language": language,
            "text": text,
            "ordinal": ordinal,
        }
    )
    return "%s-%s" % (stage, _sha256_text(raw)[:20])


def _check_example(item: Any, seed: CorpusRecord) -> str:
    if isinstance(item, str):
        text, language = item, seed.language
    elif isinstance(item, dict):
        text, language = item.get("text"), item.get("language")
    else:
        raise TeacherProtocolError("example must be string or object")
    if not isinstance(text, str) or not text.strip():
        raise TeacherProtocolError("empty generated example")
    if not language:
        raise TeacherProtocolError("generated example must declare language")
    if language not in LANGUAGES:
        raise TeacherProtocolError("unsupported generated language")
    if language != seed.language:
        raise TeacherProtocolError("generated language mismatch: expected %s, got %s" % (seed.language, language))
    text = text.strip()
    _validate_language_text(text, language)
    actual = extract_pattern(tokenize(text, language), language)
    if actual != seed.pattern:
        raise TeacherProtocolError("generated pattern mismatch: expected %s, got %s" % (seed.pattern, actual))
    return text


class MemoryCorpusPipeline:
    """Expand source records while keeping a complete derivation chain."""

    def __init__(
        self,
        teacher: Teacher,
        clock: Optional[Callable[[], datetime]] = None,
    ) -> None:
        self.teacher = teacher
        self.clock = clock or (lambda: datetime.now(timezone.utc))

    def _created_at(self) -> str:
        value = self.clock()
        if value.tzinfo is None:
            value = value.replace(tzinfo=timezone.utc)
        return value.astimezone(timezone.utc).isoformat().replace("+00:00", "Z")

    def _base_lineage(self, source: SourceRecord) -> Tuple[Dict[str, Any], ...]:
        return (
            {
                "operation": "ingest",
                "source_id": source.source_id,
                "source_kind": source.source_kind,
                "source_ref": source.source_ref,
                "license": source.license,
                "observed_at": source.observed_at,
                "source_text_sha256": _sha256_text(source.text),
                "source_metadata": dict(source.metadata),
                "language": source.language,
                "created_at": self._created_at(),
            },
        )

    def _make_record(
        self,
        source: SourceRecord,
        text: str,
        language: str,
        stage: str,
        lineage: Tuple[Dict[str, Any], ...],
        ordinal: int,
        metadata: Optional[Dict[str, Any]] = None,
    ) -> CorpusRecord:
        tokens = tuple(tokenize(text, language))
        pattern = extract_pattern(tokens, language)
        token_digest = _sha256_text(_canonical_json(list(tokens)))
        lineage = lineage + (
            {
                "operation": "tokenize",
                "source_id": source.source_id,
                "language": language,
                "tokenizer": (
                    "jieba/%s" % getattr(jieba, "__version__", "unknown")
                    if language == "zh" and jieba is not None
                    else "Janome/0.5.0" if language == "ja" and _JANOME is not None
                    else "unicode-script-runs-v1" if language in {"zh", "ja"}
                    else "unicode-regex-v1"
                ),
                "input_sha256": _sha256_text(text),
                "tokens_sha256": token_digest,
                "created_at": self._created_at(),
            },
            {
                "operation": "extract_pattern",
                "source_id": source.source_id,
                "language": language,
                "method": _pattern_method(language),
                "tokens_sha256": token_digest,
                "pattern": pattern,
                "created_at": self._created_at(),
            },
        )
        record_metadata = dict(source.metadata)
        record_metadata.update(metadata or {})
        return CorpusRecord(
            record_id=_record_id(source.source_id, stage, language, text, ordinal),
            text=text,
            language=language,
            stage=stage,
            source_id=source.source_id,
            source_kind=source.source_kind,
            source_ref=source.source_ref,
            license=source.license,
            observed_at=source.observed_at,
            created_at=self._created_at(),
            tokens=tokens,
            pattern=pattern,
            lineage=lineage,
            metadata=record_metadata,
        )

    def expand(
        self,
        source: SourceRecord,
        examples_per_pattern: int = 3,
        target_languages: Optional[Sequence[str]] = None,
    ) -> List[CorpusRecord]:
        if source.language not in LANGUAGES:
            raise ValueError("unsupported source language: %s" % source.language)
        if examples_per_pattern < 0:
            raise ValueError("examples_per_pattern must be >= 0")

        targets = list(target_languages or [x for x in LANGUAGES if x != source.language])
        if len(targets) != 2 or set(targets) != set(LANGUAGES) - {source.language}:
            raise ValueError("target_languages must be the other two languages")

        rows: List[CorpusRecord] = []
        base_lineage = self._base_lineage(source)
        source_row = self._make_record(
            source, source.text, source.language, "source", base_lineage, 0
        )
        rows.append(source_row)
        language_rows: List[CorpusRecord] = [source_row]

        for index, target in enumerate(targets, 1):
            text = self.teacher.translate(source.text, source.language, target)
            if not isinstance(text, str) or not text.strip():
                raise TeacherProtocolError("empty translation for %s" % target)
            text = text.strip()
            _validate_language_text(text, target)
            if "→" in text or "->" in text:
                raise TeacherProtocolError("translation contains a source/target marker")
            source_normalized = _normalise_text(source.text)
            if len(source_normalized) >= 8 and source_normalized in _normalise_text(text):
                raise TeacherProtocolError("translation repeats the source sentence")
            lineage = base_lineage + (
                {
                    "operation": "translate",
                    "source_id": source.source_id,
                    "parent_record_id": source_row.record_id,
                    "from_language": source.language,
                    "to_language": target,
                    "output_sha256": _sha256_text(text),
                    "model": getattr(self.teacher, "model", "unknown"),
                    "request_sha256": _request_digest(
                        "translate",
                        {
                            "source_id": source.source_id,
                            "text": source.text,
                            "from_language": source.language,
                            "to_language": target,
                        },
                    ),
                    "created_at": self._created_at(),
                },
            )
            translated = self._make_record(
                source,
                text,
                target,
                "translation",
                lineage,
                index,
                {"parent_record_id": source_row.record_id},
            )
            rows.append(translated)
            language_rows.append(translated)

        for language_index, seed in enumerate(language_rows):
            item_language = seed.language
            example_pattern = seed.pattern
            retry: Optional[Callable[[str, str, str, int], Sequence[Any]]] = getattr(
                self.teacher, "retry_examples", None
            )
            attempt = "initial"
            retry_count = 0
            try:
                generated = self.teacher.generate_examples(
                    seed.pattern, seed.language, seed.text, examples_per_pattern
                )
                if not isinstance(generated, Sequence) or isinstance(generated, (str, bytes)):
                    raise TeacherProtocolError("examples must be a sequence")
                if len(generated) != examples_per_pattern:
                    raise TeacherProtocolError(
                        "expected %d generated examples, got %d" % (examples_per_pattern, len(generated))
                    )
                checked = [_check_example(item, seed) for item in generated]
                if retry is not None and len({_normalise_text(t) for t in [seed.text, *checked]}) != len(checked) + 1:
                    raise TeacherProtocolError("generated examples copy the seed or repeat a candidate")
            except TeacherRequestError:
                raise
            except TeacherProtocolError as first_error:
                if retry is None or not examples_per_pattern:
                    raise
                attempt = "retry"
                retry_count = examples_per_pattern * 4
                checked = []
                seen = {_normalise_text(seed.text)}
                for item in retry(seed.pattern, seed.language, seed.text, retry_count)[:retry_count]:
                    try:
                        text = _check_example(item, seed)
                    except TeacherProtocolError:
                        continue
                    key = _normalise_text(text)
                    if key not in seen:
                        checked.append(text)
                        seen.add(key)
                    if len(checked) == examples_per_pattern:
                        break
                if len(checked) != examples_per_pattern:
                    raise TeacherProtocolError(
                        "generation retry %s: accepted %d/%d (%s)"
                        % (seed.language, len(checked), examples_per_pattern, first_error)
                    ) from first_error
            for ordinal, example_text in enumerate(checked):
                lineage = seed.lineage + (
                    {
                        "operation": "generate_example",
                        "source_id": source.source_id,
                        "parent_record_id": seed.record_id,
                        "language": item_language,
                        "pattern": seed.pattern,
                        "generated_pattern": example_pattern,
                        "generation_attempt": attempt,
                        "model": getattr(self.teacher, "model", "unknown"),
                        "request_sha256": _request_digest(
                            "generate_example",
                            {
                                "source_id": source.source_id,
                                "parent_record_id": seed.record_id,
                                "language": item_language,
                                "pattern": seed.pattern,
                                "generated_pattern": example_pattern,
                                "seed_text": seed.text,
                                "ordinal": ordinal,
                                "generation_attempt": attempt,
                                "candidate_count_requested": retry_count or examples_per_pattern,
                            },
                        ),
                        "created_at": self._created_at(),
                    },
                )
                rows.append(
                    self._make_record(
                        source,
                        example_text,
                        item_language,
                        "generated_example",
                        lineage,
                        language_index * max(1, examples_per_pattern) + ordinal,
                        {
                            "parent_record_id": seed.record_id,
                            "seed_pattern": seed.pattern,
                            "generation_attempt": attempt,
                        },
                    )
                )
        return rows


def deduplicate_records(records: Iterable[CorpusRecord]) -> List[CorpusRecord]:
    """Exact normalized de-duplication, scoped by language, preserving order."""
    seen = set()
    result: List[CorpusRecord] = []
    for record in records:
        key = (record.language, _normalise_text(record.text))
        if not key[1] or key in seen:
            continue
        seen.add(key)
        result.append(record)
    return result


def write_jsonl(path: str, records: Iterable[CorpusRecord]) -> int:
    count = 0
    with open(path, "w", encoding="utf-8") as handle:
        for record in records:
            handle.write(json.dumps(record.to_dict(), ensure_ascii=False, sort_keys=True) + "\n")
            count += 1
    return count


class OpenAICompatibleTeacher(Teacher):
    """Minimal OpenAI-compatible client for local oMLX/Qwen4."""

    def __init__(
        self,
        base_url: str,
        model: str,
        api_key: str = "",
        timeout: int = 180,
        max_tokens: Optional[int] = None,
    ) -> None:
        self.base_url = base_url.rstrip("/")
        self.model = model
        self.api_key = api_key
        self.timeout = timeout
        self.max_tokens = max_tokens

    @property
    def endpoint(self) -> str:
        if self.base_url.endswith("/v1"):
            return self.base_url + "/chat/completions"
        return self.base_url + "/v1/chat/completions"

    def _chat(self, prompt: str, max_tokens: Optional[int] = None) -> str:
        body = {
            "model": self.model,
            "messages": [{"role": "user", "content": prompt}],
            "temperature": 0,
            "chat_template_kwargs": {"enable_thinking": False},
        }
        token_limit = max_tokens if max_tokens is not None else self.max_tokens
        if token_limit is not None:
            body["max_tokens"] = token_limit
        request = urllib.request.Request(
            self.endpoint,
            data=json.dumps(body, ensure_ascii=False).encode("utf-8"),
            headers={
                "Content-Type": "application/json",
                "Accept": "application/json",
                "User-Agent": "Mineside-Memory/0.1",
                **({"Authorization": "Bearer " + self.api_key} if self.api_key else {}),
            },
            method="POST",
        )
        try:
            with urllib.request.urlopen(request, timeout=self.timeout) as response:
                payload = json.loads(response.read().decode("utf-8"))
        except OSError as exc:
            raise TeacherRequestError("teacher request failed: %s" % type(exc).__name__) from exc
        except ValueError as exc:
            raise TeacherProtocolError("teacher request failed: %s" % type(exc).__name__)
        try:
            content = payload["choices"][0]["message"]["content"]
        except (KeyError, IndexError, TypeError):
            raise TeacherProtocolError("teacher response missing content")
        if not isinstance(content, str) or not content.strip():
            raise TeacherProtocolError("teacher returned empty content")
        return content.strip()

    def translate(self, text: str, source_language: str, target_language: str) -> str:
        return self._chat(
            "Translate this one sentence from %s to %s while preserving its meaning. "
            "Preserve the meaning and entity identity exactly: do not substitute another animal, "
            "person, place, brand, or fictional character merely because it is culturally familiar "
            "or resembles a source term. For rare or ambiguous terms, preserve the source term "
            "verbatim unless a reliable dictionary confirms the direct equivalent; never invent "
            "a transliteration or interpret unfamiliar terms as proper names. "
            "Return only the translation as one sentence; do not repeat the source sentence, "
            "add commentary, language labels, quotation marks, markdown, or a source-to-target arrow.\n\n%s"
            % (source_language, target_language, text)
        )

    def generate_examples(
        self, pattern: str, language: str, seed_text: str, count: int
    ) -> Sequence[Any]:
        prompt = (
            "Generate exactly %d varied examples in language %s for this sentence pattern: %s.\n"
            "Use the same ordered POS tag sequence as the seed: PRON=pronoun, NOUN=noun, "
            "VERB=verb, ADJ=adjective, ADV=adverb, DET=determiner, ADP=preposition, "
            "PART=particle, AUX=auxiliary, CCONJ=conjunction, NUM=number, "
            "INTJ=interjection, PUNCT=punctuation. The required POS sequence is %s "
            "(one token per slot, no extra tokens). Use new content, not a copy of the seed.\n"
            "Return a JSON array containing exactly %d objects; each object must have text and "
            "language fields, and every language field must equal %s.\n"
            "Seed example: %s\nReturn only a JSON array."
            % (count, language, pattern, pattern.replace(">", " > "), count, language, seed_text)
        )
        content = self._chat(prompt)
        fenced = re.search(r"```(?:json)?\s*(\[[\s\S]*?\])\s*```", content)
        raw = fenced.group(1) if fenced else content
        try:
            payload = json.loads(raw)
        except (TypeError, ValueError) as exc:
            raise TeacherProtocolError("generated examples are not JSON: %s" % type(exc).__name__)
        if not isinstance(payload, list):
            raise TeacherProtocolError("generated examples must be a JSON array")
        return payload

    def retry_examples(
        self, pattern: str, language: str, seed_text: str, count: int
    ) -> Sequence[Any]:
        tokens = [word for word in tokenize(seed_text, language) if word.strip()]
        prompt = _GENERATION_RETRY_PROMPTS[language].format(count=count)
        prompt += "\nSeed: %s\nTokens: %s\nPOS: %s" % (
            seed_text, json.dumps(tokens, ensure_ascii=False), pattern
        )
        prefix = re.compile(re.escape(language) + r":[ \t]+(.+)")
        return [
            {"text": match[1].strip(), "language": language}
            for line in self._chat(prompt).splitlines()
            if (match := prefix.fullmatch(line.strip()))
        ]
