- Docker images of scaffolded Next.js, NestJS and Vite + React projects build again: the Node 26 base image has no
  corepack, so the Dockerfiles install pnpm (or Yarn 1) with `npm` at the version in `packageManager`. Existing projects
  follow `skills/migrate/docker-pnpm.md`; a harness refresh prints an advisory line when `corepack enable` is still there.
- The `dev` images answer on a published port for Vite + React, and the Next.js and Vite + React entrypoints run
  `npm run <script>` in npm projects.
