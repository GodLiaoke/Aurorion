#!/bin/bash
# 主机端自检：不需要手机、不需要游戏
#   1) 偏移对账（源码常量 vs IDA 反射实证值，任何改动不一致就报错）
#   2) 世界链/相机/骨骼/几何/名字/坐标映射 单元测试
set -e
cd "$(dirname "$0")"
echo "──── 偏移对账 ────"
python3 offset_audit.py
echo
echo "──── 单元测试 ────"
clang -std=gnu11 -O1 -I.. jf_world_test.c ../JFWorld.m -o /tmp/jfwt -lm
/tmp/jfwt
