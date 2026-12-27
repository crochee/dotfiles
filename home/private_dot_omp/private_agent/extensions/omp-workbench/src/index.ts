/**
 * omp loads this entry at session start-up with every other extension, so it
 * only registers: the panel and its files open when `/workbench` runs.
 */
import type { ExtensionAPI, ExtensionCustomOptions } from "@oh-my-pi/pi-coding-agent";
import { WorkbenchPanel } from "./workbench/workbench";

/** Covers the whole page on the alternate screen; the transcript is untouched. */
const FULLSCREEN_OVERLAY: ExtensionCustomOptions = {
	overlay: true,
	fullscreen: true,
	mouse: "off",
};

export default function workbenchExtension(pi: ExtensionAPI): void {
	pi.setLabel("Workbench");

	pi.registerCommand("workbench", {
		description: "Open the session workbench (browse, inspect, switch sessions)",
		handler: async (_args, ctx) => {
			if (ctx.mode !== "tui" || !ctx.hasUI) return;
			await ctx.ui.custom<undefined>(
				(ui, theme, _keybindings, done) =>
					new WorkbenchPanel({
						ctx,
						ui,
						theme,
						done: () => done(undefined),
					}),
				FULLSCREEN_OVERLAY,
			);
		},
	});
}
