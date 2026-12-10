#!/bin/sh
set -eu

# Override for another macOS DevEco installation without changing the project.
DEVECO_STUDIO_DIR="${DEVECO_STUDIO_DIR:-/Applications/DevEco-Studio.app/Contents}"
export NODE_HOME="$DEVECO_STUDIO_DIR/tools/node"
export JAVA_HOME="$DEVECO_STUDIO_DIR/jbr/Contents/Home"
export DEVECO_SDK_HOME="${DEVECO_SDK_HOME:-$DEVECO_STUDIO_DIR/sdk}"
export PATH="$NODE_HOME/bin:$PATH"
# BUILD_MODE=release with TASK=assembleApp builds the signed .app package for AppGallery.
BUILD_MODE="${BUILD_MODE:-debug}"
TASK="${TASK:-assembleHap}"
cd "$(dirname "$0")"
if [ "$TASK" = assembleApp ] && [ "$BUILD_MODE" = release ]; then
  # Release optimization does not select a release signing profile in Hvigor.
  # Inspect the actual selected profile before producing a store candidate.
  "$NODE_HOME/bin/node" - "$DEVECO_STUDIO_DIR" <<'JS'
const fs = require('fs');
const path = require('path');
const {execFileSync} = require('child_process');
const JSON5 = require(path.join(process.argv[2], 'tools/hvigor/hvigor-ohos-plugin/node_modules/json5'));
try {
  const app = JSON5.parse(fs.readFileSync('build-profile.json5', 'utf8')).app;
  const product = app.products.find(p => p.name === 'default');
  const config = app.signingConfigs.find(s => s.name === product.signingConfig);
  const profile = JSON.parse(execFileSync('openssl', ['cms', '-verify', '-inform', 'DER',
    '-noverify', '-in', config.material.profile], {stdio: ['ignore', 'pipe', 'pipe']}).toString());
  const bundle = JSON5.parse(fs.readFileSync('AppScope/app.json5', 'utf8')).app.bundleName;
  if (profile.type !== 'release' || profile['bundle-info']['bundle-name'] !== bundle) {
    throw new Error('The default product must select a release Profile for this bundle.');
  }
  console.log('Store signing preflight: release Profile matches bundle.');
} catch (error) {
  console.error('Store signing preflight failed. Check the default product signingConfig and Profile.');
  process.exit(1);
}
JS
fi
python3 prepare_agent.py
# DevEco's native build cannot take CMake arguments; the mobile dependencies
# default to out/mobile/deps in the repository root.
export LONGMARCH_MOBILE_DEPS="${LONGMARCH_MOBILE_DEPS:-$(cd .. && pwd)/out/mobile/deps}"
if [ ! -f entry/src/main/resources/rawfile/Resources/manifest.json ]; then
  echo "Stage the game resources first (prepare_resources.py); see README.md." >&2
  exit 1
fi
"$DEVECO_STUDIO_DIR/tools/ohpm/bin/ohpm" install --all
if [ "$TASK" = assembleApp ]; then
  exec "$DEVECO_STUDIO_DIR/tools/hvigor/bin/hvigorw" --mode project \
    -p product=default -p buildMode="$BUILD_MODE" assembleApp --no-daemon "$@"
fi
exec "$DEVECO_STUDIO_DIR/tools/hvigor/bin/hvigorw" --mode module \
  -p product=default -p module=entry@default -p buildMode="$BUILD_MODE" \
  "$TASK" --no-daemon "$@"
