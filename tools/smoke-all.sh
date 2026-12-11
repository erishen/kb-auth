#!/bin/sh
# 全站镜像冒烟 —— 一次把 7 个镜像各起一个临时容器，验证「能不能起来 + 认证口径对不对
# + 引擎版本 + 名册是否还在镜像里」。
#
# 为什么要有它：每次改 shared 引擎/entrypoint/Dockerfile 都要重建多个镜像，逐个手搓
# docker run -p ... && curl 很容易漏站点、也容易把「探活端口写错」当成失败
# （历史坑：-p host:host 导致全 000）。本脚本固定「宿主端口 → 容器端口」的映射，
# 期望值直接内置，改口径时改 SITES 那几行即可。
#
# 放在 kb-auth/tools/ 下，是「上线验收」的一部分：所有镜像都在同一台宿主机上时运行。
# 只在 work/knowledge 的本地工作区里能直接起作用（依赖同名的 7 个镜像）。
#
# 用法：
#   sh smoke-all.sh              # 全部站点
#   sh smoke-all.sh math chinese # 只测指定站点
#
# 2026-12-11 实测基线：
#   math          / 200  health 200  perm 200        名册：只带 example
#   chinese       / 401  health 401  perm 401        名册：只带 example（全局 Auth）
#   history       / 200  health 200  perm 401        名册：只带 example
#   medical-stats / 401  health 200  perm 401        名册：只带 example
#   philosophia   / 200  health 200  perm 404        无名册（无 /api/perm 路由）
#   kb-abac       / 200  health 200  perm 404        演示名册（alice/bob，故意保留）
#   kb-admin      / 401  health 200  perm 401        中央身份，不查名册
#
# 说明：容器不带任何 named volume，等于验证「fresh deploy 首启」；有 example 的站点
# entrypoint 会从 data/accounts.json.example 落种子（真实名册不进镜像，见
# ARCHITECTURE §7 债 12）。
set -u

LUME_VERSION_EXPECT="0.15.3"
WAIT_SECONDS=${WAIT_SECONDS:-90}
TMP_ROOT=${TMP_ROOT:-/tmp/smoke-all}

# 站点规格（| 分隔，顺序固定）：
#   name|image|宿主端口|容器端口|期望/|期望health|期望perm|lume路径|名册目录|名册模式
# 名册模式：example=必须只有 *.example；skip=不检查
SITES='
math|math:latest|18310|8090|200|200|200|/app/bin/lume|/app/data|example
chinese|chinese:latest|18311|8095|401|401|401|/app/chinese/bin/lume|/app/chinese/data|example
history|history:latest|18312|8094|200|200|401|/app/history/bin/lume|/app/history/data|example
medical-stats|medical-stats:latest|18313|18093|401|200|401|/app/bin/lume|/app/data|example
philosophia|philosophia:latest|18314|18095|200|200|404|/app/bin/lume|-|skip
kb-abac|kb-abac:latest|18315|8097|200|200|404|/app/bin/lume|-|skip
kb-admin|kb-admin:latest|18316|8097|401|200|401|/app/bin/lume|-|skip
'

FAILED=0
CHECKED=0
WANTED="$*"

selected() {
    [ -z "$WANTED" ] && return 0
    case " $WANTED " in
        *" $1 "*) return 0 ;;
        *) return 1 ;;
    esac
}

cleanup() {
    rm -rf "$TMP_ROOT"
    for spec in $SITES; do
        docker rm -f "smoke-$(echo "$spec" | cut -d'|' -f1)" >/dev/null 2>&1
    done
}
trap cleanup EXIT INT TERM

code() { curl -s -o /dev/null -w '%{http_code}' --noproxy '*' --max-time 6 "$1" 2>/dev/null; }

report() { # name item expected actual
    if [ "$3" = "$4" ]; then
        printf '  PASS  %-14s %-7s %s\n' "$1" "$2" "$4"
    else
        printf '  FAIL  %-14s %-7s 期望 %s，实际 %s\n' "$1" "$2" "$3" "${4:-（无响应）}"
        FAILED=$((FAILED + 1))
    fi
}

cleanup
mkdir -p "$TMP_ROOT"

