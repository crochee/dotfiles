import { afterEach, describe, expect, test } from "bun:test";
import { type HostKind, removeHostRoots, withHost } from "./helpers/host";

afterEach(removeHostRoots);

// The WSL and mac pieces that live inside files every host gets: the host kind
// decides what is rendered, nothing probes the machine at run time.
const ENV = ".system/env.sh";
const ALIAS = ".system/alias.sh";

const WSLG_SOCKET = "if [ -S /mnt/wslg/runtime-dir/wayland-0 ]";
const BREW_SETUP = "for _b in /opt/homebrew/bin/brew /usr/local/bin/brew; do";
const LAUNCHD = 'log "cron: macOS launchd owns the scheduler; crontab entries installed as-is"';

// One row per forced kind: what its deployed files and hook plan carry.
const HOSTS: {
	kind: HostKind;
	wslg: boolean;
	ls: string;
	brew: boolean;
	launchd: boolean;
}[] = [
	{ kind: "headless", wslg: false, ls: "ls --color=auto", brew: false, launchd: false },
	{ kind: "wsl", wslg: true, ls: "ls --color=auto", brew: false, launchd: false },
	{ kind: "linux", wslg: false, ls: "ls --color=auto", brew: false, launchd: false },
	{ kind: "mac", wslg: false, ls: "ls -G", brew: true, launchd: true },
];

const TIMEOUT = 120_000;

describe("WSL and mac layers inside contents and hooks", () => {
	test.each(HOSTS)("$kind: environment file", ({ kind, wslg }) => {
		withHost({ kind }, (run) => {
			run.apply();
			expect(run.read(ENV).includes(WSLG_SOCKET)).toBe(wslg);
		});
	}, TIMEOUT);

	test.each(HOSTS)("$kind: alias file", ({ kind, ls }) => {
		withHost({ kind }, (run) => {
			run.apply();
			const alias = run.read(ALIAS);
			expect(alias.match(/^alias ls=.*$/gm)).toEqual([`alias ls='${ls}'`]);
			expect(alias).not.toContain("uname");
		});
	}, TIMEOUT);

	test.each(HOSTS)("$kind: hook plan", ({ kind, brew, launchd }) => {
		withHost({ kind }, (run) => {
			const plan = run.hookPlan();
			expect(plan.includes(BREW_SETUP)).toBe(brew);
			expect(plan.includes(LAUNCHD)).toBe(launchd);
		});
	}, TIMEOUT);

	test("the docker ps alias keeps its Go format placeholders", () => {
		withHost({ kind: "wsl" }, (run) => {
			run.apply();
			expect(run.read(ALIAS)).toContain("table {{.Names}}\\t{{.Image}}\\t{{.Status}}\\t{{.Ports}}");
		});
	}, TIMEOUT);
});
