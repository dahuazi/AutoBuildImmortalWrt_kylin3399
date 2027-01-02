#!/bin/sh

BASE_DIR="extra-packages"
TEMP_DIR="$BASE_DIR/temp-unpack"
TARGET_DIR="packages"

# 记录被重新打包 / 被丢弃的 ipk 包名，供 build.sh 过滤 PACKAGES 使用
REPAIR_LOG="/tmp/repaired-packages.txt"
DROPPED_LOG="/tmp/dropped-packages.txt"
: > "$REPAIR_LOG"
: > "$DROPPED_LOG"

# 清理旧的目录
rm -rf "$TEMP_DIR" "$TARGET_DIR"
mkdir -p "$TEMP_DIR" "$TARGET_DIR"

# 解压 .run 文件
for run_file in "$BASE_DIR"/*.run; do
    [ -e "$run_file" ] || continue
    echo "🧩 解压 $run_file -> $TEMP_DIR"
    sh "$run_file" --target "$TEMP_DIR" --noexec
done

# 1. 收集 run 解压出的 .ipk 文件
find "$TEMP_DIR" -type f -name "*.ipk" -print | while IFS= read -r ipk; do
    cp -v "$ipk" "$TARGET_DIR"/
done

# 2. 收集 extra-packages/*/ 下的 .ipk 文件（只查一级子目录）
find "$BASE_DIR" -mindepth 2 -maxdepth 2 -type f -name "*.ipk" ! -path "$TEMP_DIR/*" -print | while IFS= read -r ipk; do
    echo "👉 Found: $ipk"
    cp -v "$ipk" "$TARGET_DIR"/
done

# ---------------------------------------------------------------------------
# 3. 规范化 ipk 包结构
#
# ImageBuilder 生成本地索引时执行：
#     tar -xzOf $pkg ./control.tar.gz | tar -xzOf - ./control
# 并依赖外层 tar 中的 ./debian-binary、./control.tar.gz、./data.tar.gz。
# 第三方（例如在 macOS 上打的包）可能出现：
#   - 成员名为 control.tar.gz 而非 ./control.tar.gz
#   - 夹带 AppleDouble 元数据文件 ._control.tar.gz / ._data.tar.gz / ._debian-binary
# 这类包会被 ipkg-make-index.sh 静默跳过，opkg 安装时报 Unknown package。
# 这里把不合规的包重新打包成标准 ipk（只重排外层 tar，不动 control/data 内容）。
# ---------------------------------------------------------------------------
normalize_ipk() {
    _ipk="$1"
    [ -f "$_ipk" ] || return 0

    _need_fix=0
    _list=$(tar -tzf "$_ipk" 2>/dev/null) || return 0
    if ! printf '%s\n' "$_list" | grep -qx './control\.tar\.gz' || \
       ! printf '%s\n' "$_list" | grep -qx './data\.tar\.gz' || \
       ! printf '%s\n' "$_list" | grep -qx './debian-binary' || \
       printf '%s\n' "$_list" | grep -qE '^(\./)?\._'; then
        _need_fix=1
    elif tar -xzOf "$_ipk" ./control.tar.gz 2>/dev/null | gzip -dc 2>/dev/null | grep -qaE 'LIBARCHIVE\.xattr|PaxHeaders'; then
        # 外层结构标准，但内层 control.tar.gz 带 macOS PAX 扩展头（opkg 报 Unknown typeflag: 0x78）
        _need_fix=1
    fi
    [ "$_need_fix" = "1" ] || return 0

    echo "🔧 检测到非标准 ipk，尝试重新打包: $(basename "$_ipk")"
    _work=$(mktemp -d) || return 0
    tar -xzf "$_ipk" -C "$_work" 2>/dev/null || true
    # 清掉外层 AppleDouble 文件（._debian-binary / ._control.tar.gz / ._data.tar.gz 等）
    find "$_work" -type f -name '._*' -delete 2>/dev/null || true

    _ok=0
    if [ -f "$_work/control.tar.gz" ] && [ -f "$_work/data.tar.gz" ]; then
        # 清洗 control.tar.gz / data.tar.gz：用 GNU tar 重新打包去掉 PAX 扩展头与 ._* 文件。
        # 若某一步失败则保留原内层 tar，仅重排外层。
        for _arc in control.tar.gz data.tar.gz; do
            _dir=$(mktemp -d) || continue
            tar -xzf "$_work/$_arc" -C "$_dir" 2>/dev/null || true
            if [ -n "$(ls -A "$_dir" 2>/dev/null)" ]; then
                find "$_dir" -type f -name '._*' -delete 2>/dev/null || true
                if ( cd "$_dir" && tar --format=gnu -czf "$_work/$_arc.new" . ) 2>/dev/null; then
                    mv -f "$_work/$_arc.new" "$_work/$_arc"
                fi
            fi
            rm -rf "$_dir"
        done

        [ -s "$_work/debian-binary" ] || printf '2.0\n' > "$_work/debian-binary"
        _pkgname=$(tar -xzOf "$_work/control.tar.gz" ./control 2>/dev/null | sed -n 's/^Package: *//p' | head -n1)
        if [ -n "$_pkgname" ] && ( cd "$_work" && tar -czf ipk.new ./debian-binary ./control.tar.gz ./data.tar.gz ) 2>/dev/null; then
            mv -f "$_work/ipk.new" "$_ipk"
            echo "   ✅ 已重新打包: $(basename "$_ipk") -> 包名 $_pkgname"
            echo "$_pkgname" >> "$REPAIR_LOG"
            _ok=1
        fi
    fi

    if [ "$_ok" != "1" ]; then
        _pkgname=$(basename "$_ipk" | cut -d_ -f1)
        echo "   ⚠️ 无法修复，移除该 ipk（并从构建列表中剔除 $_pkgname）: $(basename "$_ipk")"
        echo "$_pkgname" >> "$DROPPED_LOG"
        rm -f "$_ipk"
    fi
    rm -rf "$_work"
    return 0
}

for ipk in "$TARGET_DIR"/*.ipk; do
    [ -e "$ipk" ] || continue
    normalize_ipk "$ipk"
done

echo "✅ 所有 .ipk 文件已整理至 $TARGET_DIR/"

if [ -s "$DROPPED_LOG" ]; then
    echo "⚠️ 以下损坏的 ipk 已被移除，其包名将在构建时跳过:"
    sed 's/^/   - /' "$DROPPED_LOG"
fi
