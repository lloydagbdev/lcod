# A Makefile for a small C project, written for the syntax corpus.
# It has variables, a pattern rule, phony targets, conditionals and shell recipes.

CC        ?= cc
CFLAGS    := -std=c17 -Wall -Wextra -O2
CPPFLAGS  += -Isrc -D_POSIX_C_SOURCE=200809L
LDFLAGS   :=
LDLIBS    := -lm
PREFIX    ?= /usr/local
VERSION   := 1.3.0

SRC_DIR   := src
OBJ_DIR   := build
BIN       := $(OBJ_DIR)/tool
SOURCES   := $(wildcard $(SRC_DIR)/*.c)
OBJECTS   := $(patsubst $(SRC_DIR)/%.c,$(OBJ_DIR)/%.o,$(SOURCES))
HEADERS   := $(wildcard $(SRC_DIR)/*.h)

.DEFAULT_GOAL := all
.PHONY: all clean install uninstall check dist

all: $(BIN)

# A pattern rule: every .c becomes a .o next to it under build/.
$(OBJ_DIR)/%.o: $(SRC_DIR)/%.c $(HEADERS) | $(OBJ_DIR)
	$(CC) $(CPPFLAGS) $(CFLAGS) -MMD -MP -c $< -o $@

$(BIN): $(OBJECTS)
	$(CC) $(LDFLAGS) -o $@ $(OBJECTS) $(LDLIBS)

$(OBJ_DIR):
	mkdir -p $@

check: $(BIN)
	@echo "running the test suite for $(VERSION)"
	./$(BIN) --self-test
	./scripts/check-style.sh $(SOURCES)

install: $(BIN)
	install -d $(DESTDIR)$(PREFIX)/bin
	install -m 0755 $(BIN) $(DESTDIR)$(PREFIX)/bin/tool
	install -d $(DESTDIR)$(PREFIX)/share/doc/tool
	install -m 0644 README.md $(DESTDIR)$(PREFIX)/share/doc/tool/

uninstall:
	rm -f $(DESTDIR)$(PREFIX)/bin/tool
	rm -rf $(DESTDIR)$(PREFIX)/share/doc/tool

dist: clean
	@mkdir -p dist
	tar --exclude=dist --exclude=.git -czf dist/tool-$(VERSION).tar.gz .
	@echo "wrote dist/tool-$(VERSION).tar.gz"

clean:
	rm -rf $(OBJ_DIR) dist
	@echo "cleaned $(OBJ_DIR) and dist"

ifdef VERBOSE
Q :=
else
Q := @
endif

# A recipe that calls the shell and uses an automatic variable.
sizes: $(BIN)
	$(Q)size $(BIN) | sort -k4 -n
	@echo "built from $(words $(SOURCES)) source files"

include config.mk

-include $(OBJECTS:.o=.d)
