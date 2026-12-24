import { defineConfig } from "vitest/config";
import vue from "@vitejs/plugin-vue";
import tailwindcss from "@tailwindcss/vite";

export default defineConfig(({ command }) => {
  const backend = process.env.BAZIG_BACKEND_URL || "http://127.0.0.1:8000";
  return {
    base: command === "build" ? "/build/" : "/",
    plugins: [vue(), tailwindcss()],
    server: {
      strictPort: true,
      proxy: {
        "/api": {
          target: backend,
          changeOrigin: false,
        },
      },
    },
    build: {
      outDir: "public/build",
      emptyOutDir: true,
      manifest: true,
    },
    test: {
      environment: "happy-dom",
      include: ["resources/js/**/*.spec.ts"],
    },
  };
});
