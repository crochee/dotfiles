import { existsSync, mkdirSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { afterEach, describe, expect, test } from "bun:test";
import { isolatedEnv, newTempRoot, removeHostRoots } from "./helpers/host";

const SCRIPT = join(import.meta.dir, "..", "home", ".chezmoiscripts", "run_once_after_prune-removed-targets.sh");
const EXTENSIONS = ".omp/agent/extensions";

// The targets whose source the repo deleted: four files and two directories.
const REMOVED = [
	`${EXTENSIONS}/minimax-5h-switch.ts`,
	`${EXTENSIONS}/omp-workbench/src/editor`,
	".config/nvim/lua/configs/wezterm-osc.lua",
	".config/nvim/README.md",
	".local/bin/sync-wox-shortcuts-db",
	".wox",
];
// A file still managed, beside a removed one.
const KEPT = `${EXTENSIONS}/omp-workbench/src/keys.ts`;

afterEach(removeHostRoots);

/** The HOME of a machine the cut left behind: a file inside every removed target, the kept file beside them. */
function staleHome(): string {
	const home = newTempRoot("prune-removed-targets-");
	const files = [
		`${EXTENSIONS}/minimax-5h-switch.ts`,
		`${EXTENSIONS}/omp-workbench/src/editor/panel.ts`,
		".config/nvim/lua/configs/wezterm-osc.lua",
		".config/nvim/README.md",
		".local/bin/sync-wox-shortcuts-db",
		".wox/wox-user/wox.db",
		KEPT,
	];
	for (const file of files) {
		mkdirSync(dirname(join(home, file)), { recursive: true });
		writeFileSync(join(home, file), "left behind\n");
	}
	return home;
}

/** The exit status of the hook run under `sh`, with `home` as the machine. */
function prune(home: string): number {
	const result = Bun.spawnSync(["sh", SCRIPT], { env: isolatedEnv(home), stdout: "pipe", stderr: "pipe" });
	return result.exitCode;
}

describe("the prune-removed-targets hook", () => {
	test("removes the targets this repo stopped managing, and nothing else", () => {
		const home = staleHome();

		prune(home);

		for (const target of REMOVED) expect(existsSync(join(home, target)), target).toBe(false);
		expect(existsSync(join(home, KEPT)), KEPT).toBe(true);
	});

	test("a machine that never had them: exits 0", () => {
		expect(prune(newTempRoot("prune-removed-targets-"))).toBe(0);
	});
});
