#!/bin/bash
# SPDX-FileCopyrightText: 2026 Espressif Systems (Shanghai) CO LTD
#
# SPDX-License-Identifier: Apache-2.0

# Package either the legacy XIP/CramFS image or a non-XIP FIT/JFFS2 image.

set -euo pipefail

IMAGES_DIR="$1"
STORAGE_TYPE="${2:-nor}"

[ "$STORAGE_TYPE" = "nor" ] || {
    echo "Error: ESP32-S31 only supports NOR image packaging" >&2
    exit 1
}

CONFIG_FILE="${BR2_CONFIG:-${CONFIG_DIR:+$CONFIG_DIR/.config}}"
[ -f "$CONFIG_FILE" ] || {
    echo "Error: Buildroot configuration not found: ${CONFIG_FILE:-<unset>}" >&2
    exit 1
}

config_string() {
    local symbol="$1" value reference name

    value="$(sed -n "s/^$symbol=\"\\(.*\\)\"\$/\\1/p" "$CONFIG_FILE")"
    while [[ $value =~ \$\((BR2_EXTERNAL_[A-Za-z0-9_]+_PATH)\) ]]; do
        name="${BASH_REMATCH[1]}"
        reference="\$($name)"
        [ -n "${!name:-}" ] || {
            echo "Error: $symbol refers to unknown external tree $reference" >&2
            return 1
        }
        value="${value%%"$reference"*}${!name}${value#*"$reference"}"
    done
    case "$value" in
        *'$'*)
            echo "Error: $symbol contains an unsupported reference: $value" >&2
            return 1
            ;;
    esac
    printf '%s' "$value"
}

KERNEL_TARGET="$(config_string BR2_LINUX_KERNEL_IMAGE_TARGET_NAME)"
DTB_NAMES="$(config_string BR2_LINUX_KERNEL_INTREE_DTS_NAME)"
DTBO_FILES="${ESP_LINUX_DTBOS:-}"
if [ -z "$DTBO_FILES" ]; then
    for overlay in $(config_string BR2_LINUX_KERNEL_INTREE_DTSO_NAMES); do
        DTBO_FILES+=" $(basename "$overlay").dtbo"
    done
fi
LAYOUT_KCONFIG="$(config_string BR2_ESP_LINUX_BSP_FLASH_LAYOUT)"

: "${HOST_DIR:=$IMAGES_DIR/../host}"
BSP_DIR="${ESP_BSP_DIR:-$HOST_DIR/share/esp-linux-bsp}"
BSP_TOOLS="$BSP_DIR/tools"
BASE_LAYOUT="$BSP_DIR/configs/esp32s31-layout.cfg"
if [ -n "${ESP_LAYOUT_CFG:-}" ] && [ -n "$LAYOUT_KCONFIG" ]; then
    echo "Error: flash layout set by both ESP_LAYOUT_CFG and BR2_ESP_LINUX_BSP_FLASH_LAYOUT" >&2
    exit 1
fi
if [ -n "${ESP_LAYOUT_CFG:-}" ]; then
    LAYOUT="$ESP_LAYOUT_CFG"
elif [ -n "$LAYOUT_KCONFIG" ]; then
    LAYOUT="$LAYOUT_KCONFIG"
    echo "ESP32-S31 flash layout: $LAYOUT"
else
    LAYOUT="$BASE_LAYOUT"
fi
export HOST_DIR
export PATH="$HOST_DIR/bin:$PATH"
export ESP_LAYOUT_BASE="$BASE_LAYOUT"

[ -d "$BSP_TOOLS" ] || {
    echo "Error: esp-linux-bsp tools not found: $BSP_TOOLS" >&2
    exit 1
}
[ -f "$LAYOUT" ] || {
    echo "Error: ESP32-S31 layout not found: $LAYOUT" >&2
    exit 1
}

DTB_NAME="$(basename "${DTB_NAMES%% *}").dtb"
DTB="$IMAGES_DIR/$DTB_NAME"

has_rootfs_node() {
    local node
    for node in $("$HOST_DIR/bin/fdtget" -l "$1" /soc 2>/dev/null | grep '^flash@'); do
        [ "$("$HOST_DIR/bin/fdtget" "$1" "/soc/$node" linux,mtd-name 2>/dev/null)" = rootfs ] &&
            return 0
    done
    return 1
}

if [ -n "$DTBO_FILES" ]; then
    overlays=()
    for overlay in $DTBO_FILES; do
        overlay="$IMAGES_DIR/$(basename "$overlay")"
        [ -f "$overlay" ] || {
            echo "Error: kernel DT overlay not found: $overlay" >&2
            exit 1
        }
        overlays+=("$overlay")
    done
    "$HOST_DIR/bin/fdtoverlay" -i "$DTB" -o "$DTB.merged" "${overlays[@]}"
    has_rootfs_node "$DTB.merged" || {
        echo "Error: merged ESP32-S31 DTB does not define the rootfs MTD device" >&2
        exit 1
    }
    mv "$DTB.merged" "$DTB"
fi

SPL="$IMAGES_DIR/spl_app.bin"
"$BSP_TOOLS/gen_spl_img.sh" \
    "$IMAGES_DIR/u-boot-spl-dtb.bin" "$SPL" "$LAYOUT"

case "$KERNEL_TARGET" in
    xipImage)
        KERNEL="$IMAGES_DIR/xipImage"
        ROOTFS="$IMAGES_DIR/rootfs.cramfs"
        ;;
    Image)
        KERNEL="$IMAGES_DIR/fit_kernel.itb"
        ROOTFS="$IMAGES_DIR/rootfs.jffs2"
        "$BSP_TOOLS/gen_fit_kernel.sh" \
            -c "$LAYOUT" \
            -k "$IMAGES_DIR/Image" \
            -d "$DTB" \
            -O "$KERNEL"
        ;;
    *)
        echo "Error: unsupported ESP32-S31 kernel target: $KERNEL_TARGET" >&2
        exit 1
        ;;
esac

for input in "$SPL" "$IMAGES_DIR/u-boot.itb" "$DTB" "$KERNEL" "$ROOTFS"; do
    [ -f "$input" ] || {
        echo "Error: required image not found: $input" >&2
        exit 1
    }
done

"$BSP_TOOLS/gen_nor_image.sh" \
    -c "$LAYOUT" \
    -O "$IMAGES_DIR/s31_full_flash.bin" \
    -s "$SPL" \
    -b "$IMAGES_DIR/u-boot.itb" \
    -d "$DTB" \
    -k "$KERNEL" \
    -r "$ROOTFS"
