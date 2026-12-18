/**
 * minimax-5h-switch — return to the default model at MiniMax Token Plan quota
 * window starts: 00:00, 05:00, 10:00, 15:00 and 20:00 local time.
 *
 * A session that fell back to another model switches back to the `default` role
 * on its first main-agent turn in a new window. Each window is attempted once;
 * a window already spent on the default model counts as handled, so a
 * mid-window quota fallback waits for the next boundary instead of bouncing.
 */
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import type { ExtensionAPI, ExtensionContext } from "@oh-my-pi/pi-coding-agent";

const FIVE_HOURS_MS = 5 * 60 * 60 * 1000;
const LAST_SLOT_OF_DAY = 4;

type SwitchHost = Pick<ExtensionAPI, "setModel" | "getThinkingLevel" | "setThinkingLevel">;
type SwitchContext = Pick<ExtensionContext, "agent" | "model" | "models" | "sessionManager">;
type SwitchState = Record<string, number>;

function localMidnight(now: number): number {
	const date = new Date(now);
	return new Date(date.getFullYear(), date.getMonth(), date.getDate()).getTime();
}

function daySlot(now: number): number {
	return Math.min(LAST_SLOT_OF_DAY, Math.max(0, Math.floor((now - localMidnight(now)) / FIVE_HOURS_MS)));
}

export function quotaWindowStart(now: number): number {
	return localMidnight(now) + daySlot(now) * FIVE_HOURS_MS;
}

function stateFile(): string {
	const agentDir = process.env.PI_CODING_AGENT_DIR?.trim() || join(homedir(), ".omp", "agent");
	return join(agentDir, "cache", "minimax-5h-switch.json");
}

function readState(file: string): SwitchState {
	try {
		const raw = JSON.parse(readFileSync(file, "utf8")) as unknown;
		if (!raw || typeof raw !== "object" || Array.isArray(raw)) return {};
		const state: SwitchState = {};
		for (const [sessionId, value] of Object.entries(raw)) {
			if (typeof value === "number" && Number.isFinite(value)) state[sessionId] = value;
		}
		return state;
	} catch {
		return {};
	}
}

function writeState(file: string, state: SwitchState, windowStart: number): void {
	const current: SwitchState = {};
	for (const [sessionId, handledWindow] of Object.entries(state)) {
		if (handledWindow >= windowStart) current[sessionId] = handledWindow;
	}
	try {
		mkdirSync(dirname(file), { recursive: true });
		writeFileSync(file, `${JSON.stringify(current)}\n`);
	} catch {
		// Advisory state: a failed write only allows one extra attempt next turn.
	}
}

export async function maybeSwitchToDefault(host: SwitchHost, ctx: SwitchContext, now: number): Promise<void> {
	if (ctx.agent?.kind !== "main") return;

	const target = ctx.models.resolve("@default");
	if (!target) return;

	const windowStart = quotaWindowStart(now);
	const file = stateFile();
	const state = readState(file);
	const sessionId = ctx.sessionManager.getSessionId();
	const handledWindow = state[sessionId] ?? 0;

	if (ctx.model && ctx.model.provider === target.provider && ctx.model.id === target.id) {
		if (windowStart > handledWindow) {
			state[sessionId] = windowStart;
			writeState(file, state, windowStart);
		}
		return;
	}
	if (windowStart <= handledWindow) return;

	state[sessionId] = windowStart;
	writeState(file, state, windowStart);
	const thinkingLevel = host.getThinkingLevel();
	await host.setModel(target);
	if (thinkingLevel !== undefined) host.setThinkingLevel(thinkingLevel);
}

export default function minimaxFiveHourSwitch(pi: ExtensionAPI): void {
	pi.on("before_agent_start", async (_event, ctx) => {
		await maybeSwitchToDefault(pi, ctx, Date.now());
	});
}
