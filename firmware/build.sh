#!/usr/bin/env bash
# 编译 t3pro_hybrid（米家 + NAS 双上报）
set -euo pipefail

export IDF_PATH="${IDF_PATH:-$HOME/esp/esp-idf-5.4}"

# idf.py 需要 PATH 里有 cmake / ninja。IDF 的 cmake 是 on_request 工具，
# install.sh 不装，但之前装 IDF 6 时留下的 ~/.espressif/tools/cmake/*/CMake.app 能用。
if ! command -v cmake >/dev/null 2>&1; then
    for d in "$HOME"/.espressif/tools/cmake/*/CMake.app/Contents/bin; do
        [ -x "$d/cmake" ] && export PATH="$d:$PATH" && break
    done
fi
if ! command -v cmake >/dev/null 2>&1; then
    echo "找不到 cmake：brew install cmake 或 idf_tools.py install cmake" >&2
    exit 1
fi

# export.sh 用 `python3` 的主次版本决定虚拟环境名（idf5.4_pyX.Y_env）。
# 本机默认 python3 是 3.15，而 IDF 5.4 的工具链装在 3.12 环境里，
# 版本对不上就找不到 venv，所以临时把 python3 指向 3.12。
pyver=$(python3 -c 'import sys;print("%d.%d"%sys.version_info[:2])' 2>/dev/null || echo none)
if [ ! -d "$HOME/.espressif/python_env/idf5.4_py${pyver}_env" ] && [ -x /opt/homebrew/bin/python3.12 ]; then
    _shim=$(mktemp -d)
    ln -sf /opt/homebrew/bin/python3.12 "$_shim/python3"
    export PATH="$_shim:$PATH"
    trap 'rm -rf "$_shim"' EXIT
fi

# shellcheck disable=SC1090
. "$IDF_PATH/export.sh" >/dev/null

cd "$(dirname "$0")"
if [ ! -f main/app_config.h ]; then
    echo "缺少 main/app_config.h。先复制模板并填写自己的信息：" >&2
    echo "  cp main/app_config.example.h main/app_config.h" >&2
    echo "  \$EDITOR main/app_config.h" >&2
    exit 1
fi
# set-target 每次都会重写 sdkconfig、触发全量重编；只有第一次（没有 sdkconfig）才需要。
[ -f sdkconfig ] || idf.py set-target esp32
idf.py build

# 合并成从 0x0 开始的整片镜像，方便用 web.esphome.io / esptool 一次烧录
idf.py merge-bin -o t3pro_hybrid-factory.bin >/dev/null

echo
echo "OTA 用:    $(pwd)/build/t3pro_hybrid.bin"
echo "整片烧录用: $(pwd)/build/t3pro_hybrid-factory.bin"
