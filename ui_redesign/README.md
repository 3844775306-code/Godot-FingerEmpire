# 指尖帝国 · UI 视觉升级提案「鎏金手抄本 / Gilded Codex」

本目录是**设计提案**，不是游戏代码改动。`index.html` 打开即可评审，四个界面可切换。
本目录已放 `.gdignore`，Godot 编辑器不会导入这里的图片。

## 文件

| 文件 | 说明 |
| --- | --- |
| `index.html` | 可运行的设计提案页。顶部 tab 切四屏，末尾有「设计说明 / 落地」两章 |
| `preview-1..4.png` | 1600×900 纯画面导出（王座厅 / 战场 HUD / 建造科技 / 战役战报） |
| `assets/` | 背景图与处理过的图标（透明底） |
| `build_assets.py` | 素材烘焙脚本：裁切战场底图、去饱和调色、RGBA 图标按需白底抠除 |

预览页支持 URL 参数：`?s=1..4` 直达某屏，`?shot=1` 隐藏顶栏与说明区（用于出图）。

## 判断：现状哪里对、哪里不够

`scripts/ui/UITheme.gd` 里已经押对了主题——墨底、金线、羊皮字、朱砂警示，语义色齐全。
问题不在配色，在**形制**：所有面板都是「深灰底 + 1px 细金边 + 6px 圆角」，看起来像开发者调试面板，而不是一张摆在桌上的手抄本。缺的是层次、材质和「被装裱」的仪式感。

## 视觉语法（这一版新增的四件事）

1. **双层线**：外圈 1px 金 + 内圈 1px 象牙退 6px。单线是边框，双线才是书页的装裱。
2. **四角 L 形金饰**：只画四个角，不画整圈花边——成本最低、气质提升最大。
3. **光的方向**：顶缘一条受光内高光，底部重投影（0 18px 44px）。光源统一从左上来，所有元件都遵守。
4. **纸纹**：SVG `feTurbulence` 噪点叠层，`opacity .055` + `mix-blend: overlay`。让纯色块不再像 CSS 色块。

色板（建议固化进 `UITheme.gd`）：

```
墨底 #120E0B   木褐 #241C16   羊皮 #D4C5A9
鎏金 #C9A84C   朱砂 #C0392B   翠   #2F9A5A
```

## 落地清单（确认方向后改 `scripts/ui/UITheme.gd`，约 4 处）

1. `panel_style(radius, border_w, alpha)`：追加 `shadow_size/shadow_offset/shadow_color`（重投影），并叠一层顶部 1px 高光（可用 `StyleBoxFlat` 的 `border_width_top` + 第二层 `StyleBoxFlat` 嵌套，或直接在 `PanelContainer` 上加一个 `TextureRect` 高光条）。**保持返回 `StyleBoxFlat`**——`card_style` 等调用点会对返回值就地改 `border_width_top / border_color`，换成 `StyleBoxTexture` 会全部崩。
2. `button_styles / primary / danger / muted`：四态浮雕化——常态上缘亮（`#E8CE86`）、下缘沉（`#8A6F2C`）；hover 整体上移 2px + 金色外发光（`shadow_color = GOLD @ .35`）；pressed 下沉 1px 且去掉发光；disabled 降到 45% 不透明。
3. `style_progress_bar()`：槽内压暗、填充加顶部高光；血量低于 30% 自动转朱砂（`health_bar_color` 已有钩子，改判阈值即可）。
4. `apply_label() / make_section_title()`：统一 1px 墨色描边 + `0.18em` 字距；标题用金渐变（`Gradient` + `FontVariation` 或 `RichTextLabel` 的 `theme_override`）。

**暂不改动**：`HUD.gd` 等 40 个脚本的布局与逻辑。视觉先由 `UITheme` 统一下去，跑一遍看哪里比例不对，再逐个调。

## 引擎侧已落地（2026-11-28）

上面那张清单的前三条已经进了游戏，第四条只落了描边：

1. `scripts/ui/UITheme.gd`
   - `panel_style()`：圆角 ≥ `RADIUS_MD` 的面板加大投影（`shadow_size 9 / offset (0,5)`，透明度随面板 alpha 缩放）；边框透明度从 0.50 提到 0.58。
   - `button_styles()`：常态下压 3px 黑影、hover 换成金色外发光（`gold @ .30 / size 12`）并把底色调到 `INK_SOFT`、按下时 `content_margin_top = 2`。
   - `primary_button_styles()` / `danger_button_styles()`：hover 分别给金色、朱红色辉光。
   - `muted_button_styles()` / `command_button_styles()`：轻投影 + 小范围金色发光。
   - `apply_label()` / `make_section_title()`：加 `font_outline_color` 与 `outline_size`（字阶 ≥ 20 用 2px，其余 1px）。
   - `style_progress_bar()`：槽底压暗到 0.92，填充加 2px 顶光。
   - 新增常量 `GOLD_LIGHT` / `GOLD_DEEP` / `INK_SOFT` / `SHADOW_CAST`。
   - 新增 `UITheme.gild(panel, radius, inset, corner_len)`。
   - **`panel_style()` 的返回类型没有改**，`card_style` 等就地改 `border_width_top / border_color` 的调用点全部安全。

2. `scripts/ui/GildedFrame.gd`（新增）：一个只画线、`mouse_filter = IGNORE`、不参与布局的 Control，画「内层象牙细线（圆角矩形描边）+ 四角 L 形金饰」。因为 `StyleBoxFlat` 只有一个 `border_color`、没有渐变，双层线只能靠这种叠加节点实现。

2b. 纸纹层：`assets/ui/paper_grain.png`（96×96 可平铺噪点，由 `ui_redesign/build_paper.py` 生成）+ `UITheme.paper(panel, alpha=0.055)`。`gild()` 会自动先铺纸纹再画线，所以上面四处接线点一并有了颗粒感。

3. 已接线的地方：
   - `HUD.gd`：顶左资源胶囊 `_stats_capsule`、左上单位统计底板 `unit_stats_panel` 的 `bg`。
   - `MainMenu.gd`：底部宫廷工具带 `belt`、底部操作提示 `bot_panel`。
   - 密集横条上的角饰长度压到 12–14px，避免金臂压到第一个按钮。

回滚：`ui_redesign/UITheme.gd.bak` 是改动前的原件；`GildedFrame.gd` 是新增文件，删掉并把三处 `UITheme.gild(...)` 注释掉即可。

## 已知限制

- 本机有 Godot 4.7.2 编辑器可执行文件（`D:\Downloads\06_游戏与Flash资源\Godot_v4.7.2-stable_win64.exe\`），可以 `--headless --check-only --script` 做解析验证，也起得来窗口做目视检查；但工程视口是 2400×1400，窗口会超出 1440×900 屏幕，整屏截图只能截到左上角一块。
- 没有改任何布局、没有改任何逻辑，只动了样式与装饰层。
