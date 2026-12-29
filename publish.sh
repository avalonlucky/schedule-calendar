#!/bin/bash
set -euo pipefail

if [ $# -lt 1 ]; then
  echo "用法: ./publish.sh <新版本号，如 2.2.0> [更新说明]"
  exit 1
fi

NEW_VER="$1"
NOTES="${2:-优化界面与使用体验}"
REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_BUNDLE="/Users/luban/Desktop/日程管理/日程管理.app"
APP_HTML="$APP_BUNDLE/Contents/Resources/项目日历.html"
REPO_HTML="$REPO_DIR/项目日历.html"

if [ -f "$APP_HTML" ]; then
  cp "$APP_HTML" "$REPO_HTML"
fi

/usr/bin/python3 - "$REPO_HTML" "$APP_HTML" "$REPO_DIR/version.json" "$NEW_VER" "$NOTES" <<'INNER_PY'
import datetime, hashlib, json, os, re, sys

repo_html, app_html, ver_json, new_ver, notes = sys.argv[1:6]
html = open(repo_html, "r", encoding="utf-8").read()
updated, count = re.subn(
    r'(<meta\s+name="app-version"\s+content=")[^"]+(")',
    r'\g<1>' + new_ver + r'\g<2>',
    html,
    count=1,
)
if count == 0:
    updated = html.replace('<meta name="viewport"', f'<meta name="app-version" content="{new_ver}"><meta name="viewport"', 1)

raw = updated.encode("utf-8")
open(repo_html, "wb").write(raw)
if os.path.isdir(os.path.dirname(app_html)):
    open(app_html, "wb").write(raw)

sha256 = hashlib.sha256(raw).hexdigest()
meta = {
    "version": new_ver,
    "notes": notes,
    "updatedAt": datetime.date.today().isoformat(),
    "htmlFile": "项目日历.html",
    "sha256": sha256,
}
with open(ver_json, "w", encoding="utf-8") as f:
    json.dump(meta, f, ensure_ascii=False, indent=2)
    f.write("\n")
print(f"Updated to v{new_ver}, sha256={sha256}")
INNER_PY

if [ -d "$APP_BUNDLE" ]; then
  codesign --force --deep --sign - "$APP_BUNDLE"
fi

cd "$REPO_DIR"
git add "项目日历.html" "version.json"
git commit -m "release: v$NEW_VER - $NOTES"
git push origin main
echo "已发布 v$NEW_VER 到 GitHub，所有用户打开即可收到更新提示！"
