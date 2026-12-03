#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
tests/offset_audit.py —— 偏移对账自动检查

用途：源码里到处是硬编码偏移（JFWorld.m / JFESP.m / JFCore.m 各有一套枚举），
      改一个漏另一个，症状是"某个功能悄悄坏了"。这个脚本把**IDA 反射实证过**的值
      写成唯一真值表，然后从源码里把同名常量抠出来比对，不一致直接退出码 1。

真值来源：偏移对账表_v2194.md（每条都带反射记录地址）。
运行：python3 tests/offset_audit.py
"""
import re
import sys
import os

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# ── 唯一真值表：名字 → (期望值, 说明) ────────────────────────────────
EXPECT = {
    # 世界 / 相机链
    "kUWorld_GameState":     (0x1C0,  "UWorld::GameState"),
    "kUWorld_GameInstance":  (0x220,  "UWorld::OwningGameInstance"),
    "kGI_LocalPlayers":      (0x38,   "UGameInstance::LocalPlayers"),
    "kLP_PlayerController":  (0x30,   "ULocalPlayer::PlayerController（直装实证）"),
    "kPC_CameraHost":        (0x360,  "APlayerController::PlayerCameraManager"),
    "kPC_Pawn":              (0x2F8,  "APlayerController::Pawn"),
    "kCamHost_POV":          (0x21F0, "LastFrameCameraCachePrivate + POV(0x10)"),
    "kPOV_Location":         (0x00,   "FMinimalViewInfo::Location"),
    "kPOV_Rotation":         (0x18,   "FMinimalViewInfo::Rotation（本作 +0x0C 偏移）"),
    "kPOV_FOV":              (0x24,   "FMinimalViewInfo::FOV"),
    # 玩家数组 / PlayerState
    "kGS_ArrayData":         (0x2E0,  "AGameStateBase::PlayerArray.Data"),
    "kGS_PlayerArrayData":   (0x2E0,  "同上（JFCore 里的名字）"),
    "kGS_PlayerArrayNum":    (0x2E8,  "PlayerArray.Num"),
    "kGS_ArrayNum":          (0x2E8,  "同上（JFESP 里的名字）"),
    "kPS_PossessedChar":     (0x4E8,  "APlayerState::PossessedCharacter"),
    "kPS_Pawn":              (0x4E8,  "同上（JFESP 里的名字）"),
    "kPS_CampID":            (0x4C0,  "APlayerState::CampID"),
    "kPS_Team":              (0x4C0,  "同上（JFESP 里的名字）"),
    "kPS_AgentID":           (0x4CC,  "APlayerState::AgentID"),
    "kPS_Agent":             (0x4CC,  "同上（JFESP 里的名字）"),
    "kPS_Name":              (0x3A0,  "APlayerState::PlayerNamePrivate(FString)"),
    "kPawn_PawnAlt":         (0x328,  "APlayerState::PawnPrivate / ACharacter::Mesh"),
    # 位置
    "kPawn_RootComponent":   (0x198,  "AActor::RootComponent"),
    "kPawn_RootComp":        (0x198,  "同上（JFESP 里的名字）"),
    "kPawn_Root":            (0x198,  "同上（JFWorld 里的名字）"),
    "kComp_WorldLocation":   (0x134,  "USceneComponent::RelativeLocation"),
    "kComp_Location":        (0x134,  "同上（JFESP 里的名字）"),
    # ★ v228.38：改成 0x1F0 —— ComponentToWorld.Translation（世界坐标）
    #   证据：AActor::LineOfSightTo(0x1071A1AE0) 里 `v22 = (float*)a2[51] + 124` → RootComponent(+0x198)+0x1F0
    #   USceneComponent 表（记录 0x10963dd78）：RelativeLocation 0x134 / … / ComponentVelocity 0x158
    #   → ComponentToWorld 落 0x1E0，Translation = 0x1F0
    "kComp_WorldLoc":        (0x1F0,  "USceneComponent::ComponentToWorld.Translation"),
    "kComp_RelLoc":          (0x134,  "USceneComponent::RelativeLocation（兜底）"),
    # ★ v228.39：AGameStateBase::ReplicatedWorldTimeSeconds（float）
    #   反射记录 0x10953c938，type=0x0A FloatProperty，off=0x2F4  ← 可见性的时间源
    "kGS_WorldTime":         (0x2F4,  "AGameStateBase::ReplicatedWorldTimeSeconds"),
    # ★ v228.40：关卡遮挡链路（记录/反编译双重证据）
    # ★ v228.67：0x40（邻居 WorldOrigin@0x60 / bHasWorldOrigin@0x1 作证，两版一致）。
    #   以前写 0x98 是把 AddReferencedObjects 的 `add x0,x20,#0x98` 误当成 Actors。
    "JFW_LEVEL_ACTORS":      (0x40,   "ULevel::Actors（邻居 WorldOrigin@0x60 / bHasWorldOrigin@0x1）"),
    "JFW_LEVEL_STATICTRIS":  (0x1B8,  "ULevel::StaticNavigableGeometry（记录 0x1095aa1a0）"),
    "JFW_LEVEL_OWNINGWORLD": (0xB8,   "ULevel::OwningWorld（0x1061164F8 ldr x0,[x0,#0xB8]）"),
    "JFW_ACTOR_OUTER":       (0x20,   "AActor::Outer=ULevel（0x1061164E4 ldr x8,[x0,#0x20]）"),
    # ★ v228.41：ESGPawnHealthState 枚举 EDead（字符串表 0x107f452b0 连续排列实证）
    "kJF_PawnHealth_Dead":   (2,      "ESGPawnHealthState::EDead"),
    # ★ v228.43：UWorld+0x680 = float SceneTime（和 comp+0x358 LastRenderTime 同一基准）
    #   证据：sub_102DE2F88 `v17 = *(_DWORD*)(result + 1664)` → 写进 FScene+0x110(SceneTime)
    #        另有 `0x1025389B4 ldr s0,[x8,#0x680]`（ldr s0 = float）
    "kWorld_SceneTime":      (0x680,  "UWorld::TimeSeconds（float，可见性时间源）"),
    # ★ v228.47：APlayerState::TeamID（CampID 读不到时的队伍兜底）
    "kPS_TeamID":            (0x4B8,  "APlayerState::TeamID"),
    # 属性链（注意：这组名字在 JFWorld 里存的是**当前值**）
    "kPawn_ASC":             (0x6E8,  "Pawn::AbilitySystemComponent"),
    "kASC_AttrBasic":        (0x2110, "ASC → AttributeBasic（1.26=0x2110 / 1.25=0x20F8）"),
    "kAttr_Health":          (0x0E0,  "IDA：Health=SGBaseAttributeData，Val@0xD8+0x08（0xEC 只做交叉）"),
    "kAttr_MaxHp":           (0x184,  "MaxHealth 0x170 + 0x14"),
    "kAttr_Shield":          (0x1B4,  "Shield 0x1A0 + 0x14"),
    "kAttr_MaxSh":           (0x22C,  "MaxShield 0x218 + 0x14"),
    # ★ v227.1：玩家数据链新增（ASC 兜底 / 护甲 / 死亡 / 坐标）
    "kASC_AttrList":         (0x25F8, "IDA：SGASComponent::AttributeSetList（Num@+0x2600）"),
    "kPawn_StateComp":       (0x14E8, "Pawn→PawnStateComp（+0x9A = PawnHealthState）"),
    "kPawnState_Health":     (0x9A,   "PawnHealthState(enum, 1 字节)"),
    "kComp_C2W":             (0x170,  "USceneComponent::ComponentToWorld（ComponentVelocity@0x158 有反射记录，"
                                      "FTransform 16 对齐/0x30 → 0x170）"),
    "kComp_C2WT":            (0x180,  "  └ ComponentToWorld.Translation ＝世界坐标"),
    "kComp_C2W_Alt":         (0x1E0,  "ComponentToWorld 备用候选（不是真身，四元数自验证后才采用）"),
    # 武器
    "kPawn_Weapon":          (0x1540, "Pawn::CachedCurWeapon（1.26，0x1528 是 1.25）"),
    "kWeapon_ID":            (0x424,  "Weapon::WeaponID"),
    "kPawn_CachedWeapon":    (0x1528, "JFCore 开火状态用的旧槽（1.25 兼容）"),
    "kWeapon_WeaponID":      (0x424,  "同上（JFCore 里的名字）"),
    "kPawn_IsBot":           (0x16D0, "Pawn::AIBrainType"),
}

# JFESP.m / JFCore.m 里那组 kAttr_* 存的是**条目偏移**（不是当前值），单独一套口径。
#   · JFWorld.m 存当前值：0xEC/0x184/0x1B4/0x22C
#   · JFESP.m / JFCore.m 存条目：0xD8/0x170/0x1A0/0x218 + Cur(0x14)
EXPECT_ITEM_OFF = {
    "kAttr_Health":     0x0D8,
    "kAttr_MaxHealth":  0x170,
    "kAttr_Shield":     0x1A0,
    "kAttr_MaxShield":  0x218,
}
EXPECT_ITEM_OFF_ESP = dict(EXPECT_ITEM_OFF, kAttr_Cur=0x14)
EXPECT_ITEM_OFF_CORE = dict(EXPECT_ITEM_OFF, kAttr_CurValue=0x14)

FILES = ["JFWorld.m", "JFESP.m", "JFCore.m"]
RE_ENUM = re.compile(r"^\s*(\w+)\s*=\s*(0x[0-9A-Fa-f]+|\d+)\s*,?", re.M)

def parse(path):
    with open(path, encoding="utf-8", errors="ignore") as f:
        txt = f.read()
    out = {}
    for name, val in RE_ENUM.findall(txt):
        try:
            out.setdefault(name, int(val, 0))   # 第一次出现的算数（枚举本体）
        except ValueError:
            pass
    return out

def main():
    fail = 0
    checked = 0
    for fn in FILES:
        p = os.path.join(ROOT, fn)
        if not os.path.exists(p):
            print(f"❌ 找不到 {fn}")
            fail += 1
            continue
        consts = parse(p)
        is_esp = (fn == "JFESP.m")
        item_off = EXPECT_ITEM_OFF_ESP if is_esp else (EXPECT_ITEM_OFF_CORE if fn == "JFCore.m" else None)
        for name, (want, why) in EXPECT.items():
            if name not in consts:
                continue
            got = consts[name]
            # JFESP 的 kAttr_* 是条目偏移，用另一套期望
            if item_off and name in item_off:
                want2 = item_off[name]
                checked += 1
                if got != want2:
                    print(f"❌ {fn}:{name} = 0x{got:X}，期望 0x{want2:X}（{why} · 条目口径）")
                    fail += 1
                continue
            checked += 1
            if got != want:
                print(f"❌ {fn}:{name} = 0x{got:X}，期望 0x{want:X}（{why}）")
                fail += 1

    # 条目偏移：两个文件各自再强制验一遍（不依赖 EXPECT 里有没有）
    for fn, tbl in (("JFESP.m", EXPECT_ITEM_OFF_ESP), ("JFCore.m", EXPECT_ITEM_OFF_CORE)):
        p = os.path.join(ROOT, fn)
        if not os.path.exists(p):
            continue
        consts = parse(p)
        for name, want in tbl.items():
            if name not in consts:
                print(f"❌ {fn}: 缺常量 {name}（期望 0x{want:X}）")
                fail += 1
                continue
            checked += 1
            if consts[name] != want:
                print(f"❌ {fn}:{name} = 0x{consts[name]:X}，期望 0x{want:X}（属性条目偏移）")
                fail += 1

    if fail:
        print(f"\n=== 偏移对账：{fail} 处不一致（共检查 {checked} 条）===")
        return 1
    print(f"=== 偏移对账：全部一致（共检查 {checked} 条）===")
    return 0

if __name__ == "__main__":
    sys.exit(main())
