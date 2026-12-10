# Qwen4-35B-A3B on RTX 5060 Ti — 常用命令
# 全部目标都可直接执行，例如：make check / make bench

SHELL := /usr/bin/env bash
.DEFAULT_GOAL := help

.PHONY: help install check start stop restart status logs doctor bench smoke service uninstall clean

help: ## 显示帮助
	@awk 'BEGIN {FS = ":.*## "; printf "\n用法: make <目标>\n\n"} /^[a-zA-Z_-]+:.*## / {printf "  \033[36m%-12s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)
	@printf "\n首次使用: make check && make install && make start\n\n"

check: ## 只做环境检查，不改动任何文件
	./install.sh --check

install: ## 安装运行时、依赖和模型（可重复执行，断点续传）
	./install.sh

start: ## 后台启动服务并等待就绪
	./bin/start.sh

stop: ## 优雅停止（绝不 kill -9）
	./bin/stop.sh

restart: stop start ## 重启

status: ## 查看服务、显存、内存与健康状态
	./bin/status.sh

logs: ## 实时查看日志（Ctrl-C 退出）
	./bin/logs.sh -f

doctor: ## 完整自检并给出修复建议
	./bin/doctor.sh

bench: ## 跑性能基准（含 8K 预填）
	./bin/bench.sh

smoke: ## 只跑功能冒烟测试（chat/JSON/工具调用）
	./bin/bench.sh --smoke

service: ## 安装并启用开机自启的 systemd 用户服务
	./install.sh --service

uninstall: ## 卸载服务与运行时（保留模型）
	./uninstall.sh

clean: ## 删除日志、缓存与本机生成的配置（保留模型和运行时）
	rm -rf logs run results cache cache-* config.json env.sh
	@echo "已清理日志、缓存和本机配置。"
