import { fileURLToPath } from 'node:url';
import { defineConfig } from 'vitest/config';

const srcDir = fileURLToPath(new URL('./src', import.meta.url));

// Pure utility functions only — no DOM required, so run in the node environment.
export default defineConfig({
  resolve: {
    alias: {
      '#ui/': `${srcDir}/`,
      '#ui': srcDir,
    },
  },
  test: {
    environment: 'node',
    include: ['src/**/*.test.ts'],
  },
});
