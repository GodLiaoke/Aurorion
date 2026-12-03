#!/usr/bin/env python3
"""新旧 CodeV 二进制对比：函数地址平移 + 结构偏移重定位。

用法：
    python3 tools/diff_versions.py <旧CodeV> <新CodeV>

做的事：
  1. 用"滑动窗口投票"给每个已知函数算平移量（比单条特征码抗变化）
  2. 用 prologue 一致率验证候选地址
  3. 用反射记录（字符串 + 指针 + magic 0x45）重取结构偏移

输出：函数对照表 + 结构偏移对照表
"""
import struct, sys, collections, os

BASE = 0x100000000

# 已知函数：名字 → (旧 VA, 大致大小)
FUNCS = {
    "AActor::LineOfSightTo":          (0x1071A1AE0, 0x574),
    "TickActorStates":                (0x102DE6BBC, 0x900),
    "ULevel::AddReferencedObjects":   (0x106618E90, 0x120),
    "AActor::GetWorld":               (0x1061164DC, 0x90),
    "UWorld::LineTraceTestByChannel": (0x1062BF930, 0x1C0),
    "UWorld::LineTraceCore":          (0x1062C0790, 0x420),
}

# 已知结构偏移：名字 → (旧 offset, 类型提示)
OFFSETS = {
    "UWorld.PersistentLevel":            0x30,
    "UWorld.GameState":                  0x1C0,
    "UWorld.OwningGameInstance":         0x220,
    "ULevel.Actors":                     0x98,
    "AGameStateBase.PlayerArray":        0x2E0,
    "AGameStateBase.ReplicatedWorldTime":0x2F4,
    "AActor.RootComponent":              0x198,
    "USceneComponent.ComponentToWorld":  0x1E0,
    "USceneComponent.Translation":       0x1F0,
    "ACharacter.Mesh":                   0x328,
    "USkeletalMeshComponent.LastRenderTime": 0x358,
    "USkeletalMeshComponent.SkeletalMesh":   0x550,
    "USkeletalMeshComponent.CachedCTS":      0x820,
    "APlayerController.PlayerCameraManager": 0x360,
    "SGAttributeBasic.Shield":           0x1A0,
    "SGAttributeBasic.MaxShield":        0x218,
    "APlayerState.TeamID":               0x4B8,
    "APlayerState.CampID":               0x4C0,
}


def shift_by_vote(old, new, va, size, win=16, step=8):
    """滑动窗口投票：把旧函数切成 16 字节窗口，在新二进制里全找，取偏移众数。"""
    votes = collections.Counter()
    for st in range(0, max(size - win, step), step):
        h = old[va - BASE + st: va - BASE + st + win]
        if len(h) < win:
            break
        i, n = 0, 0
        while n < 4:
            j = new.find(h, i)
            if j < 0:
                break
            votes[j - (va - BASE + st)] += 1
            i, n = j + 1, n + 1
    if not votes:
        return None, 0, 0
    best, cnt = votes.most_common(1)[0]
    return best, cnt, sum(votes.values())


def prologue_sim(old, new, va, nva, n=0x80):
    same = sum(1 for i in range(n) if old[va - BASE + i] == new[nva - BASE + i])
    return same, n


def recs_for(new, s):
    """找某个属性名对应的反射记录（magic 0x45）。"""
    out = []
    pat = b"\0" + s.encode() + b"\0"
    locs = []
    i = 0
    while True:
        j = new.find(pat, i)
        if j < 0 or len(locs) > 8:
            break
        locs.append(BASE + j + 1)
        i = j + 1
    for sv in locs:
        t = struct.pack("<Q", sv)
        k = 0
        while True:
            j = new.find(t, k)
            if j < 0:
                break
            try:
                ty, = struct.unpack_from("<I", new, j + 0x18)
                mg, = struct.unpack_from("<I", new, j + 0x1C)
                of, = struct.unpack_from("<I", new, j + 0x24)
            except Exception:
                k = j + 1
                continue
            if mg == 0x45:
                out.append((BASE + j, ty, of))
            k = j + 1
    return out




