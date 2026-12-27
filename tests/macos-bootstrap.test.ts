import { afterEach, describe, expect, test } from "bun:test";
import { cpSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { isolatedEnv, newTempRoot, removeHostRoots, withoutLocalOverride } from "./helpers/host";

// install.sh takes its brew branch by absolute path (/opt/homebrew/bin/brew or
// /usr/local/bin/brew), so only a real macOS runner reaches it. The script ends
// in `chezmoi init --apply`; a shim logs that one call so the test exercises the
// Darwin branch without deploying the whole machine.

const REPO = join(import.meta.dir, "..");
const TIMEOUT = 600_000;

const shq = (text: string) => `'${text.replaceAll("'", "'\\''")}'`;

const PACKAGES = [
	"git",
	"chezmoi",
	"mise",
	"zsh-autosuggestions",
	"zsh-syntax-highlighting",
	"zsh-history-substring-search",
];

afterEach(removeHostRoots);

function brewHas(formula: string): boolean {
	const result = Bun.spawnSync(["brew", "list", "--formula", "--versions", formula], {
		stdout: "pipe",
		stderr: "pipe",
	});
	return result.exitCode === 0;
}

describe("macOS bootstrap", () => {
	test.skipIf(process.platform !== "darwin")(
		"the Darwin branch installs the bootstrap set and the zsh plugins with real Homebrew, then runs chezmoi init --apply",
		() => {
			const root = newTempRoot("bootstrap-macos-");
			const copy = join(root, "repo");
			const bin = join(root, "bin");
			const home = join(root, "home");
			const calls = join(root, "calls.log");
			for (const dir of [bin, home]) mkdirSync(dir);

			cpSync(join(REPO, "install"), join(copy, "install"), { recursive: true });
			cpSync(join(REPO, "home"), join(copy, "home"), { recursive: true, filter: withoutLocalOverride });
			// chezmoi resolves --source <copy> to <copy>/home through this file.
			writeFileSync(join(copy, ".chezmoiroot"), readFileSync(join(REPO, ".chezmoiroot")));

			const real = Bun.which("chezmoi");
			if (!real) throw new Error("chezmoi is not on PATH");
			writeFileSync(
				join(bin, "chezmoi"),
				`#!/bin/sh\n` +
					`if [ "$1" = init ]; then printf '%s\\n' "$*" >> ${shq(calls)}; exit 0; fi\n` +
					`exec ${shq(real)} "$@"\n`,
				{ mode: 0o755 },
			);

			const result = Bun.spawnSync(["bash", join(copy, "install", "install.sh")], {
				env: {
					...isolatedEnv(home, bin),
					CHEZMOI: join(bin, "chezmoi"),
					HOMEBREW_NO_AUTO_UPDATE: "1",
					HOMEBREW_NO_INSTALL_CLEANUP: "1",
				},
				stdin: "ignore",
				stdout: "pipe",
				stderr: "pipe",
			});
			const output = `${result.stdout.toString()}${result.stderr.toString()}`;
			expect(result.exitCode, output).toBe(0);

			expect(readFileSync(calls, "utf8").trim()).toBe(`init --apply --source ${copy}`);
			expect(output).toContain(
				"2/2 brew: zsh packages — zsh-autosuggestions zsh-syntax-highlighting zsh-history-substring-search",
			);
			for (const formula of PACKAGES) expect(brewHas(formula), formula).toBe(true);
		},
		TIMEOUT,
	);
});
