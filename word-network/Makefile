CC ?= cc
CFLAGS ?= -std=c11 -Wall -Wextra -Werror -pedantic -O2

.PHONY: test clean

test:
	@test -n "$$TMPDIR" || { printf '%s' 'TMPDIR must point to a writable scratch directory' >&2; exit 2; }
	$(CC) $(CFLAGS) word_index.c test_word_index.c -o "$$TMPDIR/mineside-word-index-test"
	"$$TMPDIR/mineside-word-index-test"

clean:
	@if [ -n "$$TMPDIR" ]; then rm -f "$$TMPDIR/mineside-word-index-test"; fi
