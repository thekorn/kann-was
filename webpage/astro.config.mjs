import { defineConfig } from "astro/config";

// A static site: `pnpm build` writes plain HTML, CSS, fonts and the
// Rex films to dist/.
export default defineConfig({
  output: "static",
});
