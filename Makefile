.DEFAULT_GOAL := help
SHELL := /bin/bash
export KUBECONFIG := $(CURDIR)/.local/apple.kubeconfig
CLUSTER_NAME := clickhouse-s3
KUBECTL := kubectl --context $(CLUSTER_NAME) -n clickhouse

include scripts/*.mk

.PHONY: help up down smoke

help:
	@echo "make preload Warm the Mac image cache for local bootstrap"
	@echo "make up      Bootstrap the local ClickHouse cluster"
	@echo "make down    Delete the local cluster and its ClickHouse and Silo data"
	@echo "make migrate Apply Goose migrations to the writer and reader"
	@echo "make close BUSINESS_DATE=YYYY-MM-DD   Publish the daily financial close"
	@echo "make smoke   Verify writer-to-reader refresh and read-only access"

up: clickhouse-setup

down: cluster-delete

smoke: verify-refresh verify-reader-access
