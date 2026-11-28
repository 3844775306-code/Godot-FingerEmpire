# 中世纪建筑模型集（Blender 程序化生成 · 手绘风 · 已接入游戏）

全部模型都是**用脚本在 Blender 里建出来的**，材质是脚本画的：每个材质一张无缝手绘贴图 + 顶点色（AO / 假光照 / 每面笔触差异）。文件名、模型节点名、文档统一使用 **EntityDatabase 里的正式建筑中文名**。

**当前已接入游戏**：`RTSConfig.ENTITY_MODELS` 里 20~64 号建筑与 3 号农田全部指向本目录模型（见下方映射表）。

## 游戏映射表

| 实体 id | 游戏内名称 | 模型文件 | 备注 |
|--------|-----------|----------|------|
| 20 | 主城 | `主城.glb` | 主楼 + 四角塔 + 城垛 + 旗 |
| 21 | 兵营 | `兵营.glb` | 双层山墙大厅 + 双开木门 |
| 22 | 仓库 | `仓库.glb` | 石砌底层 + 木构上层 + 吊装梁 + 货物 |
| 23 | 船坞 | `船坞.glb` | 木撑棚 + 滑道 + 在建船体 + 吊车 |
| 24 | 攻城车间 | `攻城车间.glb` | 开敞车间 + 投石车半成品 + 砖炉 |
| 25 | 箭塔 | `箭塔.glb` | 八角塔身 + 木挑台 + 红瓦锥顶 |
| 26 | 炮塔 | `炮塔.glb` | 圆形石塔 + 炮眼炮管 + 顶部垛口 |
| 27 | 城墙 | `城墙直段.glb` / `城墙拐角.glb` | 见下方「城墙接入注意」 |
| 28 | 民居 | `民居.glb` | 半木结构 + 茅草顶 + 烟囱 |
| 29 | 重装武器厂 | `重装武器厂.glb` | 双砖炉 + 双铁砧 + 长枪架 |
| 41 | 瞭望塔 | `瞭望塔.glb` | 四柱木塔 + 平台护栏 + 茅草顶 + 梯子 |
| 42 | 书院 | `书院.glb` | 拱券柱廊 + 木构二层 + 角塔 |
| 52 | 集市 | `集市.glb` | 摊棚 + 红白条纹雨棚 + 货物 |
| 53 | 城堡 | `城堡.glb` | 中央主楼 + 四角塔 + 幕墙 + 城门 |
| 54 | 修道院 | `修道院.glb` | 中殿 + 钟塔 + 回廊 + 玫瑰窗 |
| 64 | 炮台 | `炮台.glb` | 矮胸墙平台 + 炮车 + 炮弹堆 |
| 3 | 野果丛 | `野果丛.glb` | 灌木丛 + 红浆果 + 倒木 + 果篮 |

> 另有 10 个**暂未映射**的备选模型：`风车磨坊`、`礼拜堂`、`城门楼`、`水井`、`铁匠铺`、`马厩`、`粮仓`、`酒馆`、`面包房`、`织布坊`。这些在 EntityDatabase 里没有对应 id，可留作后续新增建筑或地图装饰。

## 阵营主色与俯视辨识

建筑屋顶、旗帜使用 **team_* 材质**（贴图是中性瓦片/中性布料），客户端 `ClientRenderer._apply_model_tint()` 对这类材质**全额染成阵营色**，其余材质只轻微偏色（10%），所以：

- **俯视看屋顶颜色 = 阵营**：红/蓝/橙/紫/绿/粉/青/黄 8 种阵营色一眼可分；
- **看屋顶形状/附件 = 建筑类型**：兵营双天窗、仓库单天窗+吊装梁、马厩低矮长屋面+草料口、酒馆二层+天窗+招牌、攻城车间开敞+双通风帽、织布坊通风帽+晾布架、铁匠铺/重装武器厂烟囱、面包房砖穹顶、粮仓四坡顶、集市条纹雨棚、船坞/瞭望塔开敞框架、箭塔圆锥顶 vs 炮塔平顶垛口、主城/城堡多塔轮廓、修道院十字尖顶、书院拱廊+角塔；
- **城墙**每个直段/拐角顶部都有阵营色小旗，拉长战线也能认出归属；
- **野果丛**（原农田）放大到 2.5 倍（`RTSConfig.ENTITY_MODEL_SCALE[3]`）：7 丛带浆果的灌木、倒木、石块、采集果篮。

预览图为了直观，各组用了不同阵营色（第一批蓝、第二批红、第三批绿、第四批紫/橙）；另有 `preview-team-colors.png` 展示同一栋兵营在 6 种阵营色下的效果。

## 等级模型变体（Lv.1~Lv.5）

每个建筑按等级生成 5 套模型，升级时**直接换模型**，材料和形制逐级变化：

| 等级 | 建筑材料 | 结构变化 |
|------|----------|----------|
| Lv.1 | 木材 + 茅草顶 | 最朴素的木构 |
| Lv.2 | 灰泥木构 + 瓦顶 | 墙面加**木斜撑（X 形）** |
| Lv.3 | 石砌 + 石板顶 | **石基座 + 转角扶壁 + 正面门廊** |
| Lv.4 | 精石（白石材） | **四角塔楼**（阵营色锥顶） |
| Lv.5 | 大理石 + 金饰 | 塔楼加高 + **金色塔尖 + 金色饰带** |

