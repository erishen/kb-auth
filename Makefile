# knowledge/kb-auth —— 集中 ABAC 管理服务（kb-auth）
#
# 依赖：
#   共享引擎 ../shared/*.lume（与各消费方同一事实源；公开克隆需 shared 仓同级或 submodule）
#   lume 工具链（bin/lume）—— 见下方 LUME_DIR 解析逻辑
#
# 常用：
#   make dev       宿主起服务 → http://127.0.0.1:8097（需 lume 工具链）
#   make check     宿主 type-check server.lume + 共享引擎单测
#   make test      共享引擎单测 + 容器内 entrypoint 行为测（后者要 docker）
#   make docker    容器化构建 + 后台启动 → http://127.0.0.1:10098
#   make docker-stop  停容器（卷 kb-auth-shared 保留）
#
# lume 工具链位置（构建 / 运行 / 单测都需要）。解析优先级：
#   ① 环境变量或命令行 LUME_DIR（如 `make dev LUME_DIR=/abs/path/to/lume`）；
#   ② 默认的相对路径 ../../lume/lume 指向「与 lume 源码树同级」的本地布局（维护者开箱即用）；
#   ③ 若默认路径不存在，自动回退到 PATH 上的 `lume`（公开克隆装好 lume 即可零配置）。
# 因此无需把 LUME_DIR 写进 .env（make 不读 .env）；覆盖方式请用环境变量或命令行。
LUME_DIR  ?= ../../lume/lume
ifeq ($(wildcard $(LUME_DIR)/bin/lume),)
  LUME      := $(if $(shell command -v lume 2>/dev/null),lume,$(LUME_DIR)/bin/lume)
else
  LUME      := $(LUME_DIR)/bin/lume
endif
SCRIPT    := server.lume
SHARED_DIR ?= ../shared

# lume 没解析到可执行文件时，给出可操作提示并中止。
# 没有这层守卫时，$(LUME) 会原样展开成一个不存在的路径，引擎单测子 make
# 的输出里一条 PASS 都没有、却因为 grep 不到 FAIL 而报「全部通过」—— 假绿。
define require_lume
	@if [ -z "$(LUME)" ] || ! command -v "$(LUME)" >/dev/null 2>&1; then \
	  echo "==> 找不到 lume 运行时（解析结果：$(or $(LUME),空)）"; \
	  echo "    装官方 release 二进制："; \
	  echo "      VER=v0.15.3"; \
	  echo "      curl -fsSL -o /tmp/lume.tar.gz \\"; \
	  echo "        https://github.com/erishen/lume/releases/download/\$$VER/lume-linux-x64.tar.gz"; \
	  echo "      tar -xzf /tmp/lume.tar.gz && sudo install -m755 lume-linux-x64/bin/lume /usr/local/bin/lume"; \
	  echo "    或用命令行指定：make <target> LUME_DIR=/abs/path/to/lume"; \
	  exit 1; \
	fi
endef

.PHONY: dev check test engine-test entrypoint-test yield-test docker docker-stop check-shared

dev:
	$(call require_lume)
	@echo "==> 集中 ABAC 管理服务启动于 http://127.0.0.1:8097"
	@$(LUME) $(SCRIPT)

# 引擎是被本服务和各消费方共用的一份实现，改这里必须过它的单测：
# local / central / corrupt / grants 四套环境各跑一遍（见 ../shared/Makefile 头注释）。
# 引擎在兄弟目录里（不是 submodule）：缺失时给出可操作提示，而不是
# "make: *** ../shared: No such file or directory"。
check-shared:
	@if [ ! -f $(SHARED_DIR)/abac.lume ]; then \
	  echo "==> 找不到共享引擎 $(SHARED_DIR)/abac.lume"; \
	  echo "    server.lume 写的是 import \"../shared/abac.lume\"，引擎必须与本仓**同级**："; \
	  echo "      mkdir -p kb && cd kb"; \
	  echo "      git clone https://github.com/erishen/kb-auth.git"; \
	  echo "      git clone https://github.com/erishen/kb-auth-shared.git shared"; \
	  echo "    （目录名必须是 shared）"; \
	  exit 1; \
	fi

engine-test: check-shared
	$(call require_lume)
	@$(MAKE) --no-print-directory -C $(SHARED_DIR) test

# entrypoint 跑在 scratch+busybox 里，宿主 macOS 复现不了，只能进容器测。
entrypoint-test:
	@sh tools/test-entrypoint.sh

# 验「项目 entrypoint 的集中身份让位分支」（默认 project-a；用法：make yield-test PROJ=project-b）。
# 拿新脚本 ro 挂进各自镜像跑，不重建镜像、不碰在线容器。
# CI 里由 check.yml 的 `yield` job 跑：复刻 work/knowledge/ 布局（checkout 四仓进
# knowledge/{}），构建 math:latest / chinese:latest 后 `make yield-test PROJ=math|chinese`。
# 本地跑仍需消费方镜像在本地（docker images 里有 math:latest / chinese:latest）。
PROJ ?= project-a
yield-test:
	@sh tools/test-central-yield.sh $(PROJ)

check: engine-test
	$(call require_lume)
	@echo "==> type-check server.lume + 共享引擎"
	@$(LUME) --check $(SCRIPT)
	@$(LUME) --check $(SHARED_DIR)/abac.lume
	@$(LUME) --check $(SHARED_DIR)/admin.lume

# make test = 不需要 docker 的部分 + 需要 docker 的部分都跑一遍
test: check entrypoint-test

# --- 弱网/离线构建：本地 lume 静态包自动注入 ---
# work/.cache/lume 里有 x64 静态包时，docker 目标会先把它拷进 docker/lume-local/，
# 构建时 Dockerfile 就跳过 GitHub 下载（sha256 + 版本护栏在 shared/docker/fetch-lume.sh）。
# 显式覆盖：make docker LUME_LOCAL_PKG=/path/lume-linux-x64-static.tar.gz
WORK_ROOT ?= ../..
LUME_LOCAL_PKG ?= $(wildcard $(WORK_ROOT)/.cache/lume/lume-linux-x64-static.tar.gz)

lume-local-inject:
	@if [ -n "$(LUME_LOCAL_PKG)" ]; then \
	  test -f "$(LUME_LOCAL_PKG)" || { echo "LUME_LOCAL_PKG 不存在: $(LUME_LOCAL_PKG)" >&2; exit 1; }; \
	  mkdir -p docker/lume-local; \
	  cp "$(LUME_LOCAL_PKG)" docker/lume-local/lume-static.tar.gz; \
	  if [ -f "$(LUME_LOCAL_PKG).sha256" ]; then cp "$(LUME_LOCAL_PKG).sha256" docker/lume-local/lume-static.tar.gz.sha256; fi; \
	  echo "==> 已注入本地 lume 包（离线构建，不连 GitHub）"; \
	fi

lume-local-clean:
	@rm -f docker/lume-local/lume-static.tar.gz docker/lume-local/lume-static.tar.gz.sha256

docker: lume-local-inject
	@cd $(CURDIR) && docker compose -f docker-compose.yml up -d --build
	@$(MAKE) -s lume-local-clean
	@echo "==> http://127.0.0.1:$${DOCKER_PORT:-10098}/ （集中账号/审计/跨项目决策；healthcheck 约 5s 就绪）"

docker-stop:
	@cd $(CURDIR) && docker compose -f docker-compose.yml down
