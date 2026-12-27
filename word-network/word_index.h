#ifndef MINESIDE_WORD_INDEX_H
#define MINESIDE_WORD_INDEX_H

#include <stdbool.h>
#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    WN_LANG_ANY = 0,
    WN_LANG_ZH = 1,
    WN_LANG_JA = 2,
    WN_LANG_EN = 3
} wn_language_t;

typedef enum {
    WN_KEY_WORDFORM = 1,
    WN_KEY_LEMMA = 2,
    WN_KEY_READING = 3,
    WN_KEY_ALIAS = 4
} wn_index_key_kind_t;

typedef struct wn_lexical_entry {
    const char *stable_id;
    wn_language_t language;
    const char *wordform;
    const char *lemma;
    const char *reading;
    const char *pos;
    const char *gloss;
} wn_lexical_entry_t;

typedef enum {
    WN_OK = 0,
    WN_INVALID_ARGUMENT,
    WN_INVALID_UTF8,
    WN_OUT_OF_MEMORY,
    WN_DUPLICATE
} wn_status_t;

typedef struct wn_index wn_index_t;

typedef bool (*wn_index_visit_fn)(const wn_lexical_entry_t *entry,
                                  wn_index_key_kind_t key_kind,
                                  void *context);

/* The index owns trie nodes and posting records, but borrows entry pointers.
 * Every indexed entry and its referenced strings must remain alive at stable
 * addresses until the index is destroyed. No pointer is serialized; persist
 * stable IDs instead. The API is not internally synchronized. */
wn_index_t *wn_index_create(void);
void wn_index_destroy(wn_index_t *index);

/* Insert a raw UTF-8 key. The language is carried by entry, not prefixed to
 * key, so identical spellings across languages share one terminal posting
 * list. WORD_FORM/LEMMA/READING keys must equal the corresponding entry field;
 * use ALIAS for an additional spelling. Duplicate triples are rejected. */
wn_status_t wn_index_insert(wn_index_t *index,
                            const char *key,
                            wn_index_key_kind_t key_kind,
                            const wn_lexical_entry_t *entry);

/* Exact lookup and UTF-8 byte-prefix enumeration. WN_LANG_ANY includes every
 * language. A NULL visitor counts matches without invoking a callback. The
 * optional visitor may return false to stop early. `visited` is required and
 * receives the number of matching records delivered/countable. Empty keys are
 * invalid for exact lookup; the empty prefix enumerates the entire index. */
wn_status_t wn_index_visit_exact(const wn_index_t *index,
                                 const char *key,
                                 wn_language_t language,
                                 wn_index_visit_fn visitor,
                                 void *context,
                                 size_t *visited);
wn_status_t wn_index_visit_prefix(const wn_index_t *index,
                                  const char *prefix,
                                  wn_language_t language,
                                  wn_index_visit_fn visitor,
                                  void *context,
                                  size_t *visited);

size_t wn_index_record_count(const wn_index_t *index);

#ifdef __cplusplus
}
#endif

#endif
