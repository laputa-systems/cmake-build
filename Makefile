export TMPDIR := $(CURDIR)/.work/tmp
XSH ?= sh bootstrap/buildlib-tasks
XSHT ?= sh bootstrap/xsht
TARGET ?=
TARGET_ARG = $(if $(TARGET),--target $(TARGET))
TEST_XSH = tests/acceptance/archive/run.xsh tests/acceptance/basic/run.xsh tests/acceptance/graph/run.xsh $(if $(wildcard tests/acceptance/network/run.xsh),tests/acceptance/network/run.xsh tests/acceptance/network/internet/run.xsh) tests/benchmark/run.xsh tests/fixtures/provenance/run.xsh tests/projects/run.xsh tests/projects/upstream.xsh tests/tls/cases.xsh tests/tls/run.xsh
TEST_CI_TARGET = x86_64-unknown-linux-musl
TEST_CI_PATH = /src/.work/tools:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

.PHONY: test test-native test-ci build verify lint clean fetch package repro controller-test reproduction-git-test setup bench bench-check bench-list

setup:
	sh scripts/setup-dev

fetch:
	mkdir -p "$(TMPDIR)"
	$(XSH) build.xsh fetch $(TARGET_ARG)

build:
	mkdir -p "$(TMPDIR)"
	$(XSH) build.xsh build $(TARGET_ARG)
	$(XSH) build.xsh package $(TARGET_ARG)

package:
	mkdir -p "$(TMPDIR)"
	$(XSH) build.xsh package $(TARGET_ARG)

verify:
	mkdir -p "$(TMPDIR)"
	$(XSH) build.xsh qualify $(TARGET_ARG)

repro:
	mkdir -p "$(TMPDIR)"
	$(XSH) build.xsh reproduce $(TARGET_ARG)

controller-test:
	mkdir -p "$(TMPDIR)"
	$(XSHT) test $(TARGET_ARG)

test-native:
	mkdir -p "$(TMPDIR)"
	CMAKE_REQUIRE_NATIVE=1 $(XSHT) test native

lint:
	mkdir -p "$(TMPDIR)"
	$(XSHT) check build.xsh scripts tests $(TEST_XSH)

clean:
	@for parent in ./.work; do \
	  if test -L "$$parent"; then printf '%s\n' "make clean: $$parent must be a local directory" >&2; exit 1; fi; \
	done
	@for artifact in ./.work/build ./.work/rust ./.work/phases; do \
	  if test -L "$$artifact" || { test -e "$$artifact" && ! test -d "$$artifact"; }; then \
	    printf '%s\n' "make clean: $$artifact must be a local build directory" >&2; exit 1; \
	  fi; \
	done
	rm -rf -- ./.work/build ./.work/rust ./.work/phases ./.ruff_cache

test: controller-test

reproduction-git-test:
	mkdir -p "$(TMPDIR)"
	$(XSHT) test reproduction

bench:
	mkdir -p "$(TMPDIR)"
	$(XSH) scripts/bench.xsh $(BENCH_ARGS)

bench-check:
	mkdir -p "$(TMPDIR)"
	$(XSH) scripts/bench.xsh --check $(BENCH_ARGS)

bench-list:
	mkdir -p "$(TMPDIR)"
	$(XSH) scripts/bench.xsh --list

test-ci:
	mkdir -p "$(TMPDIR)"
	$(XSH) build.xsh doctor --target $(TEST_CI_TARGET)
	$(XSHT) test
