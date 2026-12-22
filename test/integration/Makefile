SHELL := /usr/bin/env bash

WORKSPACE_ROOT ?= $(abspath $(CURDIR)/../../..)
SYMPHONY_DIR   ?= $(WORKSPACE_ROOT)/symphony
SYMPHONY_REF   ?=
PROFILE        ?= ci-4cpu
SUITES         ?= basic

.PHONY: it-build it-up it-down it-test it-logs it-validate-profile

it-validate-profile:
	bash scripts/validate-profile.sh "profile/$(PROFILE)"

it-build:
	WORKSPACE_ROOT="$(WORKSPACE_ROOT)" SYMPHONY_DIR="$(SYMPHONY_DIR)" SYMPHONY_REF="$(SYMPHONY_REF)" bash scripts/build-images.sh

it-up:
	WORKSPACE_ROOT="$(WORKSPACE_ROOT)" SYMPHONY_DIR="$(SYMPHONY_DIR)" PROFILE="$(PROFILE)" bash scripts/up.sh

it-down:
	bash scripts/down.sh

it-test:
	SUITES="$(SUITES)" bash scripts/test.sh "$(SUITES)"

it-logs:
	bash scripts/logs.sh
