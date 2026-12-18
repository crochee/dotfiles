import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import minimaxFiveHourSwitch, {
	maybeSwitchToDefault,
	quotaWindowStart,
} from "../home/private_dot_omp/private_agent/extensions/minimax-5h-switch.ts";

const MINIMAX = { provider: "minimax-code-cn", id: "MiniMax-M4" };
const DEEPSEEK = { provider: "deepseek", id: "deepseek-flash" };

const at = (day: number, hour: number, minute = 0): number =>
	new Date(2026, 11, day, hour, minute, 0, 0).getTime();

type Handler = (event: unknown, ctx: unknown) => Promise<void> | void;

function makeHost(level = "high") {
	const switches: unknown[] = [];
	let currentLevel: string | undefined = level;
	const handlers = new Map<string, Handler>();
	const host = {
		setModel: async (model: unknown) => {
			switches.push(model);
			// omp resets the thinking level to the model default (max for MiniMax-M4).
			currentLevel = "max";
			return true;
		},
		getThinkingLevel: () => currentLevel,
		setThinkingLevel: (next: string) => {
			currentLevel = next;
		},
		on: (name: string, handler: Handler) => {
			handlers.set(name, handler);
		},
	};
	return {
		host: host as never,
		switches,
		handlers,
		level: () => currentLevel,
	};
}

function makeContext(
	model: { provider: string; id: string } = DEEPSEEK,
	kind = "main",
	sessionId = "session-1",
) {
	return {
		agent: { kind, id: "agent", name: "agent", depth: 0 },
		model,
		sessionManager: { getSessionId: () => sessionId },
		models: {
			resolve: (selector: string) => (selector === "@default" ? MINIMAX : undefined),
		},
	} as never;
}

describe("quota window boundaries", () => {
	test("windows start at 00:00, 05:00, 10:00, 15:00, 20:00 local time", () => {
		expect(quotaWindowStart(at(18, 0, 0))).toBe(at(18, 0, 0));
		expect(quotaWindowStart(at(18, 4, 59))).toBe(at(18, 0, 0));
		expect(quotaWindowStart(at(18, 5, 0))).toBe(at(18, 5, 0));
		expect(quotaWindowStart(at(18, 14, 59))).toBe(at(18, 10, 0));
		expect(quotaWindowStart(at(18, 15, 0))).toBe(at(18, 15, 0));
		expect(quotaWindowStart(at(18, 19, 59))).toBe(at(18, 15, 0));
		expect(quotaWindowStart(at(18, 20, 0))).toBe(at(18, 20, 0));
		expect(quotaWindowStart(at(18, 23, 59))).toBe(at(18, 20, 0));
		expect(quotaWindowStart(at(19, 0, 0))).toBe(at(19, 0, 0));
	});

});

describe("minimax-5h-switch", () => {
	let dir: string;
	let previousAgentDir: string | undefined;

	beforeEach(() => {
		dir = mkdtempSync(join(tmpdir(), "minimax-5h-"));
		previousAgentDir = process.env.PI_CODING_AGENT_DIR;
		process.env.PI_CODING_AGENT_DIR = dir;
	});

	afterEach(() => {
		if (previousAgentDir === undefined) delete process.env.PI_CODING_AGENT_DIR;
		else process.env.PI_CODING_AGENT_DIR = previousAgentDir;
		rmSync(dir, { recursive: true, force: true });
	});

	test("switches back to the default model once per 5h window and restores thinking", async () => {
		const { host, switches, level } = makeHost("high");
		const ctx = makeContext();

		await maybeSwitchToDefault(host, ctx, at(18, 0, 10));
		expect(switches).toEqual([MINIMAX]);
		expect(level()).toBe("high");

		await maybeSwitchToDefault(host, ctx, at(18, 0, 11));
		await maybeSwitchToDefault(host, ctx, at(18, 4, 59));
		expect(switches).toEqual([MINIMAX]);

		await maybeSwitchToDefault(host, ctx, at(18, 5, 0));
		expect(switches).toEqual([MINIMAX, MINIMAX]);
	});

	test("a window already spent on the default model is not retried after a mid-window fallback", async () => {
		const { host, switches } = makeHost();

		await maybeSwitchToDefault(host, makeContext(MINIMAX), at(18, 0, 10));
		expect(switches).toEqual([]);

		// Quota runs out mid-window; the fallback stays until the next boundary.
		await maybeSwitchToDefault(host, makeContext(DEEPSEEK), at(18, 1, 0));
		expect(switches).toEqual([]);

		await maybeSwitchToDefault(host, makeContext(DEEPSEEK), at(19, 0, 0));
		expect(switches).toEqual([MINIMAX]);
	});

	test("handled windows persist across restarts", async () => {
		const first = makeHost();
		await maybeSwitchToDefault(first.host, makeContext(), at(18, 0, 10));
		expect(first.switches).toEqual([MINIMAX]);

		const restarted = makeHost();
		await maybeSwitchToDefault(restarted.host, makeContext(), at(18, 0, 20));
		expect(restarted.switches).toEqual([]);

		await maybeSwitchToDefault(restarted.host, makeContext(), at(18, 5, 0));
		expect(restarted.switches).toEqual([MINIMAX]);
	});

	test("handled windows are tracked per session", async () => {
		const { host, switches } = makeHost();

		await maybeSwitchToDefault(host, makeContext(DEEPSEEK, "main", "session-a"), at(18, 0, 10));
		expect(switches).toEqual([MINIMAX]);

		await maybeSwitchToDefault(host, makeContext(DEEPSEEK, "main", "session-b"), at(18, 0, 20));
		expect(switches).toEqual([MINIMAX, MINIMAX]);
	});

	test("subagents do not consume or trigger the window", async () => {
		const { host, switches } = makeHost();

		await maybeSwitchToDefault(host, makeContext(DEEPSEEK, "sub"), at(18, 0, 10));
		expect(switches).toEqual([]);

		await maybeSwitchToDefault(host, makeContext(DEEPSEEK, "main"), at(18, 0, 11));
		expect(switches).toEqual([MINIMAX]);
	});

	test("before_agent_start handler switches at the current boundary time", async () => {
		const { host, switches, handlers } = makeHost();
		minimaxFiveHourSwitch(host);
		const handler = handlers.get("before_agent_start");
		expect(handler).toBeDefined();

		const realNow = Date.now;
		Date.now = () => at(18, 5, 0);
		try {
			await handler!(undefined, makeContext());
		} finally {
			Date.now = realNow;
		}
		expect(switches).toEqual([MINIMAX]);
	});
});
