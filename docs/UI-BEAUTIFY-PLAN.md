# auto_hotspot/webui UI 美化方案

## 0 元信息

- 仓库：`auto_hotspot/webui`
- 技术栈：lit 3 + `@material/web` 2.5 + `@material-design-icons/svg` 0.14.15（filled，`?raw` 打成 symbol sprite）
- 待改文件：`src/tokens.css`、`src/ui.css`、`src/app.js`、`src/icons.js`
- 构建：`cd auto_hotspot/webui && npm run build:mod`
- 回归：`node smoke.mjs`
- 总量预估：CSS 约 60 行增改，`icons.js` +4 行，`app.js` 约 12 行

## 1 现状诊断

| # | 症状 | 证据 | 影响 |
|---|---|---|---|
| D1 | 卡内间距无层级 | `ui.css:68` `.card{gap:16px}` | 卡头到首个 kv 的间距 = kv 之间间距，目光无法分组 |
| D2 | 字号阶梯断层 | 现有 11/12/13/14/15/16/22/32 | 卡标题 16 与数值 15 只差 1px，层级塌陷；缺 18/20 中间档 |
| D3 | 数字非等宽 | `.kv .v`、`.hero-cell .v`、`.net-row .v` 无 `tabular-nums` | kv 右对齐，IP、百分比、计数右缘参差 |
| D4 | 双重边界 | `ui.css:68` 同时给 `surface-container` 背景 + 1px `outline-variant` 描边 | 已靠色阶分层，再描边显脏 |
| D5 | 分隔线噪点 | `.kv + .kv` 用 100% `outline-variant` | 深色主题下线条抢于文字，列表变栅格 |
| D6 | 内容区无符号 | hero 三格 `电量/热点/客户端`（`app.js:352-354`）纯文字，而底栏 5 项全带图标 | 形成"导航有符号、内容无符号"的割裂 |
| D7 | 状态表达两套语言 | `app.js:323` 用 `.badge` + inline style 改成 30px 圆形；卡头 badge 是 24px 胶囊 | 同页两种状态形体；inline style 覆盖组件类 |
| D8 | inline style 污染 | `app.js:323`、`app.js:328`（`padding:0;display:block`）、`app.js:343`（`flex:1;min-width:0`） | 排版逻辑散落在模板里，改样式必须改 JS |
| D9 | 动效曲线无 token | `ui.css` 内 3 处手写 `cubic-bezier(.2,0,0,1)` | 新增动效需复制魔法值 |
| D10 | 触摸目标偏小 | `.hero-cell{padding:10px 12px}` + 11px/15px 文本 ≈ 44px 高 | 低于 48dp 建议值 |

## 2 硬约束（不得破坏）

1. `--top-inset/--bottom-inset/--left-inset/--right-inset` 全部保留，任何 padding 改动必须保留 `+ var(--*-inset)` 部分。
2. `.savebar` 的 `visibility + pointer-events` 收起逻辑不动（`ui.css:186-200` 注释说明了原因）。
3. `.has-savebar .page-scroller` 的底部追加 padding 保留。
4. `.page-scroller{max-width:800px}` 保留。
5. 不引入 webfont、不引入图片、不加 `@import`；构建产物须保持单文件可用。
6. 所有文案走 `t()`，不得新增硬编码中文。
7. 不用 `box-shadow` 表达层级，M3 用 surface 色阶。
8. 只允许改 token 值，不改 `--md-sys-color-*` 的变量名。
9. 保留 `@media (prefers-reduced-motion: reduce)` 块。

## 3 P0 排版节奏（纯 CSS，不改结构）

### 3.1 tokens.css 追加

```css
:root{
  --space-1:4px; --space-2:8px; --space-3:12px;
  --space-4:16px; --space-5:20px; --space-6:24px;

  --fs-display:32px;  --lh-display:40px;
  --fs-headline:22px; --lh-headline:28px;
  --fs-title-lg:18px; --lh-title-lg:24px;
  --fs-title:16px;    --lh-title:24px;
  --fs-body:14px;     --lh-body:20px;
  --fs-label:13px;    --lh-label:18px;
  --fs-caption:12px;  --lh-caption:16px;
  --fs-micro:11px;    --lh-micro:14px;

  --ease-standard:cubic-bezier(.2,0,0,1);
  --hairline:color-mix(in srgb, var(--md-sys-color-outline-variant) 55%, transparent);
}
```

