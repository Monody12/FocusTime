#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"

production_url="${FOCUS_PRODUCTION_URL:-https://focus.dluserver.cn}"
site_root="${FOCUS_SITE_ROOT:-/www/wwwroot/focus.dluserver.cn}"
server_root="${FOCUS_SERVER_ROOT:-/root/focus-timer-sync}"
flutter_bin="${FLUTTER_BIN:-/opt/flutter/bin/flutter}"
verify_only=false
skip_tests=false
skip_mirror=false

usage() {
  echo "Usage: tool/deploy_production.sh [--verify-only] [--skip-tests] [--skip-mirror]"
}

fail() {
  echo "ERROR: $*" >&2
  exit 1
}

while (($# > 0)); do
  case "$1" in
    --verify-only)
      verify_only=true
      ;;
    --skip-tests)
      skip_tests=true
      ;;
    --skip-mirror)
      skip_mirror=true
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      fail "Unknown argument: $1"
      ;;
  esac
  shift
done

for command_name in curl flock gh git jq nginx node npm pm2 sha256sum; do
  command -v "$command_name" >/dev/null 2>&1 || fail "Missing command: $command_name"
done
[[ -x "$flutter_bin" ]] || fail "Flutter executable not found: $flutter_bin"
[[ -d "$site_root/releases" ]] || fail "Site releases directory not found: $site_root/releases"
[[ -d "$server_root" ]] || fail "Server directory not found: $server_root"

lock_file="${FOCUS_DEPLOY_LOCK:-/var/lock/focusmytime-deploy.lock}"
exec 9>"$lock_file"
flock -n 9 || fail "Another FocusMyTime deployment is running"

version_line="$(sed -n 's/^version: *//p' pubspec.yaml)"
app_version="${version_line%%+*}"
build_number="${version_line##*+}"
server_version="$(node -p "require('./server/package.json').version")"
installer_version="$(sed -n 's/^AppVersion=//p' windows/packaging/inno_setup.iss)"
readme_version="$(sed -n 's/^当前版本：v\([^ ]*\).*/\1/p' README.md)"
release_tag="v$app_version"
server_node="$(node -p "require('./server/ecosystem.config.js').apps.find((app) => app.name === 'focus-timer-sync').interpreter || ''")"

[[ -n "$app_version" && "$build_number" != "$version_line" ]] || fail "Invalid pubspec version: $version_line"
[[ "$server_version" == "$app_version" ]] || fail "Server version $server_version does not match $app_version"
[[ "$installer_version" == "$app_version" ]] || fail "Installer version $installer_version does not match $app_version"
[[ "$readme_version" == "$app_version" ]] || fail "README version $readme_version does not match $app_version"
[[ -x "$server_node" ]] || fail "Configured server Node.js is not executable: $server_node"
server_node_dir="$(dirname "$server_node")"
server_npm="$server_node_dir/npm"
[[ -x "$server_npm" ]] || fail "npm is missing beside the configured Node.js: $server_npm"

# origin 可能是 ghfast 之类的下载代理 URL，gh 无法从中推断仓库，显式提取
gh_repo="${GH_REPO:-$(git remote get-url origin | sed -n -e 's#\.git$##' -e 's#.*/\([A-Za-z0-9_.-]*/[A-Za-z0-9_.-]*\)$#\1#p')}"
[[ -n "$gh_repo" ]] || fail "Cannot determine GitHub repository from origin remote"

gh release view "$release_tag" --repo "$gh_repo" --json tagName --jq '.tagName' 2>/dev/null |
  grep -Fxq "$release_tag" || fail "GitHub Release $release_tag does not exist"
git rev-parse --verify "$release_tag^{}" >/dev/null 2>&1 || fail "Local tag $release_tag does not exist"

# 仅校验真正上线运行的文件；server/test 与 tool 的后续修复不阻塞部署
runtime_paths=(assets lib pubspec.lock pubspec.yaml server/src server/package.json server/package-lock.json server/tsconfig.json server/ecosystem.config.js web)
git diff --quiet "$release_tag" -- "${runtime_paths[@]}" ||
  fail "Runtime files differ from $release_tag; create a new release before deploying"

