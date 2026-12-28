<!-- ref: migrate/docker-pnpm.md
     loaded-by: migrate/SKILL.md
     prereq: Node project scaffolded by Protostar whose Dockerfile or docker-entrypoint.sh calls corepack. Do not invoke this file directly — it is loaded at runtime by the protostar:migrate skill. -->

# Docker image without corepack

Node 26 images ship npm only: no corepack, pnpm or yarn. A `Dockerfile` that runs `corepack enable pnpm` stops at `docker build` with `corepack: not found`.

Both files belong to the project, so a harness refresh does not replace them. If they have local changes, show the user the current lines and change them only after the user confirms.

Copy from the stack's template files (under `<skill-dir>/../scaffold/`):

- Next.js: `nextjs/template/Dockerfile`, `nextjs/template/docker-entrypoint.sh`
- NestJS: `nestjs/template/Dockerfile`, `nestjs/template/docker-entrypoint.sh`
- Vite + React: `vite-react/template/Dockerfile`, `vite-react/template/docker-entrypoint.sh`

## Steps

1. Check `package.json`: `"packageManager"` must name an exact version, for example `pnpm@<x.y.z>` (`yarn@1.<y>.<z>` for a `yarn.lock` project). Add it if missing.
2. In `Dockerfile`, replace each dependency-install `RUN` with the template's one (NestJS has two: `deps` and `prod-deps`). Stages built `FROM deps` already have the package manager: remove `corepack enable pnpm &&` from their `RUN`.
3. In `docker-entrypoint.sh`, remove the corepack call and run `pnpm` directly, as the template does.
4. Next.js and Vite + React: copy the npm branch of `docker-entrypoint.sh` from the template. `exec npm "$@"` runs `npm dev`, which is not an npm command.
5. Vite + React: set the `dev` stage to `CMD ["dev", "--host", "0.0.0.0"]`, or a published port gets no answer. Do not set `server.host` in `vite.config.ts`: that exposes every local dev server to the network. A `command:` override (Compose, `docker run`) needs `--host 0.0.0.0` too.

## Verify

`docker build -t app .`, then `docker build --target dev -t app:dev .` and start it with `docker run -p 3000:3000 app:dev`: both builds pass and a request from the host gets an answer. `docker run --rm --entrypoint pnpm app:dev --version` prints the `packageManager` version.
