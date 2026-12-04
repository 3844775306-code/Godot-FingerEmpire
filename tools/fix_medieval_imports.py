"""把 models/medieval 下 GLB 的 Godot 导入设置改成"快导入"模式，并清掉解包贴图。

改动（只影响模型导入，不改游戏逻辑）：
  - gltf/embedded_image_handling: 1(解包贴图) -> 2(内嵌 Basis 压缩贴图)
    不再给每栋楼解包 8 张 jpg、也不再单独导入这些贴图，导入文件数从 ~2600 降到 ~160
  - meshes/light_baking: 1 -> 0（不生成 lightmap UV2，RTS 用不到）
  - meshes/generate_lods: true -> false（不生成 LOD）
  - meshes/create_shadow_meshes: true -> false（不额外生成投影网格）
  - meshes/ensure_tangents: true -> false（没有法线贴图，不需要切线）
  - 删除 models/medieval 下已解包的 *.jpg / *.jpg.import（Godot 会随内嵌贴图重新生成到场景里）

用法：python tools/fix_medieval_imports.py
   之后重新打开 Godot（或 Project -> Tools -> 重新导入）即可。
   以后新增 GLB 时再跑一次；或者在编辑器里
   Project Settings -> Import Defaults -> gltf 里把这几个选项设成同样值。
"""

import glob
import os

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MODEL_DIR = os.path.join(ROOT, "models", "medieval")

PATCHES = [
    ("gltf/embedded_image_handling=1", "gltf/embedded_image_handling=2"),
    ("meshes/light_baking=1", "meshes/light_baking=0"),
    ("meshes/generate_lods=true", "meshes/generate_lods=false"),
    ("meshes/create_shadow_meshes=true", "meshes/create_shadow_meshes=false"),
    ("meshes/ensure_tangents=true", "meshes/ensure_tangents=false"),
]


def patch_imports():
    changed = 0
    for path in glob.glob(os.path.join(MODEL_DIR, "*.glb.import")):
        with open(path, encoding="utf-8") as f:
            text = f.read()
        original = text
        for old, new in PATCHES:
            if old in text:
                text = text.replace(old, new)
        if text != original:
            with open(path, "w", encoding="utf-8", newline="\n") as f:
                f.write(text)
            changed += 1
    print("[fast-import] patched %d .glb.import files" % changed)


def clean_extracted_textures():
    removed = 0
    # 只删 GLB 解包出来的贴图（jpg）；预览图 preview-*.png 不能动
    for pattern in ("*.jpg", "*.jpg.import"):
        for path in glob.glob(os.path.join(MODEL_DIR, pattern)):
            os.remove(path)
            removed += 1
    print("[fast-import] removed %d extracted texture files" % removed)


if __name__ == "__main__":
    patch_imports()
    clean_extracted_textures()
    print("[fast-import] 完成：重新打开 Godot，模型只需导入 156 个场景，不再逐个导入上千张解包贴图。")
