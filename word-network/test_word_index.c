#include "word_index.h"

#include <assert.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>

typedef struct {
    const wn_lexical_entry_t *items[16];
    size_t count;
} found_t;

static bool collect(const wn_lexical_entry_t *entry,
                    wn_index_key_kind_t key_kind,
                    void *context) {
    found_t *found = (found_t *)context;
    assert(found->count < sizeof(found->items) / sizeof(found->items[0]));
    found->items[found->count++] = entry;
    (void)key_kind;
    return true;
}

static bool stop_after_one(const wn_lexical_entry_t *entry,
                           wn_index_key_kind_t key_kind,
                           void *context) {
    size_t *calls = (size_t *)context;
    assert(entry != NULL);
    (void)key_kind;
    *calls += 1u;
    return false;
}

static size_t lookup(wn_index_t *index,
                     const char *key,
                     wn_language_t language,
                     bool prefix,
                     found_t *found) {
    size_t visited = 0;
    wn_status_t status = prefix
        ? wn_index_visit_prefix(index, key, language, collect, found, &visited)
        : wn_index_visit_exact(index, key, language, collect, found, &visited);
    assert(status == WN_OK);
    return visited;
}

static void test_same_utf8_key_keeps_language_and_sense_postings(void) {
    wn_index_t *index = wn_index_create();
    assert(index != NULL);

    const wn_lexical_entry_t zh_flower = {
        .stable_id = "zh:flower:noun",
        .language = WN_LANG_ZH,
        .wordform = "花",
        .lemma = "花",
        .reading = "huā",
        .pos = "名词",
        .gloss = "植物的繁殖器官"
    };
    const wn_lexical_entry_t zh_spend = {
        .stable_id = "zh:spend:verb",
        .language = WN_LANG_ZH,
        .wordform = "花",
        .lemma = "花",
        .reading = "huā",
        .pos = "动词",
        .gloss = "花费"
    };
    const wn_lexical_entry_t ja_flower = {
        .stable_id = "ja:hana:noun",
        .language = WN_LANG_JA,
        .wordform = "花",
        .lemma = "花",
        .reading = "はな",
        .pos = "名词",
        .gloss = "はな"
    };
    const wn_lexical_entry_t zh_blossom = {
        .stable_id = "zh:blossom:noun",
        .language = WN_LANG_ZH,
        .wordform = "花朵",
        .lemma = "花朵",
        .reading = "huāduǒ",
        .pos = "名词",
        .gloss = "花"
    };

    assert(wn_index_insert(index, "花", WN_KEY_WORDFORM, &zh_flower) == WN_OK);
    assert(wn_index_insert(index, "花", WN_KEY_WORDFORM, &zh_spend) == WN_OK);
    assert(wn_index_insert(index, "花", WN_KEY_WORDFORM, &ja_flower) == WN_OK);
    assert(wn_index_insert(index, "花朵", WN_KEY_WORDFORM, &zh_blossom) == WN_OK);
    assert(wn_index_record_count(index) == 4);

    found_t all = {0};
    assert(lookup(index, "花", WN_LANG_ANY, false, &all) == 3);
    assert(all.count == 3);
    assert(all.items[0] == &zh_flower);
    assert(all.items[1] == &zh_spend);
    assert(all.items[2] == &ja_flower);

    found_t zh_only = {0};
    assert(lookup(index, "花", WN_LANG_ZH, false, &zh_only) == 2);
    assert(zh_only.count == 2);
    assert(zh_only.items[0] == &zh_flower);
    assert(zh_only.items[1] == &zh_spend);

    found_t prefix = {0};
    assert(lookup(index, "花", WN_LANG_ANY, true, &prefix) == 4);
    assert(prefix.count == 4);
    assert(prefix.items[0] == &zh_flower);
    assert(prefix.items[1] == &zh_spend);
    assert(prefix.items[2] == &ja_flower);
    assert(prefix.items[3] == &zh_blossom);

    found_t exact_only = {0};
    assert(lookup(index, "花", WN_LANG_JA, false, &exact_only) == 1);
    assert(exact_only.items[0] == &ja_flower);

    found_t all_keys = {0};
    assert(lookup(index, "", WN_LANG_ANY, true, &all_keys) == 4);
    assert(wn_index_record_count(index) == all_keys.count);

    {
        found_t invalid_exact = {0};
        size_t visited = 99u;
        size_t callback_count = 0u;
        assert(wn_index_visit_exact(index, "", WN_LANG_ANY, collect,
                                    &invalid_exact, &visited) == WN_INVALID_ARGUMENT);
        assert(visited == 0u);
        visited = 0u;
        assert(wn_index_visit_prefix(index, "花", WN_LANG_ANY, stop_after_one,
                                     &callback_count, &visited) == WN_OK);
        assert(callback_count == 1u && visited == 1u);
    }

    wn_index_destroy(index);
}