def find_last_render_time(new, tick_va, scan=0x400):
    """在 TickActorStates 里找 `ldr s0,[x?,#imm]` 紧跟 `ldr s1,[x?,#0x110]` 的那一对。
    第一个 imm = LastRenderTime，第二个 = FScene::SceneTime（0x110 固定）。"""
    o = tick_va - BASE
    for k in range(0, scan, 4):
        w1, = struct.unpack_from("<I", new, o + k)
        w2, = struct.unpack_from("<I", new, o + k + 4)
        if (w1 & 0xFFC00000) != 0xBD400000:
            continue
        if (w2 & 0xFFC00000) != 0xBD400000:
            continue
        i1 = ((w1 >> 10) & 0xFFF) * 4
        i2 = ((w2 >> 10) & 0xFFF) * 4
        if i2 == 0x110 and 0x100 <= i1 <= 0x600:
            return i1, tick_va + k
    return None, None


def find_actors_offset(new, addref_va, scan=0x120):
    """在 ULevel::AddReferencedObjects 里找 `add x?, x?, #imm`（rn 是 this）。"""
    o = addref_va - BASE
    for k in range(0, scan, 4):
        w, = struct.unpack_from("<I", new, o + k)
        if (w & 0xFFC00000) != 0x91000000:
            continue
        imm = (w >> 10) & 0xFFF
        if (w >> 22) & 1:
            imm <<= 12
        rn = (w >> 5) & 31
        if rn in (0, 20, 19) and 0x80 <= imm <= 0xC0:
            return imm, addref_va + k
    return None, None