### 3.2 卡片

```css
.card{
  gap:var(--space-3);
  padding:var(--space-5);
  margin-bottom:var(--space-3);
  background:var(--md-sys-color-surface-container);
  border:0;
  border-radius:var(--radius-lg);
}
.card-head{ min-height:var(--space-6); }
.card-head + *{ margin-top:calc(-1 * var(--space-1)); }
.card-head h2{
  font-size:var(--fs-title-lg); line-height:var(--lh-title-lg); font-weight:500;
}
```

说明：`gap` 16→12 收紧卡内，`card-head + *` 再减 4px 让"标题-内容"成为一组，与"内容-内容"拉开差异，这是 D1 的解法。

### 3.3 键值行

```css
.kv{
  padding:11px 0;
  font-size:var(--fs-body); line-height:var(--lh-body);
  font-variant-numeric:tabular-nums;
}
.kv + .kv{ border-top:1px solid var(--hairline); }
.kv .k{ font-size:var(--fs-label); }
.kv .v{ font-weight:500; }
```

### 3.4 数字对齐

```css
.big, .kv .v, .hero-cell .v, .net-row .v, .badge{ font-variant-numeric:tabular-nums; }
```

### 3.5 hero 区

```css
.hero-grid{ gap:var(--space-2); }
.hero-cell{
  padding:12px;
  border-radius:var(--radius-md);
  background:color-mix(in srgb, currentColor 8%, transparent);
}
.hero-cell .k{
  display:flex; align-items:center; gap:4px;
  font-size:var(--fs-caption); line-height:var(--lh-caption);
  letter-spacing:.2px; opacity:.8;
}
.hero-cell .v{ font-size:var(--fs-title); line-height:var(--lh-title); font-weight:500; }
.big{ font-size:var(--fs-display); line-height:var(--lh-display); }
.cap{ font-size:var(--fs-caption); letter-spacing:.4px; opacity:.8; }
```

### 3.6 动效曲线收敛

把 `ui.css` 内 3 处 `cubic-bezier(.2,0,0,1)` 改为 `var(--ease-standard)`（`.nav-tab .icon-pill`、`.savebar`、`.savebar.show`）。

## 4 P1 图标体系

### 4.1 图标源

只用 `@material-design-icons/svg/filled/*.svg?raw`。已在 0.14.15 中确认存在：

```
wifi_tethering.svg  battery_full.svg  devices.svg
```

不得使用自绘 SVG、不得使用 outlined 版本、不得给图标加彩色底（会与 `currentColor` 体系冲突）。

### 4.2 icons.js 增量

```js
import tethering from '@material-design-icons/svg/filled/wifi_tethering.svg?raw';
import battery   from '@material-design-icons/svg/filled/battery_full.svg?raw';
import devices   from '@material-design-icons/svg/filled/devices.svg?raw';

const GLYPHS = { /* 原有 */, tethering, battery, devices };
```

### 4.3 hero 三格加符号

`app.js:352-354` 改为：

```js
<div class="hero-cell"><div class="k">${ic('battery',14)}${t('电量')}</div><div class="v">…</div></div>
<div class="hero-cell"><div class="k">${ic('tethering',14)}${t('热点')}</div><div class="v">…</div></div>
<div class="hero-cell"><div class="k">${ic('devices',14)}${t('客户端')}</div><div class="v">…</div></div>
```

配套：

```css
.hero-cell .k md-icon{ font-size:14px; width:14px; height:14px; display:flex; }
.hero-cell .k md-icon svg{ width:14px; height:14px; fill:currentColor; }
```

### 4.4 卡标题图标（仅两处）

```css
.card-head md-icon{ font-size:20px; width:20px; height:20px; color:var(--md-sys-color-primary); }
```

- `条件判定` 前：`ic('shield',20)`
- `网络与热点` 前：`ic('tethering',20)`

其余卡片不加，避免每张卡都长角。