static void test_one_entry_can_be_indexed_by_wordform_lemma_reading_and_alias(void) {
    wn_index_t *index = wn_index_create();
    assert(index != NULL);
    const wn_lexical_entry_t neko = {
        .stable_id = "ja:neko:noun",
        .language = WN_LANG_JA,
        .wordform = "猫",
        .lemma = "猫",
        .reading = "ねこ",
        .pos = "名词",
        .gloss = "ねこ"
    };

    assert(wn_index_insert(index, "猫", WN_KEY_WORDFORM, &neko) == WN_OK);
    assert(wn_index_insert(index, "猫", WN_KEY_LEMMA, &neko) == WN_OK);
    assert(wn_index_insert(index, "ねこ", WN_KEY_READING, &neko) == WN_OK);
    assert(wn_index_insert(index, "ネコ", WN_KEY_ALIAS, &neko) == WN_OK);
    assert(wn_index_insert(index, "猫", WN_KEY_WORDFORM, &neko) == WN_DUPLICATE);

    found_t wordform = {0};
    assert(lookup(index, "猫", WN_LANG_JA, false, &wordform) == 2);
    assert(wordform.items[0] == &neko && wordform.items[1] == &neko);

    found_t reading = {0};
    assert(lookup(index, "ね", WN_LANG_JA, true, &reading) == 1);
    assert(reading.items[0] == &neko);

    found_t alias = {0};
    assert(lookup(index, "ネコ", WN_LANG_JA, false, &alias) == 1);
    assert(alias.items[0] == &neko);
    assert(wn_index_record_count(index) == 4);

    wn_index_destroy(index);
}

static void test_invalid_utf8_is_rejected_without_poisoning_index(void) {
    wn_index_t *index = wn_index_create();
    assert(index != NULL);
    const wn_lexical_entry_t entry = {
        .stable_id = "zh:test",
        .language = WN_LANG_ZH,
        .wordform = "词",
        .lemma = "词",
        .reading = "cí",
        .pos = "名词",
        .gloss = "test"
    };
    const char truncated[] = {(char)0xE4, (char)0xB8, '\0'};
    const char overlong[] = {(char)0xC0, (char)0xAF, '\0'};
    const char surrogate[] = {(char)0xED, (char)0xA0, (char)0x80, '\0'};
    const char out_of_range[] = {(char)0xF4, (char)0x90, (char)0x80, (char)0x80, '\0'};

    assert(wn_index_insert(index, truncated, WN_KEY_WORDFORM, &entry) == WN_INVALID_UTF8);
    assert(wn_index_insert(index, overlong, WN_KEY_WORDFORM, &entry) == WN_INVALID_UTF8);
    assert(wn_index_insert(index, surrogate, WN_KEY_WORDFORM, &entry) == WN_INVALID_UTF8);
    assert(wn_index_insert(index, out_of_range, WN_KEY_WORDFORM, &entry) == WN_INVALID_UTF8);
    assert(wn_index_insert(index, "", WN_KEY_WORDFORM, &entry) == WN_INVALID_ARGUMENT);
    {
        const wn_lexical_entry_t invalid_entry = {
            .stable_id = "zh:invalid",
            .language = WN_LANG_ZH,
            .wordform = truncated,
            .lemma = "词",
            .reading = "cí",
            .pos = "名词",
            .gloss = "invalid wordform"
        };
        assert(wn_index_insert(index, "词", WN_KEY_WORDFORM,
                               &invalid_entry) == WN_INVALID_UTF8);
    }

    found_t empty = {0};
    assert(lookup(index, "词", WN_LANG_ANY, false, &empty) == 0);
    wn_index_destroy(index);
}

