import { defineConfig } from "vitest/config";
import vue from "@vitejs/plugin-vue";
import tailwindcss from "@tailwindcss/vite";

export default defineConfig(({ command }) => ({
  base: command === "build" ? "/build/" : "/",
  publicDir: false,
  plugins: [vue(), tailwindcss()],
  server: {
    strictPort: true,
    cors: true,
  },
  build: {
    outDir: "public/build",
    emptyOutDir: true,
    manifest: true,
    rollupOptions: {
      input: "resources/js/app.ts",
    },
  },
  test: {
    environment: "happy-dom",
    include: ["resources/js/**/*.spec.ts"],
  },
}));
