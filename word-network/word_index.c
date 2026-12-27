#include "word_index.h"

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct wn_index_record {
    const wn_lexical_entry_t *entry;
    wn_index_key_kind_t key_kind;
    struct wn_index_record *next;
} wn_index_record_t;

typedef struct wn_trie_node {
    struct wn_trie_node *child[2];
    wn_index_record_t *records_head;
    wn_index_record_t *records_tail;
} wn_trie_node_t;

struct wn_index {
    wn_trie_node_t *root;
    size_t record_count;
};

typedef struct {
    const wn_trie_node_t **items;
    size_t count;
    size_t capacity;
} wn_node_stack_t;

static bool wn_is_language(wn_language_t language) {
    return language == WN_LANG_ZH || language == WN_LANG_JA ||
           language == WN_LANG_EN;
}

static bool wn_is_language_filter(wn_language_t language) {
    return language == WN_LANG_ANY || wn_is_language(language);
}

static bool wn_is_key_kind(wn_index_key_kind_t key_kind) {
    return key_kind == WN_KEY_WORDFORM || key_kind == WN_KEY_LEMMA ||
           key_kind == WN_KEY_READING || key_kind == WN_KEY_ALIAS;
}

static wn_status_t wn_measure_key(const char *key,
                                  bool allow_empty,
                                  size_t *length_out);

static wn_status_t wn_validate_key_kind(const char *key,
                                        wn_index_key_kind_t key_kind,
                                        const wn_lexical_entry_t *entry) {
    const char *expected = NULL;
    size_t expected_length;
    wn_status_t status;

    switch (key_kind) {
        case WN_KEY_WORDFORM:
            expected = entry->wordform;
            break;
        case WN_KEY_LEMMA:
            expected = entry->lemma;
            break;
        case WN_KEY_READING:
            expected = entry->reading;
            break;
        case WN_KEY_ALIAS:
            return WN_OK;
    }
    if (expected == NULL || expected[0] == '\0') {
        return WN_INVALID_ARGUMENT;
    }
    status = wn_measure_key(expected, false, &expected_length);
    if (status != WN_OK) {
        return status;
    }
    (void)expected_length;
    return strcmp(key, expected) == 0 ? WN_OK : WN_INVALID_ARGUMENT;
}

static bool wn_is_continuation(unsigned char byte) {
    return byte >= 0x80u && byte <= 0xBFu;
}

static bool wn_valid_utf8(const unsigned char *text, size_t length) {
    size_t i = 0;

    while (i < length) {
        const unsigned char first = text[i];
        const size_t remaining = length - i;

        if (first <= 0x7Fu) {
            i += 1;
            continue;
        }
        if (first >= 0xC2u && first <= 0xDFu) {
            if (remaining < 2 || !wn_is_continuation(text[i + 1])) {
                return false;
            }
            i += 2;
            continue;
        }
        if (first >= 0xE0u && first <= 0xEFu) {
            if (remaining < 3 || !wn_is_continuation(text[i + 2])) {
                return false;
            }
            if (first == 0xE0u) {
                if (text[i + 1] < 0xA0u || text[i + 1] > 0xBFu) {
                    return false;
                }
            } else if (first == 0xEDu) {
                if (text[i + 1] < 0x80u || text[i + 1] > 0x9Fu) {
                    return false;
                }
            } else if (!wn_is_continuation(text[i + 1])) {
                return false;
            }
            i += 3;
            continue;
        }
        if (first >= 0xF0u && first <= 0xF4u) {
            if (remaining < 4 || !wn_is_continuation(text[i + 2]) ||
                !wn_is_continuation(text[i + 3])) {
                return false;
            }
            if (first == 0xF0u) {
                if (text[i + 1] < 0x90u || text[i + 1] > 0xBFu) {
                    return false;
                }
            } else if (first == 0xF4u) {
                if (text[i + 1] < 0x80u || text[i + 1] > 0x8Fu) {
                    return false;
                }
            } else if (!wn_is_continuation(text[i + 1])) {
                return false;
            }
            i += 4;
            continue;
        }
        return false;
    }

    return true;
}

static wn_status_t wn_measure_key(const char *key,
                                 bool allow_empty,
                                 size_t *length_out) {
    size_t length;

    if (key == NULL || length_out == NULL) {
        return WN_INVALID_ARGUMENT;
    }
    length = strlen(key);
    if (!allow_empty && length == 0) {
        return WN_INVALID_ARGUMENT;
    }
    if (length > SIZE_MAX / 8u) {
        return WN_INVALID_ARGUMENT;
    }
    if (!wn_valid_utf8((const unsigned char *)key, length)) {
        return WN_INVALID_UTF8;
    }
    *length_out = length;
    return WN_OK;
}

