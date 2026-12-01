import { defineConfig } from 'vite';

export default defineConfig({
  base: './',
  build: {
    /* 直接构建进仓库里的 webroot/，api.sh 原地保留 */
    outDir: '../webroot',
    emptyOutDir: false,
    target: 'chrome100',
    cssCodeSplit: false,
    assetsInlineLimit: 0,
    rollupOptions: {
      output: {
        entryFileNames: 'assets/[name]-[hash].js',
        chunkFileNames: 'assets/[name]-[hash].js',
        assetFileNames: 'assets/[name]-[hash][extname]',
      },
    },
  },
  server: { host: '127.0.0.1', port: 5174 },
});
