import { fileURLToPath } from 'node:url';

import { defineConfig, loadEnv } from '@rsbuild/core';
import { pluginBabel } from '@rsbuild/plugin-babel';
import { pluginSolid } from '@rsbuild/plugin-solid';

const srcDir = fileURLToPath(new URL('./src', import.meta.url));

const { publicVars } = loadEnv();

const apiTarget = process.env.ZWEQ_API_PROXY || 'http://127.0.0.1:8000';
const webPort = Number(process.env.ZWEQ_WEB_PORT || 3001);

export default defineConfig({
  html: {
    title: 'Zweq Admin',
    lang: 'zh-CN',
  },
  source: {
    define: publicVars,
  },
  server: {
    port: webPort,
    proxy: {
      '/api': apiTarget,
      '/uploads': apiTarget,
    },
  },
  resolve: {
    alias: {
      '#ui/': `${srcDir}/`,
      '#ui': srcDir,
    },
    extensions: ['.tsx', '.ts', '.jsx', '.js', '.mjs', '.json'],
  },
  plugins: [
    pluginBabel({
      include: /\.(?:jsx|tsx)$/,
    }),
    pluginSolid(),
  ],
});
