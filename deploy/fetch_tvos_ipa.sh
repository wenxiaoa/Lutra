#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT_DIR="${LUTRA_OUT_DIR:-${HOME}/Downloads/LutraTV-IPA}"
WORKFLOW="${LUTRA_WORKFLOW:-build-tvos.yml}"
EXPECTED_BUNDLE_ID="${LUTRA_EXPECTED_BUNDLE_ID:-com.local.lutra.tv}"
FILE_VERSION="$(grep -E '^LUTRA_VERSION=' "$REPO_DIR/VERSION" 2>/dev/null | head -n 1 | cut -d'=' -f2- | tr -d '[:space:]' || true)"
EXPECTED_VERSION="${LUTRA_EXPECTED_VERSION:-$FILE_VERSION}"
if [[ -z "$EXPECTED_VERSION" ]]; then
  echo "ERROR: Missing LUTRA_VERSION in $REPO_DIR/VERSION (or pass --expected-version)." >&2
  exit 1
fi
ARTIFACT_NAME="${LUTRA_ARTIFACT_NAME:-LutraTV-${EXPECTED_VERSION}-tvOS-IPA}"
TARGET_FILENAME="${LUTRA_IPA_FILENAME:-LutraTV-${EXPECTED_VERSION}-tvOS.ipa}"
HEAD_SHA="${LUTRA_TARGET_SHA:-}"
BRANCH_FILTER="${LUTRA_BRANCH:-}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --sha)
      HEAD_SHA="$2"
      shift 2
      ;;
    --workflow)
      WORKFLOW="$2"
      shift 2
      ;;
    --branch)
      BRANCH_FILTER="$2"
      shift 2
      ;;
    --out-dir)
      OUT_DIR="$2"
      shift 2
      ;;
    --expected-version)
      EXPECTED_VERSION="$2"
      ARTIFACT_NAME="LutraTV-${EXPECTED_VERSION}-tvOS-IPA"
      TARGET_FILENAME="LutraTV-${EXPECTED_VERSION}-tvOS.ipa"
      shift 2
      ;;
    *)
      echo "未知参数: $1" >&2
      exit 2
      ;;
  esac
done

cd "$REPO_DIR"

if ! command -v gh >/dev/null 2>&1; then
  echo "未检测到 gh CLI，请先安装（例如 brew install gh）。" >&2
  exit 1
fi

if ! gh auth status >/dev/null 2>&1; then
  echo "GitHub CLI 尚未登录，请先执行 gh auth login。" >&2
  exit 1
fi

if [[ -z "$HEAD_SHA" ]]; then
  HEAD_SHA="$(git rev-parse HEAD)"
fi

echo "==> 1/4 正在查找提交 ${HEAD_SHA:0:7} 对应的 ${WORKFLOW} 工作流..."
RUN_ID=""
MAX_POLLS="${LUTRA_POLL_ATTEMPTS:-20}"
POLL_SLEEP="${LUTRA_POLL_SLEEP:-2}"

for _ in $(seq 1 "$MAX_POLLS"); do
  if [[ -n "$BRANCH_FILTER" ]]; then
    RUN_ID="$(gh run list --workflow "$WORKFLOW" --branch "$BRANCH_FILTER" --limit 20 --json databaseId,headSha --jq ".[] | select(.headSha == \"${HEAD_SHA}\") | .databaseId" | head -n 1 || true)"
  else
    RUN_ID="$(gh run list --workflow "$WORKFLOW" --limit 20 --json databaseId,headSha --jq ".[] | select(.headSha == \"${HEAD_SHA}\") | .databaseId" | head -n 1 || true)"
  fi
  if [[ -n "$RUN_ID" ]]; then
    break
  fi
  sleep "$POLL_SLEEP"
done

if [[ -z "$RUN_ID" ]]; then
  echo "未找到提交 ${HEAD_SHA:0:7} 对应的 ${WORKFLOW} 运行记录。" >&2
  exit 1
fi

echo "==> 2/4 等待云端编译完成（Run ID: ${RUN_ID}）..."
gh run watch "$RUN_ID" --exit-status

mkdir -p "$OUT_DIR"
TMP_DIR="$(mktemp -d "${OUT_DIR}/.lutra-fetch.XXXXXX")"
cleanup() {
  if [[ -n "${TMP_DIR:-}" && -d "$TMP_DIR" ]]; then
    rm -rf "$TMP_DIR"
  fi
}
trap cleanup EXIT

echo "==> 3/4 下载 ${ARTIFACT_NAME} 到隔离临时目录..."
gh run download "$RUN_ID" --name "$ARTIFACT_NAME" --dir "$TMP_DIR"

FOUND_IPA=""
while IFS= read -r -d '' candidate; do
  FOUND_IPA="$candidate"
  break
done < <(find "$TMP_DIR" -type f -name "*.ipa" -print0)

if [[ -z "$FOUND_IPA" || ! -s "$FOUND_IPA" ]]; then
  echo "下载目录中未找到有效的 .ipa 文件。" >&2
  exit 1
fi

echo "==> 4/4 校验 ZIP 完整性与 Payload Info.plist（Bundle ID / 版本号）..."
if ! unzip -tq "$FOUND_IPA" >/dev/null 2>&1; then
  echo "IPA ZIP 完整性校验失败：${FOUND_IPA}" >&2
  exit 1
fi

PLIST_ENTRY="$(unzip -Z1 "$FOUND_IPA" | grep -E '^Payload/[^/]+\.app/Info\.plist$' | head -n 1 || true)"
if [[ -z "$PLIST_ENTRY" ]]; then
  echo "IPA 缺少 Payload/*.app/Info.plist。" >&2
  exit 1
fi

INSPECT_PLIST="${TMP_DIR}/Info.plist"
unzip -p "$FOUND_IPA" "$PLIST_ENTRY" > "$INSPECT_PLIST"

ACTUAL_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$INSPECT_PLIST" 2>/dev/null || true)"
ACTUAL_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INSPECT_PLIST" 2>/dev/null || true)"

if [[ "$ACTUAL_BUNDLE_ID" != "$EXPECTED_BUNDLE_ID" ]]; then
  echo "IPA Bundle ID 校验失败：期望 ${EXPECTED_BUNDLE_ID}，实际 ${ACTUAL_BUNDLE_ID:-<empty>}" >&2
  exit 1
fi

if [[ "$ACTUAL_VERSION" != "$EXPECTED_VERSION" ]]; then
  echo "IPA 版本号校验失败：期望 ${EXPECTED_VERSION}，实际 ${ACTUAL_VERSION:-<empty>}" >&2
  exit 1
fi

TARGET_PATH="${OUT_DIR}/${TARGET_FILENAME}"
mv -f "$FOUND_IPA" "$TARGET_PATH"

echo ""
echo "已就绪（已通过 ZIP 与 Info.plist 校验）："
ls -lh "$TARGET_PATH"
if [[ "${LUTRA_NO_OPEN:-0}" != "1" ]]; then
  open -R "$TARGET_PATH" || open "$OUT_DIR"
fi
echo "把 Finder 中高亮的 ${TARGET_FILENAME} 拖进 Sideloadly 左侧图标，点 Start 安装即可。"
