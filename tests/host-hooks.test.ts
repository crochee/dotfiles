import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
	type HostKind,
	type HostOptions,
	detectKind,
	isolatedEnv,
	newTempRoot,
	removeHostRoots,
	withHost,
} from "./helpers/host";

afterEach(removeHostRoots);

const SYNC_WINDOWS = "sync-windows.sh";
const TOOLS = "30-install-tools.sh";
const CRONTAB = "install-crontab.sh";
const KINDS: HostKind[] = ["headless", "wsl", "linux", "mac"];

// The Windows mirror hook: forced kind by forced kind, then left to detection.
const SYNC: { name: string; opts: HostOptions; planned: boolean }[] = [
	{ name: "headless", opts: { kind: "headless" }, planned: false },
	{ name: "wsl", opts: { kind: "wsl" }, planned: true },
	{ name: "linux", opts: { kind: "linux" }, planned: false },
	{ name: "mac", opts: { kind: "mac" }, planned: false },
	{ name: "detected", opts: {}, planned: detectKind() === "wsl" },
];

// The hooks each kind plans; a planned hook has a body to run.
const PLANNED: Record<HostKind, string[]> = {
	headless: [TOOLS, CRONTAB],
	wsl: [SYNC_WINDOWS, TOOLS, CRONTAB],
	linux: [TOOLS, CRONTAB],
	mac: [TOOLS, CRONTAB],
};

const TIMEOUT = 120_000;

/** The text of one hook in the plan diff: the `+` lines of its block. Undefined when it is not planned. */
function plannedHook(plan: string, name: string): string | undefined {
	const lines = plan.split("\n");
	const header = lines.indexOf(`+++ b/.chezmoiscripts/${name}`);
	if (header === -1) return undefined;
	const body: string[] = [];
	for (const line of lines.slice(header + 1)) {
		if (line.startsWith("@@")) continue;
		if (!line.startsWith("+")) break;
		body.push(line.slice(1));
	}
	return body.join("\n");
}

/** `sh -n` over the text: the shell parses it without running it. */
function parses(text: string): boolean {
	const result = Bun.spawnSync(["sh", "-n"], {
		stdin: Buffer.from(text),
		stdout: "pipe",
		stderr: "pipe",
	});
	return result.exitCode === 0;
}

describe("hooks by host", () => {
	test.each(SYNC)("$name: the Windows mirror hook planned: $planned", ({ opts, planned }) => {
		withHost(opts, (run) => {
			expect(plannedHook(run.hookPlan(), SYNC_WINDOWS) !== undefined).toBe(planned);
		});
	}, TIMEOUT);

	test.each(KINDS)("%s: every planned hook is a script the shell parses", (kind) => {
		withHost({ kind }, (run) => {
			const plan = run.hookPlan();
			for (const name of PLANNED[kind]) {
				const text = plannedHook(plan, name);
				expect(text, name).toBeDefined();
				expect(text && parses(text), name).toBe(true);
			}
		});
	}, TIMEOUT);

	test("crontab hook preserves a user crontab it cannot read", () => {
		withHost({ kind: "headless" }, (run) => {
			const text = plannedHook(run.hookPlan(), CRONTAB);
			expect(text).toBeDefined();
			const root = newTempRoot("cron-hook-");
			const hook = join(root, "hook.sh");
			const home = join(root, "home");
			const bin = join(root, "bin");
			mkdirSync(home, { recursive: true });
			mkdirSync(bin, { recursive: true });
			mkdirSync(join(home, ".config/cron"), { recursive: true });
			writeFileSync(
				join(home, ".config/cron/crontab"),
				"# BEGIN chezmoi-managed\n# END chezmoi-managed\n",
			);
			writeFileSync(hook, text ?? "");
			writeFileSync(
				join(bin, "crontab"),
				'#!/bin/sh\nif [ "$1" = "-l" ]; then echo "permission denied" >&2; exit 1; fi\necho write >> "$HOME/write.log"\n',
				{ mode: 0o755 },
			);
			const result = Bun.spawnSync(["bash", hook], {
				env: { ...isolatedEnv(home, bin), HOME: home },
				stdout: "pipe",
				stderr: "pipe",
			});
			expect(result.exitCode).toBe(0);
			expect(existsSync(join(home, "write.log"))).toBe(false);
		});
	}, TIMEOUT);
});
