import { afterEach, describe, expect, test } from "bun:test";
import { mkdirSync } from "node:fs";
import { join } from "node:path";
import { removeHostRoots, withHost } from "./helpers/host";

afterEach(removeHostRoots);

function envFor(home: string, path = "/usr/bin:/bin"): Record<string, string> {
	return {
		HOME: home,
		XDG_CONFIG_HOME: join(home, ".config"),
		XDG_DATA_HOME: join(home, ".local/share"),
		XDG_CACHE_HOME: join(home, ".cache"),
		XDG_STATE_HOME: join(home, ".local/state"),
		PATH: path,
	};
}

describe("environment loading", () => {
	test("env.sh keeps ~/.local/bin first and quotes values literally", () => {
		withHost(
			{
				kind: "headless",
				override: "env:\n  DEMO: \"a$HOME`id`!b\"\n",
			},
			(run) => {
				run.apply();
				const home = run.destination();
				mkdirSync(join(home, ".local/bin"), { recursive: true });
				mkdirSync(join(home, ".local/share/nvim/mason/bin"), { recursive: true });
				const source = join(home, ".system/env.sh");
				const result = Bun.spawnSync(
					[
						"bash",
						"--noprofile",
						"--norc",
						"-c",
						'set -u; . "$1"; . "$1"; printf "DEMO=<%s>\\nLANG=<%s>\\nPATH=<%s>\\n" "$DEMO" "$LANG" "$PATH"',
						"bash",
						source,
					],
					{ env: envFor(home), stdout: "pipe", stderr: "pipe" },
				);
				expect(result.exitCode).toBe(0);
				const stdout = result.stdout.toString();
				expect(stdout).toContain("DEMO=<a$HOME`id`!b>");
				expect(stdout).toContain("LANG=<C.UTF-8>");
				const path = stdout.match(/^PATH=<(.*)>$/m)?.[1] ?? "";
				expect(path.split(":").slice(0, 2)).toEqual([
					join(home, ".local/bin"),
					join(home, ".local/share/nvim/mason/bin"),
				]);
				// Guard is idempotent: second source must not duplicate entries.
				expect(path.split(":").filter((dir) => dir === join(home, ".local/bin"))).toHaveLength(1);
			},
		);
	}, 120_000);

	test("macOS uses a valid UTF-8 locale default", () => {
		withHost({ kind: "mac" }, (run) => {
			run.apply();
			expect(run.read(".system/env.sh")).toContain('"${LANG:=en_US.UTF-8}"');
		});
	}, 120_000);
});