static unsigned wn_key_bit(const unsigned char *key, size_t bit_index) {
    const size_t byte_index = bit_index / 8u;
    const unsigned shift = 7u - (unsigned)(bit_index % 8u);
    return (unsigned)((key[byte_index] >> shift) & 1u);
}

static wn_trie_node_t *wn_node_create(void) {
    return (wn_trie_node_t *)calloc(1u, sizeof(wn_trie_node_t));
}

static void wn_free_records(wn_index_record_t *record) {
    while (record != NULL) {
        wn_index_record_t *next = record->next;
        free(record);
        record = next;
    }
}

/* Iterative tree destruction: repeated right rotations avoid recursion and
 * therefore do not use input key depth as C stack depth. */
static void wn_free_tree(wn_trie_node_t *root) {
    while (root != NULL) {
        if (root->child[0] != NULL) {
            wn_trie_node_t *left = root->child[0];
            root->child[0] = left->child[1];
            left->child[1] = root;
            root = left;
        } else {
            wn_trie_node_t *right = root->child[1];
            wn_free_records(root->records_head);
            free(root);
            root = right;
        }
    }
}

static const wn_trie_node_t *wn_find_node(const wn_index_t *index,
                                          const unsigned char *key,
                                          size_t length) {
    const wn_trie_node_t *node = index->root;
    const size_t bit_count = length * 8u;
    size_t bit_index;

    for (bit_index = 0; bit_index < bit_count; ++bit_index) {
        node = node->child[wn_key_bit(key, bit_index)];
        if (node == NULL) {
            return NULL;
        }
    }
    return node;
}

wn_index_t *wn_index_create(void) {
    wn_index_t *index = (wn_index_t *)calloc(1u, sizeof(wn_index_t));
    if (index == NULL) {
        return NULL;
    }
    index->root = wn_node_create();
    if (index->root == NULL) {
        free(index);
        return NULL;
    }
    return index;
}

void wn_index_destroy(wn_index_t *index) {
    if (index == NULL) {
        return;
    }
    wn_free_tree(index->root);
    free(index);
}

wn_status_t wn_index_insert(wn_index_t *index,
                            const char *key,
                            wn_index_key_kind_t key_kind,
                            const wn_lexical_entry_t *entry) {
    const unsigned char *bytes = (const unsigned char *)key;
    size_t length;
    size_t wordform_length;
    size_t bit_count;
    size_t bit_index;
    size_t missing_at;
    wn_trie_node_t *node;
    wn_trie_node_t *parent;
    wn_index_record_t *record;
    wn_status_t status;

    if (index == NULL || entry == NULL || entry->stable_id == NULL ||
        entry->stable_id[0] == '\0' || entry->wordform == NULL ||
        entry->wordform[0] == '\0' || !wn_is_language(entry->language) ||
        !wn_is_key_kind(key_kind)) {
        return WN_INVALID_ARGUMENT;
    }
    if (index->record_count == SIZE_MAX) {
        return WN_OUT_OF_MEMORY;
    }

    status = wn_measure_key(key, false, &length);
    if (status != WN_OK) {
        return status;
    }
    status = wn_measure_key(entry->wordform, false, &wordform_length);
    if (status != WN_OK) {
        return status;
    }
    if (wordform_length == 0u) {
        return WN_INVALID_ARGUMENT;
    }
    status = wn_validate_key_kind(key, key_kind, entry);
    if (status != WN_OK) {
        return status;
    }
    bit_count = length * 8u;
    node = index->root;
    parent = NULL;
    missing_at = bit_count;

    for (bit_index = 0; bit_index < bit_count; ++bit_index) {
        const unsigned branch = wn_key_bit(bytes, bit_index);
        if (node->child[branch] == NULL) {
            parent = node;
            missing_at = bit_index;
            break;
        }
        node = node->child[branch];
    }

    record = (wn_index_record_t *)malloc(sizeof(wn_index_record_t));
    if (record == NULL) {
        return WN_OUT_OF_MEMORY;
    }
    record->entry = entry;
    record->key_kind = key_kind;
    record->next = NULL;

    if (missing_at == bit_count) {
        wn_index_record_t *existing;
        for (existing = node->records_head; existing != NULL;
             existing = existing->next) {
            if (existing->entry == entry && existing->key_kind == key_kind) {
                free(record);
                return WN_DUPLICATE;
            }
        }
        if (node->records_tail == NULL) {
            node->records_head = record;
        } else {
            node->records_tail->next = record;
        }
        node->records_tail = record;
        index->record_count += 1u;
        return WN_OK;
    }

    {
        wn_trie_node_t *chain_head = NULL;
        wn_trie_node_t *chain_tail = NULL;

        for (bit_index = missing_at; bit_index < bit_count; ++bit_index) {
            wn_trie_node_t *created = wn_node_create();
            if (created == NULL) {
                wn_free_tree(chain_head);
                free(record);
                return WN_OUT_OF_MEMORY;
            }
            if (chain_head == NULL) {
                chain_head = created;
            } else {
                chain_tail->child[wn_key_bit(bytes, bit_index)] = created;
            }
            chain_tail = created;
        }
        chain_tail->records_head = record;
        chain_tail->records_tail = record;
        parent->child[wn_key_bit(bytes, missing_at)] = chain_head;
        index->record_count += 1u;
    }

    return WN_OK;
}

