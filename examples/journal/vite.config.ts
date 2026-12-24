import { defineConfig } from "vitest/config";
import vue from "@vitejs/plugin-vue";

export default defineConfig(({ command }) => ({
  base: command === "build" ? "/build/" : "/",
  publicDir: false,
  plugins: [vue()],
  build: {
    outDir: "public/build",
    emptyOutDir: true,
    manifest: true,
    rollupOptions: {
      input: "resources/js/editor.ts",
    },
  },
  server: {
    strictPort: true,
    cors: true,
  },
  test: {
    environment: "happy-dom",
    include: ["resources/js/**/*.spec.ts"],
  },
}));