### 4.5 状态点统一（解 D7、D8）

`ui.css` 新增，替代 `app.js:323` 的 inline style：

```css
.status-dot{
  display:inline-flex; align-items:center; justify-content:center;
  width:28px; height:28px; flex:0 0 auto; border-radius:50%;
  background:var(--md-sys-color-secondary-container);
  color:var(--md-sys-color-on-secondary-container);
}
.status-dot.ok{ background:var(--md-sys-color-tertiary-container); color:var(--md-sys-color-on-tertiary-container); }
.status-dot.bad{ background:var(--md-sys-color-error-container); color:var(--md-sys-color-on-error-container); }
.status-dot svg{ width:16px; height:16px; fill:currentColor; }
```

`app.js:323-326` 改为：

```js
<span class="status-dot ${cls}">${ic(ico,16)}</span>
```

`app.js:328` 的 `.kv` 换成新类，去掉 inline：

```css
.kv-stack{ display:block; padding:0; }
.kv-stack .t{ font-size:var(--fs-body); font-weight:500; }
.kv-stack .s{ margin-top:2px; }
```

## 5 P1 顶栏与底栏

### 5.1 顶栏

```css
.top-bar h1{ font-size:var(--fs-headline); line-height:var(--lh-headline); letter-spacing:0; }
.top-bar .sub{ font-size:var(--fs-caption); letter-spacing:.2px; }
```

理由：截图副标题 `Force mode · Battery 80% · PID 28451` 的 `.4px` 字距在长字符串上显松散。

### 5.2 底栏

保持结构不动，仅：

```css
.nav-tab{ font-size:var(--fs-caption); letter-spacing:0; }
.nav-tab .icon-pill{ transition:width .25s var(--ease-standard),
                                 background-color .2s var(--ease-standard); }
```

## 6 P2 状态与文案层级

```css
.note{ font-size:var(--fs-label); line-height:var(--lh-label); gap:var(--space-3); }
.err-text{ font-size:var(--fs-label); }
.sect-title{ margin:var(--space-5) var(--space-1) var(--space-2); font-size:var(--fs-caption); }
.badge{ font-size:var(--fs-caption); }
```

## 7 反向清单（明确不做）

1. 不加渐变、模糊、玻璃态、投影。
2. 不加逐卡入场动画（滚动容器内做动画在低端机掉帧）。
3. 不引入图标字体或外部 CDN。
4. 不改 `--md-sys-color-*` 命名与 `applyTheme()` 的注入方式。
5. 不动 `savebar`、`trackKeyboardInset()`、`--kb-inset`。
6. 不在卡片内新增分割容器或嵌套卡片。
7. 不把 `条件判定` 的三行改成表格。
8. 不给 hero 卡加背景图或大号水印图标。

## 8 验收

1. `grep -n 'style="' src/app.js`：剩余项只能是布局类（`flex:*`、`min-width:0`、`margin-top`），不得出现 `font-size`、`padding`、`border-radius`。
2. 五个 tab（状态/控制/配置/设备/日志）在 360x800 与 412x915 两档下无横向溢出、无文字截断异常。
3. `node smoke.mjs` 通过。
4. 对比度：`.kv .k` 与 `.card` 背景 ≥ 4.5:1；分隔线 `--hairline` 可见但不抢字（目测验收，深色主题必看）。
5. `.hero-cell` 实际渲染高度 ≥ 48px。
6. `prefers-reduced-motion: reduce` 下底栏与保存条无过渡。
7. `npm run build:mod` 成功，`webroot/assets` 重新生成，`webroot/index.html` 引用更新。
8. 安全区：开启手势导航与三键导航各截一次，顶栏与底栏无重叠。

## 9 风险与回滚

- `.card{gap}` 与 `.card-head + *` 影响全部 5 个页面（含流量、配置、设备、日志），需逐页目测。
- `.kv .v{font-weight:500}` 会让长 IP、长域名字符串变重，`net-row` 已单独覆盖 `.v{text-align:left}`，需确认该页不引入字重。
- 回滚：`git checkout -- webui/src`，构建产物随 `npm run build:mod` 重新生成。
