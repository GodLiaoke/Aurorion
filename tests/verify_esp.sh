#!/bin/bash
# ESP 日志回归检查（用法: bash tests/verify_esp.sh "jf_run_new.log"）
L="${1:-/Users/mobai/Downloads/jf_run.log}"
if [ ! -f "$L" ]; then echo "日志不存在: $L"; exit 2; fi
echo "① 认名分布（应基本只有 18/18）:"; grep -o "认名[0-9]*/18" "$L" | sort | uniq -c
echo "② 几何19槽出现次数（应为 0）:"; grep -c "模式几何19槽" "$L"
echo "③ 骨0但有框的帧（应为 0）:"; grep "\[宿主\]" "$L" | grep "骨 0(" | grep -vc "框 0/"
echo "④ 头(0,0) 次数（应为 0）:"; grep -c "头(0,0)" "$L"
echo "⑤ 跨度>480 次数（应为 0）:"; grep "\[骨骼\] 画" "$L" | awk -F'跨度 ' '{if (NF>1){split($2,a," "); if (a[1]+0>480) c++}} END{print c+0}'
echo "⑥ zFix 被钳到 ±88 次数（应为 0）:"; grep -c "zFix -88\|zFix 88" "$L"
echo "⑦ 页表读失败行（应为 0）:"; grep "页表读" "$L" | grep -vc "失败 0"
echo "⑧ SB 熔断次数（应为 0）:"; grep -c "熔断" "$L"
echo "⑨ 读不到骨骼行数（参考）:"; grep -c "读不到骨骼" "$L"
