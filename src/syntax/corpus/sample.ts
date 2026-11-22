// A typed task store, written for the syntax corpus.
import { EventEmitter } from "node:events";

export type Priority = "low" | "normal" | "high";
export type Status = "open" | "done" | "dropped";

export interface Identified {
  readonly id: number;
}

export interface Task extends Identified {
  title: string;
  priority: Priority;
  status: Status;
  tags: string[];
  due?: Date;
  owner?: string | null;
}

export interface StoreOptions {
  limit?: number;
  prefix?: string;
  onError?: (error: Error) => void;
}

export enum SortOrder {
  ById = 0,
  ByPriority = 1,
  ByDue = 2,
}

export class StoreError extends Error {
  constructor(
    message: string,
    readonly code: number = 0,
  ) {
    super(message);
    this.name = "StoreError";
  }
}

const DEFAULT_LIMIT = 1_000;
const HEX_MASK = 0xdead_beef;

export class TaskStore<T extends Task = Task> extends EventEmitter {
  private readonly items = new Map<number, T>();
  private nextId = 1;
  protected prefix: string;

  constructor(private readonly options: StoreOptions = {}) {
    super();
    this.prefix = options.prefix ?? "task";
  }

  get size(): number {
    return this.items.size;
  }

  add(init: Omit<T, "id" | "status"> & Partial<Pick<T, "status">>): T {
    const limit = this.options.limit ?? DEFAULT_LIMIT;
    if (this.items.size >= limit) {
      throw new StoreError(`store is full (${limit})`, 507);
    }
    const task = {
      ...init,
      id: this.nextId++,
      status: init.status ?? "open",
    } as T;
    this.items.set(task.id, task);
    this.emit("add", task);
    return task;
  }

  find(predicate: (task: T) => boolean): T[] {
    const found: T[] = [];
    this.items.forEach((task) => {
      if (predicate(task)) found.push(task);
    });
    return found;
  }

  byPriority(priority: Priority): T[] {
    return this.find((task) => task.priority === priority && task.status === "open");
  }

  sorted(order: SortOrder = SortOrder.ById): T[] {
    const key = (task: T): number | string => {
      switch (order) {
        case SortOrder.ById:
          return task.id;
        case SortOrder.ByDue:
          return task.due?.getTime() ?? Number.MAX_SAFE_INTEGER;
        default:
          return task.priority;
      }
    };
    return [...this.items.values()].sort((a, b) => {
      const ka = key(a);
      const kb = key(b);
      return ka < kb ? -1 : ka > kb ? 1 : 0;
    });
  }

  update(id: number, patch: Partial<Omit<T, "id">>): T {
    const before = this.items.get(id);
    if (!before) {
      throw new StoreError(`no task ${id}`, 404);
    }
    const after = { ...before, ...patch };
    this.items.set(id, after);
    this.emit("update", before, after);
    return after;
  }

  label(task: T): string {
    const tags = task.tags.length ? ` [${task.tags.join(", ")}]` : "";
    const owner = task.owner ?? "unassigned";
    return `${this.prefix}-${task.id}: ${task.title} (${task.priority}, ${owner})${tags}`;
  }

  async save<W extends { write(text: string): Promise<void> }>(writer: W): Promise<number> {
    try {
      const lines = this.sorted(SortOrder.ByPriority).map((task) => this.label(task));
      await writer.write(lines.join("\n"));
      return lines.length;
    } catch (error) {
      const err = error instanceof Error ? error : new Error(String(error));
      this.options.onError?.(err);
      return 0;
    }
  }
}

const example: Task = {
  id: 1,
  title: "write \"quotes\" and a \\ backslash",
  priority: "high",
  status: "open",
  tags: ["corpus", "types"],
  due: new Date("2024-06-01T09:00:00Z"),
  owner: null,
};

const store = new TaskStore<Task>({ limit: 10, prefix: "demo" });
store.add(example);

// A template literal with substitutions and an escaped backtick.
const banner = `store ${store.size} of ${HEX_MASK & 0xff} \`items\``;
console.log(banner, store.byPriority("high").length);
