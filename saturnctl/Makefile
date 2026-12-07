ODIN    ?= odin
FLAGS   ?= -vet -strict-style -warnings-as-errors
PREFIX  ?= $(HOME)/.local
BUILD   := build
BIN     := $(BUILD)/saturnctl
SOURCES := $(shell find . -name '*.odin' -not -path './$(BUILD)/*')

# Packages that contain *_test.odin files.
TEST_PACKAGES := $(sort $(dir $(shell find . -name '*_test.odin' -not -path './$(BUILD)/*')))

.PHONY: all build release install run test check clean

all: build

build: $(BIN)

$(BIN): $(SOURCES)
	@mkdir -p $(BUILD)
	$(ODIN) build . -out:$@ $(FLAGS) -debug

release: $(SOURCES)
	@mkdir -p $(BUILD)
	$(ODIN) build . -out:$(BIN) $(FLAGS) -o:speed

# Installs an optimized build as $(PREFIX)/bin/saturnctl, where the Pleamar
# Shell's logic finds it on PATH.
install: release
	install -Dm755 $(BIN) $(PREFIX)/bin/saturnctl

run: build
	./$(BIN) daemon --debug

test:
	@set -e; for pkg in $(TEST_PACKAGES); do \
		echo "== $$pkg"; \
		$(ODIN) test $$pkg $(FLAGS) -define:ODIN_TEST_LOG_LEVEL=warning; \
	done

check:
	$(ODIN) check . $(FLAGS)

clean:
	rm -rf $(BUILD)