static void test_shorter_key_can_be_inserted_after_longer_key(void) {
    wn_index_t *index = wn_index_create();
    assert(index != NULL);
    const wn_lexical_entry_t longer = {
        .stable_id = "en:airplane:noun",
        .language = WN_LANG_EN,
        .wordform = "airplane",
        .lemma = "airplane",
        .reading = "",
        .pos = "noun",
        .gloss = "a powered flying vehicle"
    };
    const wn_lexical_entry_t shorter = {
        .stable_id = "en:air:noun",
        .language = WN_LANG_EN,
        .wordform = "air",
        .lemma = "air",
        .reading = "",
        .pos = "noun",
        .gloss = "the invisible gaseous substance"
    };

    assert(wn_index_insert(index, "airplane", WN_KEY_WORDFORM, &longer) == WN_OK);
    assert(wn_index_insert(index, "air", WN_KEY_WORDFORM, &shorter) == WN_OK);
    found_t prefix = {0};
    found_t exact = {0};
    assert(lookup(index, "air", WN_LANG_EN, true, &prefix) == 2);
    assert(lookup(index, "air", WN_LANG_EN, false, &exact) == 1);
    assert(exact.items[0] == &shorter);
    assert(wn_index_record_count(index) == 2);

    wn_index_destroy(index);
}

static void test_pointer_identity_and_argument_validation(void) {
    wn_index_t *index = wn_index_create();
    assert(index != NULL);
    const wn_lexical_entry_t entry = {
        .stable_id = "en:run:verb",
        .language = WN_LANG_EN,
        .wordform = "run",
        .lemma = "run",
        .reading = "",
        .pos = "verb",
        .gloss = "move quickly"
    };

    assert(wn_index_insert(index, "run", WN_KEY_WORDFORM, &entry) == WN_OK);
    assert(wn_index_insert(index, "wrong", WN_KEY_WORDFORM, &entry) == WN_INVALID_ARGUMENT);
    assert(wn_index_insert(index, "wrong", WN_KEY_LEMMA, &entry) == WN_INVALID_ARGUMENT);
    found_t result = {0};
    assert(lookup(index, "run", WN_LANG_EN, false, &result) == 1);
    assert(result.items[0] == &entry);

    assert(wn_index_insert(NULL, "run", WN_KEY_WORDFORM, &entry) == WN_INVALID_ARGUMENT);
    assert(wn_index_insert(index, "run", WN_KEY_WORDFORM, NULL) == WN_INVALID_ARGUMENT);
    assert(wn_index_insert(index, "run", (wn_index_key_kind_t)99, &entry) == WN_INVALID_ARGUMENT);
    assert(wn_index_insert(index, "run", WN_KEY_WORDFORM, &entry) == WN_DUPLICATE);
    {
        size_t visited = 99u;
        assert(wn_index_visit_exact(index, "run", (wn_language_t)99,
                                    NULL, NULL, &visited) == WN_INVALID_ARGUMENT);
        assert(visited == 0u);
    }

    wn_index_destroy(index);
}

int main(void) {
    test_same_utf8_key_keeps_language_and_sense_postings();
    test_one_entry_can_be_indexed_by_wordform_lemma_reading_and_alias();
    test_invalid_utf8_is_rejected_without_poisoning_index();
    test_shorter_key_can_be_inserted_after_longer_key();
    test_pointer_identity_and_argument_validation();
    puts("word_index tests: PASS");
    return 0;
}