verify_online() {
  local online_version online_build pm2_version pm2_status health_status
  local local_main_hash remote_main_hash wasm_content_type pm2_interpreter

  online_version="$(curl -fsS --max-time 15 "$production_url/version.json" | jq -r '.version')"
  online_build="$(curl -fsS --max-time 15 "$production_url/version.json" | jq -r '.build_number')"
  [[ "$online_version" == "$app_version" ]] || fail "Online Web version is $online_version, expected $app_version"
  [[ "$online_build" == "$build_number" ]] || fail "Online Web build is $online_build, expected $build_number"

  pm2_version="$(pm2 jlist | jq -r '.[] | select(.name == "focus-timer-sync") | .pm2_env.version')"
  pm2_status="$(pm2 jlist | jq -r '.[] | select(.name == "focus-timer-sync") | .pm2_env.status')"
  [[ "$pm2_version" == "$app_version" ]] || fail "PM2 version is $pm2_version, expected $app_version"
  [[ "$pm2_status" == "online" ]] || fail "PM2 status is $pm2_status"
  pm2_interpreter="$(pm2 jlist | jq -r '.[] | select(.name == "focus-timer-sync") | .pm2_env.exec_interpreter')"
  [[ "$pm2_interpreter" == "$server_node" ]] ||
    fail "PM2 uses $pm2_interpreter, expected $server_node"

  health_json="$(curl -fsS --max-time 15 "$production_url/api/health")"
  health_status="$(jq -r '.status' <<<"$health_json")"
  [[ "$health_status" == "ok" ]] || fail "Production API health check failed"
  mcp_flag="$(jq -r '.mcp' <<<"$health_json")"
  [[ "$mcp_flag" == "true" ]] || fail "Production health is missing mcp capability"

  mcp_probe="$(mktemp)"
  mcp_code="$(curl -sS -o "$mcp_probe" -w '%{http_code}' --max-time 15 \
    -X POST "$production_url/mcp" \
    -H 'Content-Type: application/json' \
    -H 'Accept: application/json' \
    -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}')"
  [[ "$mcp_code" == "401" ]] || fail "POST /mcp should be 401 without a token, got $mcp_code"
  jq -e '.error' "$mcp_probe" >/dev/null || fail "POST /mcp did not return JSON-RPC; Nginx may still serve index.html"
  rm -f "$mcp_probe"

  [[ -s build/web/main.dart.js ]] || fail "Local Web build is missing"
  local_main_hash="$(sha256sum build/web/main.dart.js | awk '{print $1}')"
  remote_main_hash="$(curl -fsS --max-time 60 "$production_url/main.dart.js" | sha256sum | awk '{print $1}')"
  [[ "$remote_main_hash" == "$local_main_hash" ]] || fail "Online main.dart.js does not match the local build"

  wasm_content_type="$(curl -fsSI --max-time 15 "$production_url/sqlite3.wasm" |
    awk -F ': *' 'tolower($1) == "content-type" {print tolower($2)}' | tr -d '\r')"
  [[ "$wasm_content_type" == application/wasm* ]] || fail "Unexpected Wasm content type: $wasm_content_type"

  echo "Production verified: Web $app_version+$build_number, PM2 $pm2_version, API healthy."
}

