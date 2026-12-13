# 平板 / 横屏适配

> [← 返回 README](../README.md) · [管道卫生](24-pipe-sweep.md) · [连接记录](22-connections.md)

---

## 1. 断点

| 宽度 | 布局 |
| :--- | :--- |
| < 600px（手机竖屏） | 底部导航栏 + 单列（原来的样子） |
| ≥ 600px（平板 / 手机横屏） | **底部导航栏变成左侧导航栏**（88px），内容右移；滚动区仍居中 |
| ≥ 900px | 内容区最宽从 800px 放宽到 1000px |
| ≥ 900px **且** 高度 ≥ 600px（真平板） | 配置页走**双列**（`column-count: 2`） |

横屏手机（宽 915 / 高 412）只吃前两条：导航栏变侧栏、内容加宽，但配置页**保持单列** ——
双列在那个高度上每列只剩 ~450px，输入框会被挤成一条缝。

## 2. 怎么实现的

只有一个 DOM，没有第二套导航：

- `paint()` 里把各页内容包进 `.page`，配置页额外带 `cfg-page` 类；
- `@media (min-width:600px)` 把 `.bottom-nav` 从 `position:fixed; left:0; right:0; bottom:0`
  改成 `top:0; bottom:0; right:auto; width:88px; flex-direction:column`，`.nav-tab` 由
  `flex:1 1 0` 改为固定 56px 高；
- `.app-root` 加 `padding-left: calc(var(--rail-width) + var(--left-inset))`，顶栏和滚动区
  跟着让位；
- 固定定位的 `.savebar` / `.snackbar-host` 不受父级 padding 影响，单独把 `left` 设为
  导航栏宽度、`bottom` 去掉底栏高度（否则保存栏会横在导航栏上）；
- 安全区仍然走 `--left/right-inset`（横屏刘海在左右两侧，竖屏在顶部）。

## 3. 防回归

`tools/smoke.sh` 增加一条静态检查：打包后的 `style-*.css` 里必须同时有
`min-width:600px` 和 `--rail-width`，否则判失败。

## 4. 验证

- `tools/smoke.sh`：82 项通过、0 失败；
- 构建产物里确认存在 `@media (min-width:600px)`、`.bottom-nav{...flex-direction:column...}`、
  `column-count:2`；
- 真机视觉验证需要人看：手机竖屏应与之前**完全一致**，平板/横屏应看到左侧导航栏。
