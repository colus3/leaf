import { defineConfig } from "vite";

// Tauri dev 서버 설정: 고정 포트, 화면 지우기 끔.
// design/tokens/tokens.css를 저장소 상위 경로에서 직접 가져오므로 fs.allow에 저장소 루트를 넣는다.
export default defineConfig({
  clearScreen: false,
  server: {
    port: 1420,
    strictPort: true,
    watch: { ignored: ["**/src-tauri/**"] },
    fs: { allow: ["..", "../.."] },
  },
  build: { target: "es2022" },
});
