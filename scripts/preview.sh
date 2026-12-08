#!/usr/bin/env bash
# findR 测试版出包脚本（仓库根手动跑）—— 推当前分支并触发 GitHub Actions 的 preview 预发布构建。
#
#   用法：bash scripts/preview.sh                # 先跑本地验收网再推并触发
#         SKIP_TESTS=1 bash scripts/preview.sh   # 跳过本地验收网（赶时间时用）
#
# 与 release.sh 的区别：
#   - 可以在任意分支跑，不改 pubspec.yaml 版本号，不打正式 vX.Y.Z tag；
#   - CI 走同一套测试、三道产物断言与正式签名证书，编完后覆盖更新 GitHub 上固定的
#     `preview` 预发布（prerelease: true, make_latest: false），不上 Gitee，对正式用户完全不可见；
#   - 出包后在手机里打开「设置 → 关于 Findr → 长按 Findr → 获取测试版」即可直接下载覆盖安装。
set -euo pipefail

cd "$(dirname "$0")/.."

FLUTTER_BIN_DIR="/d/my-software/scoop/apps/flutter/current/bin"
WORKFLOW_FILE="flutter.yml"

say() { printf '%s\n' "$*"; }
die() { printf '\n[错误] %s\n' "$*" >&2; exit 1; }

say "========================================"
say "  findR 测试版构建（preview）"
say "========================================"
say ""

# ── 1/4 前置：工作区干净、gh 可用 ────────────────────────────────────────────
git diff --quiet && git diff --cached --quiet \
  || die "工作区有未提交的改动，请先提交或 stash 再发测试版"

branch="$(git rev-parse --abbrev-ref HEAD)"
[ "$branch" != "HEAD" ] || die "当前处于 detached HEAD，请切到一个具名分支再跑"

command -v gh >/dev/null 2>&1 || die "未找到 gh 命令（GitHub CLI），请先安装并执行 gh auth login"
gh auth status >/dev/null 2>&1 || die "gh 尚未登录，请先执行 gh auth login"

short_sha="$(git rev-parse --short HEAD)"
subject="$(git log -1 --pretty=%s)"
say "[1/4] 分支：$branch    提交：$short_sha（$subject）"

# ── 2/4 本地验收网 ───────────────────────────────────────────────────────────
if [ "${SKIP_TESTS:-0}" = "1" ]; then
  say "[2/4] 按 SKIP_TESTS=1 跳过本地验收网（CI 侧仍会完整跑一遍）"
else
  if ! command -v flutter >/dev/null 2>&1 && [ -x "$FLUTTER_BIN_DIR/flutter" ]; then
    export PATH="$FLUTTER_BIN_DIR:$PATH"
  fi
  if ! command -v flutter >/dev/null 2>&1; then
    say "[2/4] ⚠️ 找不到 flutter 命令，跳过本地验收网（CI 侧仍会完整跑一遍）"
  else
    say "[2/4] 本地验收网：core 分析 + 测试，app 分析 + 测试"
    ( cd packages/findr_core && dart analyze && dart test )
    flutter analyze
    flutter test
  fi
fi

# ── 3/4 推当前分支 ───────────────────────────────────────────────────────────
say "[3/4] 推送分支 $branch 到 origin …"
git push -u origin "$branch"

# ── 4/4 触发 workflow_dispatch 构建 preview ──────────────────────────────────
say "[4/4] 触发 GitHub Actions 测试版构建（$WORKFLOW_FILE @ $branch）…"
gh workflow run "$WORKFLOW_FILE" --ref "$branch"

repo="$(git remote get-url origin | sed -e 's#.*github.com[:/]##' -e 's#\.git$##')"
say ""
say "========================================"
say "  已触发 preview 测试版构建"
say "    分支     $branch @ $short_sha"
say "    进度     https://github.com/$repo/actions/workflows/$WORKFLOW_FILE"
say "    下载页   https://github.com/$repo/releases/tag/preview"
say "    手机端   设置 → 关于 Findr → 长按 Findr → 获取测试版"
say "========================================"