def main():
    if len(sys.argv) != 3:
        print(__doc__)
        sys.exit(1)
    op, np_ = sys.argv[1], sys.argv[2]
    old = open(op, "rb").read()
    new = open(np_, "rb").read()
    print("旧: %s (%.0f MB)" % (op, len(old) / 1048576))
    print("新: %s (%.0f MB)" % (np_, len(new) / 1048576))

    print("\n════ 函数地址 ════")
    print("%-34s %-14s %-14s %-10s %s" % ("函数", "旧", "新", "平移", "prologue"))
    for k, (va, sz) in FUNCS.items():
        sh, cnt, tot = shift_by_vote(old, new, va, sz)
        if sh is None:
            print("%-34s %#012x %-14s %-10s —" % (k, va, "无匹配", "—"))
            continue
        nva = va + sh
        s, n = prologue_sim(old, new, va, nva)
        flag = "" if s * 100 >= n * 70 else "  ⚠ 低"
        print("%-34s %#012x %#012x %+#10x %d/%d%s" % (k, va, nva, sh, s, n, flag))

    print("\n════ 结构偏移（反射记录重取）════")
    names = {
        "UWorld.PersistentLevel": "PersistentLevel",
        "UWorld.OwningGameInstance": "OwningGameInstance",
        "ULevel.Actors": "Actors",
        "AGameStateBase.PlayerArray": "PlayerArray",
        "AGameStateBase.ReplicatedWorldTime": "ReplicatedWorldTimeSeconds",
        "AActor.RootComponent": "RootComponent",
        "ACharacter.Mesh": "Mesh",
        "USkeletalMeshComponent.SkeletalMesh": "SkeletalMesh",
        "USkeletalMeshComponent.CachedCTS": "CachedComponentSpaceTransforms",
        "APlayerController.PlayerCameraManager": "PlayerCameraManager",
        "SGAttributeBasic.Shield": "Shield",
        "SGAttributeBasic.MaxShield": "MaxShield",
        "APlayerState.TeamID": "TeamID",
        "APlayerState.CampID": "CampID",
    }
    # 每个字段的"合理范围 + 期望类型"，用来在同名字段里挑对的那条
    #   type: 0x0A=Float 0x10=Byte 0x12=Object 0x16=Array 0x19=Struct
    HINT = {
        "ULevel.Actors":                        ((0x94, 0x9C),   0x16),   # 同名字段极多，靠 AddReferencedObjects 的 add 指令定
        "USkeletalMeshComponent.SkeletalMesh":  ((0x500, 0x600), 0x12),
        "USkeletalMeshComponent.CachedCTS":     ((0x800, 0x860), 0x16),
        "ACharacter.Mesh":                      ((0x300, 0x350), 0x12),
        "AActor.RootComponent":                 ((0x180, 0x1C0), 0x12),
        "UWorld.PersistentLevel":               ((0x20, 0x40),   0x12),
        "UWorld.OwningGameInstance":            ((0x200, 0x240), 0x12),
        "AGameStateBase.PlayerArray":           ((0x2D0, 0x2F0), 0x16),
        "APlayerController.PlayerCameraManager":((0x340, 0x380), 0x12),
        "SGAttributeBasic.Shield":              ((0x190, 0x1B0), 0x19),
        "SGAttributeBasic.MaxShield":           ((0x208, 0x228), 0x19),
        "APlayerState.TeamID":                  ((0x4A0, 0x4D0), 0x04),
        "APlayerState.CampID":                  ((0x4A0, 0x4D0), 0x03),
    }
    for label, s in names.items():
        oldoff = OFFSETS.get(label)
        rs = recs_for(new, s)
        if not rs:
            print("%-42s 旧 %#06x  新 ?（无记录）" % (label, oldoff or 0))
            continue
        rng, want_ty = HINT.get(label, ((0, 0x2000), None))
        cand = [(a, ty, of) for a, ty, of in rs
                if rng[0] <= of <= rng[1] and (want_ty is None or ty == want_ty)]
        if not cand:
            # 退一步：只看范围
            cand = [(a, ty, of) for a, ty, of in rs if rng[0] <= of <= rng[1]]
        if not cand:
            allofs = sorted(set(of for _, ty, of in rs))
            print("%-42s 旧 %#06x  新 ?（候选 %s，都不在 %#x~%#x）"
                  % (label, oldoff or 0, [hex(x) for x in allofs], rng[0], rng[1]))
            continue
        # 优先等于旧值的
        best = None
        for _, ty, of in cand:
            if oldoff is not None and of == oldoff:
                best = of
                break
        if best is None:
            best = cand[0][2]
        mark = "" if (oldoff is None or best == oldoff) else "  ← 变了 %+#x" % (best - (oldoff or 0))
        print("%-42s 旧 %#06x  新 %#06x%s" % (label, oldoff or 0, best, mark))

    print("\n════ 非 UPROPERTY 偏移（靠指令反推）════")
    funcs_new = {}
    for k, (va, sz) in FUNCS.items():
        sh, _, _ = shift_by_vote(old, new, va, sz)
        funcs_new[k] = (va + sh) if sh is not None else None
    tv = funcs_new.get("TickActorStates")
    if tv:
        lrt, at = find_last_render_time(new, tv)
        if lrt:
            print("%-42s 旧 %#06x  新 %#06x  （TickActorStates+%#x）%s"
                  % ("USkeletalMeshComponent.LastRenderTime", OFFSETS["USkeletalMeshComponent.LastRenderTime"],
                     lrt, at - tv,
                     "" if lrt == OFFSETS["USkeletalMeshComponent.LastRenderTime"]
                     else "  ← 变了 %+#x" % (lrt - OFFSETS["USkeletalMeshComponent.LastRenderTime"])))
        else:
            print("%-42s 未找到 ldr 对" % "USkeletalMeshComponent.LastRenderTime")
    av = funcs_new.get("ULevel::AddReferencedObjects")
    if av:
        ao, at = find_actors_offset(new, av)
        if ao:
            print("%-42s 旧 %#06x  新 %#06x  （AddReferencedObjects+%#x）%s"
                  % ("ULevel.Actors", OFFSETS["ULevel.Actors"], ao, at - av,
                     "" if ao == OFFSETS["ULevel.Actors"] else "  ← 变了 %+#x" % (ao - OFFSETS["ULevel.Actors"])))
        else:
            print("%-42s 未找到 add 指令" % "ULevel.Actors")

    print("\n注：ComponentToWorld / BoneSpaceTransforms 仍不是 UPROPERTY，")
    print("    要靠 TickActorStates 里的 `ldr s0,[x?,#imm]` 反推（见交接文档附录 A）。")


if __name__ == "__main__":
    main()