static wn_status_t wn_validate_lookup(const wn_index_t *index,
                                      const char *key,
                                      wn_language_t language,
                                      size_t *length_out,
                                      size_t *visited) {
    wn_status_t status;

    if (visited != NULL) {
        *visited = 0u;
    }
    if (index == NULL || visited == NULL || !wn_is_language_filter(language)) {
        return WN_INVALID_ARGUMENT;
    }
    status = wn_measure_key(key, true, length_out);
    return status;
}

static bool wn_matches_language(const wn_index_record_t *record,
                                wn_language_t language) {
    return language == WN_LANG_ANY || record->entry->language == language;
}

static wn_status_t wn_visit_records(const wn_trie_node_t *node,
                                    wn_language_t language,
                                    wn_index_visit_fn visitor,
                                    void *context,
                                    size_t *visited,
                                    bool *keep_going) {
    const wn_index_record_t *record;

    for (record = node->records_head; record != NULL; record = record->next) {
        if (!wn_matches_language(record, language)) {
            continue;
        }
        if (*visited == SIZE_MAX) {
            return WN_OUT_OF_MEMORY;
        }
        *visited += 1u;
        if (visitor != NULL && !visitor(record->entry, record->key_kind, context)) {
            *keep_going = false;
            return WN_OK;
        }
    }
    return WN_OK;
}

wn_status_t wn_index_visit_exact(const wn_index_t *index,
                                 const char *key,
                                 wn_language_t language,
                                 wn_index_visit_fn visitor,
                                 void *context,
                                 size_t *visited) {
    size_t length;
    wn_status_t status = wn_validate_lookup(index, key, language, &length, visited);
    const wn_trie_node_t *node;
    bool keep_going = true;

    if (status != WN_OK) {
        return status;
    }
    if (length == 0u) {
        return WN_INVALID_ARGUMENT;
    }
    node = wn_find_node(index, (const unsigned char *)key, length);
    if (node == NULL) {
        return WN_OK;
    }
    return wn_visit_records(node, language, visitor, context, visited, &keep_going);
}

static bool wn_stack_push(wn_node_stack_t *stack, const wn_trie_node_t *node) {
    if (stack->count == stack->capacity) {
        size_t new_capacity = stack->capacity == 0u ? 32u : stack->capacity * 2u;
        const wn_trie_node_t **new_items;

        if (new_capacity < stack->capacity ||
            new_capacity > SIZE_MAX / sizeof(*stack->items)) {
            return false;
        }
        new_items = (const wn_trie_node_t **)realloc(
            stack->items, new_capacity * sizeof(*stack->items));
        if (new_items == NULL) {
            return false;
        }
        stack->items = new_items;
        stack->capacity = new_capacity;
    }
    stack->items[stack->count++] = node;
    return true;
}

wn_status_t wn_index_visit_prefix(const wn_index_t *index,
                                  const char *prefix,
                                  wn_language_t language,
                                  wn_index_visit_fn visitor,
                                  void *context,
                                  size_t *visited) {
    size_t length;
    wn_status_t status = wn_validate_lookup(index, prefix, language, &length, visited);
    const wn_trie_node_t *start;
    wn_node_stack_t stack = {0};
    bool keep_going = true;

    if (status != WN_OK) {
        return status;
    }
    start = wn_find_node(index, (const unsigned char *)prefix, length);
    if (start == NULL) {
        return WN_OK;
    }
    if (!wn_stack_push(&stack, start)) {
        free(stack.items);
        return WN_OUT_OF_MEMORY;
    }

    while (stack.count > 0u && keep_going) {
        const wn_trie_node_t *node = stack.items[--stack.count];
        status = wn_visit_records(node, language, visitor, context,
                                  visited, &keep_going);
        if (status != WN_OK || !keep_going) {
            break;
        }
        /* Push 1 first so 0 branches are visited first. */
        if (node->child[1] != NULL && !wn_stack_push(&stack, node->child[1])) {
            status = WN_OUT_OF_MEMORY;
            break;
        }
        if (node->child[0] != NULL && !wn_stack_push(&stack, node->child[0])) {
            status = WN_OUT_OF_MEMORY;
            break;
        }
    }

    free(stack.items);
    return status;
}

size_t wn_index_record_count(const wn_index_t *index) {
    return index == NULL ? 0u : index->record_count;
}
