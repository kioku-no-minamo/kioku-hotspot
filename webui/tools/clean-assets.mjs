/* 只删除「上次构建残留、这次没被 index.html 引用」的哈希产物。
   绝不碰 api.sh 之类的其它文件。 */
import { readFileSync, readdirSync, unlinkSync, existsSync } from 'node:fs';
import { join } from 'node:path';

const MOD_ROOT = process.env.MOD_ROOT || '/data/adb/modules';
const MOD_ID = process.env.MOD_ID || 'chrome_doh';
const root = process.argv[2] || `../webroot`;

const indexPath = join(root, 'index.html');
const assetsDir = join(root, 'assets');
if (!existsSync(indexPath) || !existsSync(assetsDir)) { console.log('跳过（缺 index.html 或 assets/）'); process.exit(0); }

const html = readFileSync(indexPath, 'utf8');
let removed = 0;
for (const f of readdirSync(assetsDir)) {
  // 只匹配我们自己的产物：name-HASH.js|css
  if (!/^[\w.]*-[A-Za-z0-9_-]{8}\.(js|css|map)$/.test(f)) continue;
  if (html.includes(f)) continue;
  unlinkSync(join(assetsDir, f));
  console.log('  删除残留:', f);
  removed++;
}
console.log(removed ? `  共删除 ${removed} 个` : '  无残留');
