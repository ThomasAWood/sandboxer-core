// Exercises public reload() with a real disposable Docker sandbox, not a direct
// helper invocation: current config, placeholders/environment, cache reuse,
// producer-output invalidation, caller build permissions, built manifest and cleanup.
import { randomUUID } from "node:crypto";
import { mkdir, mkdtemp, readFile, readdir, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { expect, it } from "vitest";
import { resolveConfig } from "../config/load.js";
import { planFor } from "../config/plan.js";
import { createDocker } from "../docker.js";
import { containerName } from "../naming.js";
import { labelsFor } from "./labels.js";
import { reload } from "./index.js";

const image = process.env.SANDBOXER_TEST_STATIC_IMAGE;
it.skipIf(!image)("reuses static builds through reload() and refreshes declared inputs without changing the boot plan", async ({ onTestFinished }) => {
  const root = await mkdtemp(join(tmpdir(), "sandboxer-reload-integration-"));
  const workspace = join(root, "work");
  const run = join(root, "run");
  const www = join(root, "www");
  for (const path of ["work/app", "work/producer/dist", "run", "www", "cache"]) {
    await mkdir(join(root, path), { recursive: true });
  }
  await writeFile(join(workspace, "producer/dist/input.txt"), "asset-one");
  const docker = createDocker();
  const slug = `test-${randomUUID().slice(0, 8)}`;
  const project = "cachetest";
  const container = containerName(project, slug);
  onTestFinished(async () => {
    await docker.raw(["rm", "--force", container]);
    await rm(root, { recursive: true, force: true });
  });
  const app = {
    label: "app", package: "app", out: "build-out", cache: true,
    cache_inputs: ["app", "producer/dist"], cache_git: false,
    build: 'umask > /tmp/build-umask; : > /tmp/build-mode; printf x >> /tmp/build-count; mkdir -p {out}; printf "%s|{name}|" "$GREETING" > {out}/index.html; cat ../producer/dist/input.txt >> {out}/index.html',
  };
  const config = (greeting: string, overrides = {}) => resolveConfig({
    project, sandboxer: ">=0.1.0", access: { apps: "private" }, database: { driver: "none" },
    env: { GREETING: greeting },
    frontends: { apps: [
      { ...app, ...overrides },
      { label: "producer", package: "producer", out: "dist", build: "generate", in_build_all: false },
    ] },
  }, join(workspace, "sandboxer.yaml"));
  // The running container intentionally has stale build and env definitions.
  const boot = JSON.stringify(planFor(config("stale", { out: "dist", build: "exit 99" })));
  const plan = join(root, "boot-plan.json");
  await writeFile(plan, boot);
  const scripts = fileURLToPath(new URL("../../../../container/scripts/", import.meta.url));
  const labels = labelsFor({ project, slug, branch: "test", commit: "fixture", dirty: false,
    worktree: workspace, driver: "none", access: "private" });
  await docker.ok(["run", "--detach", "--pull=never", "--network", "none", "--name", container,
    ...Object.entries(labels).flatMap(([key, value]) => ["--label", `${key}=${value}`]),
    "--env", `SANDBOXER_PROJECT=${project}`, "--env", `SANDBOXER_SLUG=${slug}`,
    "-v", `${workspace}:/workspace`, "-v", `${run}:/run/sandboxer`, "-v", `${www}:/srv/www`,
    "-v", `${join(root, "cache")}:/var/cache/sandboxer/static-builds`,
    "-v", `${scripts}:/opt/sandboxer/scripts:ro`, "-v", `${plan}:/sandboxer/plan.json:ro`,
    "--entrypoint", "sleep", image!, "300"]);
  const build = (greeting = 'fresh "quoted" value', overrides = {}) => reload(project, slug, {
    kind: "frontend", target: "app", docker, config: config(greeting, overrides),
  });
  // Inspect Linux-native permissions: macOS bind mounts can synthesize modes.
  const callerUmask = (await docker.exec(container, ["sh", "-c", "umask"])).stdout.trim();
  const expectedMode = (0o666 & ~Number.parseInt(callerUmask, 8)).toString(8);
  const assertBuildPermissions = async () => {
    expect((await docker.exec(container, ["cat", "/tmp/build-umask"])).stdout.trim()).toBe(callerUmask);
    expect((await docker.exec(container, ["stat", "-c", "%a", "/tmp/build-mode"])).stdout.trim()).toBe(expectedMode);
  };
  const first = await build();
  expect(first.failed, first.output).toEqual([]);
  expect(first.output).toContain("cache miss");
  await assertBuildPermissions();
  const second = await build();
  expect(second.failed, second.output).toEqual([]);
  expect(second.output).toContain("reused app from cache");
  await assertBuildPermissions();
  expect((await docker.exec(container, ["cat", "/tmp/build-count"])).stdout).toBe("x");
  expect(await readFile(join(www, "app/index.html"), "utf8")).toBe('fresh "quoted" value|app|asset-one');
  expect(JSON.parse(await readFile(join(www, ".built.json"), "utf8"))).toHaveProperty("app");

  await writeFile(join(workspace, "producer/dist/input.txt"), "asset-two");
  const changedInput = await build();
  expect(changedInput.output).toContain("cache miss");
  expect(await readFile(join(www, "app/index.html"), "utf8")).toContain("asset-two");
  const changedConfig = await build("new environment", { out: "new-dist" });
  expect(changedConfig.failed, changedConfig.output).toEqual([]);
  expect(changedConfig.output).toContain("cache miss");
  expect(await readFile(join(www, "app/index.html"), "utf8")).toBe("new environment|app|asset-two");
  expect((await build("new environment", { out: "new-dist" })).output).toContain("reused app");
  expect((await docker.exec(container, ["cat", "/tmp/build-count"])).stdout).toBe("xxx");

  const failed = await build("new environment", { build: "exit 7" });
  expect(failed.failed).toEqual(["app"]);
  expect(await readFile(join(www, "app/index.html"), "utf8")).toBe("new environment|app|asset-two");
  expect(await readFile(plan, "utf8")).toBe(boot);
  expect((await readdir(run)).filter(name => name.startsWith("reload-static."))).toEqual([]);
}, 90_000);
