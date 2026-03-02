#!/system/bin/sh
# Please don't hardcode /magisk/modname/... ; instead, please use $MODDIR/...
# This will make your scripts compatible even if Magisk change its mount point in the future

# 保留空实现：当前无需 post-fs-data 阶段动作
: >/dev/null 2>&1