mirror_release_assets() {
  local downloads_dir="$site_root/downloads"
  local staging_dir asset_name expected_hash actual_hash

  install -d -o www -g www -m 755 "$downloads_dir"
  staging_dir="$(mktemp -d)"

  echo "Mirroring release assets for $release_tag from $gh_repo..."
  if ! gh release download "$release_tag" --repo "$gh_repo" --dir "$staging_dir" --clobber \
    --pattern "latest.json"; then
    rm -rf "$staging_dir"
    fail "Failed to download latest.json for mirroring from $release_tag"
  fi

  if [[ ! -s "$staging_dir/latest.json" ]]; then
    rm -rf "$staging_dir"
    fail "Downloaded latest.json is missing or empty"
  fi

  mapfile -t asset_names < <(jq -r '
    [.assets.macos.name?, .assets.windows.name?, .assets.android.name?]
    | map(select(. != null and . != "")) | unique[]
  ' "$staging_dir/latest.json")

  # macOS DMG 单独放在 dmgUrl 中，若存在一并镜像供首次安装使用
  dmg_name="$(jq -r '.assets.macos.dmgUrl? // empty | split("/") | last' "$staging_dir/latest.json")"
  if [[ -n "$dmg_name" ]]; then
    asset_names+=("$dmg_name")
  fi

  for asset_name in "${asset_names[@]}"; do
    [[ -n "$asset_name" ]] || continue
    if ! gh release download "$release_tag" --repo "$gh_repo" --dir "$staging_dir" --clobber \
      --pattern "$asset_name"; then
      rm -rf "$staging_dir"
      fail "Failed to download $asset_name for mirroring from $release_tag"
    fi
    expected_hash="$(jq -r --arg name "$asset_name" '
      (.assets.macos, .assets.windows, .assets.android)
      | select(. != null and .name == $name)
      | .sha256 // empty
    ' "$staging_dir/latest.json" | head -n 1)"
    if [[ -n "$expected_hash" ]]; then
      actual_hash="$(sha256sum "$staging_dir/$asset_name" | awk '{print $1}')"
      if [[ "$actual_hash" != "$expected_hash" ]]; then
        rm -rf "$staging_dir"
        fail "SHA256 mismatch for mirrored $asset_name"
      fi
    fi
    install -o www -g www -m 644 "$staging_dir/$asset_name" "$downloads_dir/$asset_name"
  done

  # appcast.xml 依赖 SPARKLE_ED_PRIVATE_KEY，未配置时跳过不阻塞部署
  if gh release download "$release_tag" --repo "$gh_repo" --dir "$staging_dir" --clobber \
    --pattern "appcast.xml" >/dev/null 2>&1 && [[ -s "$staging_dir/appcast.xml" ]]; then
    sed "s#https://github.com/$gh_repo/releases/download/$release_tag/#$production_url/downloads/#g" \
      "$staging_dir/appcast.xml" > "$staging_dir/appcast.mirror.xml"
    install -o www -g www -m 644 "$staging_dir/appcast.mirror.xml" "$downloads_dir/appcast.xml"
  fi

  install -o www -g www -m 644 "$staging_dir/latest.json" "$downloads_dir/latest.json"
  rm -rf "$staging_dir"

  # 仅保留最新 2 个版本的安装包，避免长期堆积占满 VPS 磁盘
  for glob_pattern in \
    'FocusMyTime-macOS-x64-v*.zip' \
    'FocusMyTime-macOS-x64-v*.dmg' \
    'FocusMyTime-Windows-Setup-v*.exe' \
    'FocusMyTime-Android-v*.apk'; do
    mapfile -t matched_files < <(ls -1t "$downloads_dir"/$glob_pattern 2>/dev/null || true)
    if (( ${#matched_files[@]} > 2 )); then
      for old_file in "${matched_files[@]:2}"; do
        rm -f "$old_file"
      done
    fi
  done

  echo "Release mirror updated at $downloads_dir"
}

if $verify_only; then
  verify_online
  exit 0
fi

[[ -z "$(git status --porcelain)" ]] || fail "Working tree must be clean before deployment"
git fetch origin master --quiet
[[ "$(git rev-parse HEAD)" == "$(git rev-parse origin/master)" ]] ||
  fail "HEAD is not the pushed origin/master commit"

export PATH="$server_node_dir:$(dirname "$flutter_bin"):$PATH"
flutter pub get
"$server_npm" --prefix server ci
if ! $skip_tests; then
  flutter analyze
  flutter test
  "$server_npm" --prefix server test
else
  "$server_npm" --prefix server run build
fi

rm -rf build/web
tool/setup_web_fonts.sh
flutter build web --release \
  --no-web-resources-cdn \
  --dart-define="SYNC_SERVER_URL=$production_url"

for required_file in \
  index.html flutter_bootstrap.js main.dart.js sqlite3.wasm sqflite_sw.js \
  flutter_service_worker.js version.json; do
  [[ -s "build/web/$required_file" ]] || fail "Web build is missing $required_file"
done

[[ "$(jq -r '.version' build/web/version.json)" == "$app_version" ]] || fail "Built Web version is incorrect"
[[ "$(jq -r '.build_number' build/web/version.json)" == "$build_number" ]] || fail "Built Web build number is incorrect"
grep -Fq "$production_url" build/web/main.dart.js || fail "Production sync URL is missing from Web build"
nginx -t

timestamp="$(date +%Y%m%d%H%M%S)"
backup_dir="$server_root/backups/pre-$release_tag-$timestamp"
release_dir="$site_root/releases/$timestamp"
next_link="$site_root/.current-$timestamp"

mkdir -p "$backup_dir"
cp -a \
  "$server_root/package.json" \
  "$server_root/package-lock.json" \
  "$server_root/tsconfig.json" \
  "$server_root/ecosystem.config.js" \
  "$server_root/src" \
  "$server_root/dist" \
  "$backup_dir/"

server_db="$server_root/data/sync-server.db"
if [[ -f "$server_db" ]]; then
  # 生产 better-sqlite3 是随 pm2 的 node 大版本编译的原生模块；非交互 PATH 里
  # 的 node 可能是旧大版本（ABI 不符，DLOPEN 失败），按实测加载结果选择 node
  backup_node=""
  for candidate in \
    "$server_node" \
    /root/.nvm/versions/node/*/bin/node \
    "$(command -v node)"; do
    [[ -x "$candidate" ]] || continue
    if BETTER_SQLITE3="$server_root/node_modules/better-sqlite3" "$candidate" \
      -e 'const D = require(process.env.BETTER_SQLITE3); new D(":memory:").close()' >/dev/null 2>&1; then
      backup_node="$candidate"
      break
    fi
  done
  [[ -n "$backup_node" ]] || fail "No Node.js runtime can load $server_root/node_modules/better-sqlite3"

  SERVER_ROOT="$server_root" SOURCE_DB="$server_db" BACKUP_DB="$backup_dir/sync-server.db" \
    "$backup_node" <<'NODE'
const path = require('path')
const Database = require(path.join(process.env.SERVER_ROOT, 'node_modules/better-sqlite3'))
const database = new Database(process.env.SOURCE_DB, { readonly: true, fileMustExist: true })

database.backup(process.env.BACKUP_DB)
  .then(() => database.close())
  .catch((error) => {
    database.close()
    console.error(error)
    process.exit(1)
  })
NODE
  [[ -s "$backup_dir/sync-server.db" ]] || fail "SQLite backup was not created"
fi

cp -a server/src/. "$server_root/src/"
install -m 644 server/package.json "$server_root/package.json"
install -m 644 server/package-lock.json "$server_root/package-lock.json"
install -m 644 server/tsconfig.json "$server_root/tsconfig.json"
install -m 644 server/ecosystem.config.js "$server_root/ecosystem.config.js"
"$server_npm" --prefix "$server_root" ci
"$server_npm" --prefix "$server_root" run build
pm2 restart "$server_root/ecosystem.config.js" --only focus-timer-sync --update-env
pm2 save

for attempt in 1 2 3 4 5; do
  if curl -fsS --max-time 5 "http://127.0.0.1:6677/api/health" >/dev/null; then
    break
  fi
  ((attempt < 5)) || fail "Local API did not recover; restore $backup_dir"
  sleep 1
done

install -d -o www -g www -m 755 "$release_dir"
cp -a build/web/. "$release_dir/"
chown -R www:www "$release_dir"
cmp -s build/web/index.html "$release_dir/index.html" || fail "Deployed index.html differs from build"
cmp -s build/web/main.dart.js "$release_dir/main.dart.js" || fail "Deployed main.dart.js differs from build"
ln -s "releases/$timestamp" "$next_link"
mv -Tf "$next_link" "$site_root/current"

if ! $skip_mirror; then
  mirror_release_assets
fi

verify_online
echo "Deployment complete. Web: $release_dir"
echo "Server backup: $backup_dir"
