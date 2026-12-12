/**
 * The session list of the workbench: a filterable, scrolling selection list.
 *
 * The old pi-tui `SelectList` went away with its component API, so the
 * workbench keeps the part it used: type to filter, arrows to move, enter to
 * select, escape to clear the filter or cancel.
 */
import { matchesKey } from "../keys";

export interface SelectItem {
	value: string;
	label: string;
	description?: string;
	/** Extra text the filter matches against. */
	searchText?: string;
}

export interface SelectListRenderItemContext {
	item: SelectItem;
	selected: boolean;
	width: number;
}

export interface SelectListOptions {
	emptyText?: string;
	noMatchText?: string;
	renderItem(context: SelectListRenderItemContext): readonly string[];
	filterItems?(items: readonly SelectItem[], query: string): readonly SelectItem[];
}

/** True for a chunk of plain text, which a paste or a fast typist produces. */
function isPrintableText(data: string): boolean {
	if (data.length === 0 || data.startsWith("\x1b")) return false;
	for (const character of data) {
		if (character < " " || character === "\x7f") return false;
	}
	return true;
}

export class SelectList {
	onSelectionChange?: (item: SelectItem | undefined) => void;
	onSelect?: (item: SelectItem) => void;
	onCancel?: () => void;

	readonly #options: SelectListOptions;
	#all: readonly SelectItem[] = [];
	#items: readonly SelectItem[] = [];
	#index = 0;
	#offset = 0;
	#maxVisible: number;
	#query = "";

	constructor(items: readonly SelectItem[], maxVisible: number, options: SelectListOptions) {
		this.#options = options;
		this.#maxVisible = Math.max(1, maxVisible);
		this.setItems(items);
	}

	/** Replace the rows; the query, cursor and window are kept where they can. */
	setItems(items: readonly SelectItem[]): void {
		this.#all = items;
		this.#apply();
	}

	/** The row under the cursor after filtering. */
	getSelectedItem(): SelectItem | undefined {
		return this.#items[this.#index];
	}

	/** Rows the list draws at once. */
	setMaxVisible(maxVisible: number): void {
		this.#maxVisible = Math.max(1, maxVisible);
	}

	/** Handle a raw key; true when the list used it. */
	handleInput(data: string): boolean {
		if (matchesKey(data, "escape")) {
			if (this.#query.length > 0) {
				this.#query = "";
				this.#apply();
			} else {
				this.onCancel?.();
			}
			return true;
		}
		if (matchesKey(data, "up")) return this.#move(-1);
		if (matchesKey(data, "down")) return this.#move(1);
		if (matchesKey(data, "enter")) {
			const item = this.getSelectedItem();
			if (item) this.onSelect?.(item);
			return true;
		}
		if (matchesKey(data, "backspace")) {
			if (this.#query.length === 0) return false;
			this.#query = this.#query.slice(0, -1);
			this.#apply();
			return true;
		}
		if (isPrintableText(data)) {
			this.#query += data;
			this.#apply();
			return true;
		}
		return false;
	}

	/** The visible rows, with the cursor in sight. */
	render(width: number): readonly string[] {
		if (this.#all.length === 0) return [this.#options.emptyText ?? ""];
		if (this.#items.length === 0) return [this.#options.noMatchText ?? ""];
		const count = Math.max(1, this.#maxVisible);
		const maxOffset = Math.max(0, this.#items.length - count);
		if (this.#index < this.#offset) this.#offset = this.#index;
		else if (this.#index >= this.#offset + count) this.#offset = this.#index - count + 1;
		this.#offset = Math.min(maxOffset, Math.max(0, this.#offset));
		const rows: string[] = [];
		const end = Math.min(this.#items.length, this.#offset + count);
		for (let index = this.#offset; index < end; index++) {
			const item = this.#items[index];
			if (!item) continue;
			rows.push(
				...this.#options.renderItem({
					item,
					selected: index === this.#index,
					width,
				}),
			);
		}
		return rows;
	}

	#move(delta: number): boolean {
		if (this.#items.length === 0) return true;
		const next = Math.min(this.#items.length - 1, Math.max(0, this.#index + delta));
		if (next === this.#index) return true;
		this.#index = next;
		this.onSelectionChange?.(this.getSelectedItem());
		return true;
	}

	/** Re-filter the rows and tell the panel when the selection moved. */
	#apply(): void {
		const previous = this.getSelectedItem()?.value;
		const filtered = this.#options.filterItems ? this.#options.filterItems(this.#all, this.#query) : this.#all;
		const kept = previous === undefined ? -1 : filtered.findIndex(item => item.value === previous);
		this.#items = filtered;
		this.#index = kept >= 0 ? kept : Math.min(this.#index, Math.max(0, this.#items.length - 1));
		this.#offset = Math.min(this.#offset, Math.max(0, this.#items.length - 1));
		const selected = this.getSelectedItem();
		if (selected?.value !== previous) this.onSelectionChange?.(selected);
	}
}
