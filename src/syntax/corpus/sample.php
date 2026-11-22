<?php

declare(strict_types=1);

namespace Corpus\Board;

use InvalidArgumentException;
use RuntimeException;
use function array_map, count, sprintf;

/**
 * A small task board: ordinary PHP 8, written for the syntax corpus.
 * It uses interfaces, promoted properties, match, arrow functions,
 * heredoc and nowdoc, and both comment styles.
 */
interface Store
{
    public function add(string $title, Priority $priority = Priority::Normal): int;

    public function openCount(): int;
}

enum Priority: int
{
    case Low = 0;
    case Normal = 1;
    case High = 2;

    public function label(): string
    {
        return match ($this) {
            Priority::Low => 'low',
            Priority::High => 'high',
            default => 'normal',
        };
    }
}

final class Task
{
    public function __construct(
        public readonly int $id,
        public string $title,
        public Priority $priority = Priority::Normal,
        public bool $done = false,
        public ?string $owner = null,
        public array $labels = [],
    ) {
    }

    public function isOpen(): bool
    {
        return !$this->done;
    }

    public function assign(string $who): static
    {
        $this->owner = $who;

        return $this;
    }

    public function describe(): string
    {
        return sprintf('#%d %s', $this->id, $this->title);
    }
}

final class MemoryStore implements Store
{
    /** @var array<int, Task> */
    private array $tasks = [];
    private int $nextId = 1;

    public const MAX_TASKS = 1024;
    public const VERSION = '2.3.0';
    public const MASK = 0xDEADBEEF;
    public const BITS = 0b1010_1010;
    public const OCTAL = 0755;

    public function add(string $title, Priority $priority = Priority::Normal): int
    {
        if (count($this->tasks) >= self::MAX_TASKS) {
            throw new RuntimeException('board is full');
        }
        $id = $this->nextId++;
        $this->tasks[$id] = new Task($id, trim($title), $priority);

        return $id;
    }

    public function openCount(): int
    {
        $open = array_filter($this->tasks, static fn (Task $task): bool => $task->isOpen());

        return count($open);
    }
}

/* A block comment with a "quote", a \ backslash and a tab	inside it. */

$store = new MemoryStore();
$urgent = $store->add("fix the \"urgent\" bug\n", Priority::High);
$store->add("write docs\twith tabs", Priority::Low);
$store->add('ship it', Priority::Normal);

$raw = <<<TEXT
a heredoc keeps $urgent and "quotes" and {$store::VERSION}
TEXT;

$literal = <<<'TEXT'
a nowdoc keeps $urgent literally and "quotes" as written
TEXT;

$labels = ['core', 'docs', 'build'];
$upper = array_map(static fn (string $label): string => strtoupper($label), $labels);

foreach ($upper as $index => $label) {
    if ($index === 'docs') {
        continue;
    }
    echo $label, PHP_EOL;
}

$count = 3 + 4 * 5 - 2 ** 3;
$ratio = 1.5e-3;
$letter = 'x';
$none = null;

printf(
    "v%s open=%d count=%d ratio=%g letter=%s mask=%x bits=%d oct=%d\n",
    MemoryStore::VERSION, $store->openCount(), $count, $ratio,
    $letter, MemoryStore::MASK, MemoryStore::BITS, MemoryStore::OCTAL,
);

$task = new Task($urgent, 'first', Priority::High);
if ($task instanceof Task && $task->isOpen()) {
    echo $task->assign('ada')->describe(), PHP_EOL;
}

try {
    $priority = Priority::High;
    echo $priority->label(), PHP_EOL;
} catch (InvalidArgumentException $err) {
    echo 'bad priority: ', $err->getMessage(), PHP_EOL;
} finally {
    echo $raw, PHP_EOL, $literal, PHP_EOL, $none ?? 'unset', PHP_EOL;
}
