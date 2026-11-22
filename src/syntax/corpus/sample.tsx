// A small React-style component set, written for the syntax corpus.
import { useCallback, useEffect, useMemo, useState } from "react";

interface Item {
  id: number;
  title: string;
  done: boolean;
  priority: "low" | "normal" | "high";
}

interface ListProps {
  title: string;
  initial?: Item[];
  onCount?: (count: number) => void;
}

const LIMIT = 100;
const DEFAULT_ITEMS: Item[] = [
  { id: 1, title: "first \"quoted\" item", done: false, priority: "high" },
  { id: 2, title: "second item", done: true, priority: "low" },
];

/* A filter button. */
function FilterButton(props: {
  active: boolean;
  label: string;
  onClick: () => void;
}): JSX.Element {
  const { active, label, onClick } = props;
  return (
    <button
      type="button"
      className={active ? "filter filter--active" : "filter"}
      aria-pressed={active}
      onClick={onClick}
    >
      {label}
    </button>
  );
}

export function TaskList({ title, initial = DEFAULT_ITEMS, onCount }: ListProps): JSX.Element {
  const [items, setItems] = useState<Item[]>(initial);
  const [filter, setFilter] = useState<"all" | "open" | "done">("all");
  const [text, setText] = useState("");

  useEffect(() => {
    onCount?.(items.length);
  }, [items, onCount]);

  const shown = useMemo(() => {
    return items
      .filter((item) => filter === "all" || (filter === "done" ? item.done : !item.done))
      .slice(0, LIMIT);
  }, [items, filter]);

  const toggle = useCallback((id: number) => {
    setItems((current) =>
      current.map((item) => (item.id === id ? { ...item, done: !item.done } : item)),
    );
  }, []);

  const add = () => {
    const trimmed = text.trim();
    if (!trimmed) return;
    setItems((current) => [
      ...current,
      { id: Date.now(), title: trimmed, done: false, priority: "normal" },
    ]);
    setText("");
  };

  return (
    <section className="task-list" data-count={shown.length}>
      <header>
        <h2>{title}</h2>
        <span>{shown.length} shown</span>
      </header>

      <div className="filters">
        {(["all", "open", "done"] as const).map((value) => (
          <FilterButton
            key={value}
            active={filter === value}
            label={value}
            onClick={() => setFilter(value)}
          />
        ))}
      </div>

      <ul>
        {shown.map((item) => (
          <li key={item.id} className={item.done ? "done" : undefined}>
            <label>
              <input type="checkbox" checked={item.done} onChange={() => toggle(item.id)} />
              {item.title}
            </label>
            {item.priority === "high" && <strong>!</strong>}
          </li>
        ))}
        {shown.length === 0 && <li className="empty">nothing to do</li>}
      </ul>

      <form
        onSubmit={(event) => {
          event.preventDefault();
          add();
        }}
      >
        <input
          value={text}
          placeholder="new task"
          onChange={(event) => setText(event.currentTarget.value)}
        />
        <button type="submit" disabled={!text.trim()}>
          Add
        </button>
      </form>

      <>
        <p title="escapes: \t tab, \\ backslash">
          {items.length > 0 ? `${items.length} total` : "empty"}
        </p>
        {/* A JSX comment inside a fragment. */}
        <footer>
          <small>priority values: {(["low", "normal", "high"] as const).join(" / ")}</small>
        </footer>
      </>
    </section>
  );
}

export default TaskList;
