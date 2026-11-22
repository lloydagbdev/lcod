// An event log with a small scheduler, written for the syntax corpus.
'use strict';

const MAX_EVENTS = 200;
const HEX = 0xdeadbeef;
const BINARY = 0b1010_1010;
const OCTAL = 0o755;
const BIG = 123456789012345678901234567890n;
const RATIO = 1.5e-9;
const FLOAT = .5;

/* Event levels, from quiet to loud. */
const Level = Object.freeze({
  DEBUG: 10,
  INFO: 20,
  WARN: 30,
  ERROR: 40,
});

/**
 * A log of events, kept in memory.
 */
class EventLog {
  #events = [];
  #listeners = new Set();

  constructor(name = "default", { limit = MAX_EVENTS } = {}) {
    this.name = name;
    this.limit = limit;
  }

  get size() {
    return this.#events.length;
  }

  add(level, message, ...details) {
    if (this.#events.length >= this.limit) {
      this.#events.shift();
    }
    const event = {
      level,
      message: String(message),
      details,
      at: new Date(),
    };
    this.#events.push(event);
    for (const listener of this.#listeners) {
      listener(event);
    }
    return event;
  }

  on(listener) {
    this.#listeners.add(listener);
    return () => this.#listeners.delete(listener);
  }

  filter(predicate) {
    return this.#events.filter(predicate);
  }

  toText() {
    return this.#events
      .map(({ level, message, at }) => {
        const stamp = at.toISOString();
        return `${stamp} [${level}] ${message}`;
      })
      .join("\n");
  }

  async flush(target) {
    try {
      const { writeFile } = await import("node:fs/promises");
      await writeFile(target, this.toText() + "\n", "utf8");
      return true;
    } catch (error) {
      console.error(`flush failed: ${error.message}`);
      return false;
    }
  }
}

function backoff(attempt, base = 100) {
  const wait = Math.min(base * 2 ** attempt, 30_000);
  return wait + Math.floor(Math.random() * 50);
}

async function retry(task, attempts = 3) {
  for (let i = 0; i < attempts; i++) {
    try {
      return await task(i);
    } catch (err) {
      if (i === attempts - 1) throw err;
      await new Promise((resolve) => setTimeout(resolve, backoff(i)));
    }
  }
}

const slug = (text) =>
  text
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, "-")
    .replace(/^-|-$/g, "");

function summarise(events) {
  const counts = new Map();
  for (const event of events) {
    counts.set(event.level, (counts.get(event.level) ?? 0) + 1);
  }
  const parts = [];
  for (const [level, count] of counts) {
    parts.push(`${level}=${count}`);
  }
  const escaped = "quote \" backslash \\ tab \t newline \n";
  return `log ${escaped.length}: ${parts.join(", ")}`;
}

const log = new EventLog("corpus", { limit: 50 });
log.on((event) => {
  if (event.level >= Level.WARN) {
    console.warn(`warn: ${event.message}`);
  }
});
log.add(Level.INFO, "started", { pid: process.pid });
log.add(Level.ERROR, "something failed", "code", 42, null, true);

(async () => {
  await retry(async (attempt) => {
    if (attempt < 2) throw new Error(`transient ${attempt}`);
    return attempt;
  });
  const events = log.filter((event) => event.level !== Level.DEBUG);
  console.log(summarise(events), slug("Hello, World!"));
  await log.flush("events.log");
})();