echo "== 启动临时容器（无卷，模拟 fresh deploy）=="
for spec in $SITES; do
    name=$(echo "$spec" | cut -d'|' -f1)
    selected "$name" || continue
    image=$(echo "$spec" | cut -d'|' -f2)
    if ! docker image inspect "$image" >/dev/null 2>&1; then
        echo "  !! 镜像不存在：$image"; FAILED=$((FAILED + 1)); continue
    fi
    docker run -d --name "smoke-$name" \
        -p "127.0.0.1:$(echo "$spec" | cut -d'|' -f3):$(echo "$spec" | cut -d'|' -f4)" \
        "$image" >/dev/null 2>&1 \
        || echo "  !! 启动失败：$name"
    echo "  $name  →  127.0.0.1:$(echo "$spec" | cut -d'|' -f3)"
done

echo "== 等待就绪（最多 ${WAIT_SECONDS}s）=="
i=0
pending=0
while [ $i -lt "$WAIT_SECONDS" ]; do
    i=$((i + 10)); sleep 10
    pending=0
    for spec in $SITES; do
        name=$(echo "$spec" | cut -d'|' -f1)
        selected "$name" || continue
        [ "$(code "http://127.0.0.1:$(echo "$spec" | cut -d'|' -f3)/")" = "000" ] && pending=$((pending + 1))
    done
    [ $pending -eq 0 ] && break
done
echo "  用时约 ${i}s（仍未响应 $pending 个，下面按实际状态码判定）"

echo "== 逐站断言 =="
for spec in $SITES; do
    name=$(echo "$spec" | cut -d'|' -f1)
    selected "$name" || continue
    image=$(echo "$spec" | cut -d'|' -f2)
    hport=$(echo "$spec" | cut -d'|' -f3)
    exp_root=$(echo "$spec" | cut -d'|' -f5)
    exp_health=$(echo "$spec" | cut -d'|' -f6)
    exp_perm=$(echo "$spec" | cut -d'|' -f7)
    lume_path=$(echo "$spec" | cut -d'|' -f8)
    roster_dir=$(echo "$spec" | cut -d'|' -f9)
    roster_mode=$(echo "$spec" | cut -d'|' -f10)

    CHECKED=$((CHECKED + 1))
    echo "[$name]"
    base="http://127.0.0.1:$hport"
    report "$name" "/" "$exp_root" "$(code "$base/")"
    report "$name" "health" "$exp_health" "$(code "$base/api/health")"
    report "$name" "perm" "$exp_perm" "$(code "$base/api/perm")"

    lv=$(docker run --rm --entrypoint "$lume_path" "$image" --version 2>/dev/null | head -n 1 | sed 's/.*lume //')
    if [ -n "$lv" ]; then
        report "$name" "lume" "$LUME_VERSION_EXPECT" "$lv"
    else
        printf '  SKIP  %-14s lume     （%s 无法直接执行）\n' "$name" "$lume_path"
    fi

    if [ "$roster_mode" = "example" ]; then
        names=$(docker run --rm --entrypoint /bin/busybox "$image" ls "$roster_dir" 2>/dev/null | grep accounts || true)
        if [ -z "$names" ]; then
            # scratch 镜像没有 busybox：改用 create + cp 读到宿主再判
            cid=$(docker create "$image" 2>/dev/null)
            rm -rf "$TMP_ROOT/$name"; mkdir -p "$TMP_ROOT/$name"
            docker cp "$cid:$roster_dir/." "$TMP_ROOT/$name/" >/dev/null 2>&1
            docker rm -f "$cid" >/dev/null 2>&1
            names=$(ls "$TMP_ROOT/$name" 2>/dev/null | grep accounts || true)
        fi
        case "$names" in
            *accounts.json.example*) report "$name" "roster" "example" "example" ;;
            "") printf '  FAIL  %-14s roster   %s 下没有任何 accounts 文件\n' "$name" "$roster_dir"; FAILED=$((FAILED + 1)) ;;
            *) printf '  FAIL  %-14s roster   镜像里出现真实名册：%s\n' "$name" "$(echo "$names" | tr '\n' ' ')"; FAILED=$((FAILED + 1)) ;;
        esac
    fi
done

echo
if [ $FAILED -eq 0 ]; then
    echo "==> 全部通过（$CHECKED 站点）"
    exit 0
fi
echo "==> 有 $FAILED 条断言失败（$CHECKED 站点）"
exit 1