- 文件名：`<建筑名>_Lv1.glb` ~ `<建筑名>_Lv5.glb`；`<建筑名>.glb` 是 Lv.3 默认版（菜单、预览用）；
- `RTSConfig.get_entity_model(id, level)` 按等级返回对应变体；
- 客户端 `ClientRenderer._reload_building_model_for_level()` 在升级刷新时换模型，服务端升级时 `_apply_entity_model()` 同步换；
- 等级标识（旗帜数量 = 等级、底座色环颜色）仍然保留，和模型变体叠加；
- 城墙、野果丛不走等级变体：城墙继续用 `WallTierVisual` 的木墙→粗石→精石程序化材质；
- 贴图源是 JPEG（`textures/*.jpg`），GLB 直接内嵌 JPEG 字节，5 套变体包体才可控；
- 预览：`preview-level-tiers.png`（主城 Lv.1~5）、`preview-level-tiers-barracks.png`（兵营 Lv.1~5）。

### 庭院

- **兵营**：前院围墙 + 院门，院内兵器架、长枪、训练木桩、草垛、水桶和一把靠在墙上的**耙子**，整体占地接近正方形；
- **民居**：木栅小院 + 菜圃 + 柴堆 + 水桶；
- **攻城车间**：前院工场，堆原木、备轮、木箱和水桶；
- **书院**：前院书园，石径、长凳、花坛、石灯；
- **修道院**：前院花园，回廊柱、喷泉、花圃；
- 庭院计入包围盒，等级结构件（扶壁/角塔）按"建筑 + 庭院"整体布置，庭院建筑的正面门廊会自动跳过。

### 城墙与炮台

城墙加宽（`WALL_THICK = 1.25`）后，墙顶炮台（`炮台`）横向收窄到原来的 0.55 倍，
在游戏里炮台平台宽度约等于墙顶宽度，不再像悬空的大平台；
炮台仍然是 `wall_only` 建筑，沿墙布置，缩放走 `get_uniform_model_scale` 的通用规则。

### 仓库风车

`仓库_Lv*.glb` 里风车叶片是单独子节点 `windmill-rotor`（原点在轮毂），
`WindmillAnimator` 每帧绕 Z 轴旋转它；旧模型 `rotate-x` 的 X 轴旋转仍兼容。

## 城墙接入注意（改了 3 个地方）

1. 城墙模型路径在代码里是**硬编码**的（`RTSConfig` 只负责初始模型），改模型必须同步：
   - `scripts/client/ClientRenderer.gd`（直墙/拐角切换）
   - `scripts/entities/Building.gd`（连接关系变化时换模型）
   - `scripts/scenes/RTSBattleManager.gd`（服务端生成）
   - `scripts/replay/ReplayPlayer.gd`（回放）
2. **朝向约定**：`城墙直段.glb` 长边沿 Godot Z 轴（`rotation.y=0` 时），拐角件两条臂沿 `+X` 与 `+Z`。`Building.gd` 里的拐角旋转表是按这个约定反推的（`-x-z →180°`、`+x-z →90°`、`+x+z →0°`、`-x+z →270°`），换模型时必须一起改。
3. 废墟由 `WallRuinVisual` 基于当前城墙模型动态压扁+碎石，不需要额外废墟模型。

## 预览图

- `preview-medieval-set.png` — 第一批（主城/箭塔/民居/城墙）
- `preview-medieval-new.png` — 第二批（兵营/风车磨坊/集市/礼拜堂/城门楼/水井）
- `preview-medieval-new2.png` — 第三批（铁匠铺/马厩/粮仓/酒馆/面包房/织布坊）
- `preview-medieval-new3.png` — 第四批 A（仓库/船坞/攻城车间/炮塔/重装武器厂/炮台）
- `preview-medieval-new4.png` — 第四批 B（瞭望塔/书院/城堡/修道院/野果丛）
- `preview-castle-keep.png` — 主城特写
- `preview-walls.png` — 两个城墙模块
- `preview-team-colors.png` — 阵营主色对比（同一栋兵营 × 6 色）
- `preview-level-tiers.png` / `preview-level-tiers-barracks.png` — 等级变体对比
- `medieval-set.blend` — 可编辑源文件（贴图已打包）
- `previews.blend` — 预览渲染场景

## 手绘风管线

1. **贴图** `textures/*.jpg`（23 张 256px 无缝图案，含阵营色屋瓦/布料、麦苗、红砖、泥土），`tools/blender/make_textures.py`：石墙/红砖/土垄/屋瓦/茅草/木纹/布/金属/金箔
2. **UV**：按面法线主平面投影，`世界坐标 / 1.7m` 直接当 UV（REPEAT 平铺）——大墙与垛口砖块物理尺寸一致
3. **顶点色 `Col`**：BVH 半球射线算 AO + 每面随机明暗/冷暖 + 画出定向光
4. 材质内贴图 × 顶点色相乘 → glTF `baseColorTexture × COLOR_0`

## 约定

- 原点在底面中心，Godot 里 y=0 落地；+Y 向上；单位米
- 尺寸由 `RTSConfig.get_uniform_model_scale()` 按 `body_radius` 自动归一化（城墙用 `get_wall_model_scale` 分别按占地/高度缩放）
- 顶点色若导入后没生效：材质面板勾 `Vertex Color → Use as Albedo`（贴图本身带手绘明暗，不勾也不难看）

## 重新生成

```powershell
python tools/blender/make_textures.py --out models/medieval/textures --tile 256
$blender = "C:\Users\18749\Documents\blender\blender-4.4.0-windows-x64\blender.exe"
& $blender -b --factory-startup -P tools/blender/medieval_set.py -- --out models/medieval --preview models/medieval
& $blender -b --factory-startup -P tools/blender/preview_render.py -- --glbdir models/medieval --out models/medieval
# 只重渲某一组：--group old / new / new2 / new3 / new4
```

纯色老版本：给第 2 步加 `--flat`（`flat-source/` 里是最初 5 个纯色模型）。
