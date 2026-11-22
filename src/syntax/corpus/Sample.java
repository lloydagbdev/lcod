import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.function.Function;
import java.util.stream.Collectors;

/**
 * A small task board: ordinary Java, written for the syntax corpus.
 * It uses records, generics, streams, annotations and both comment styles.
 */
public final class Sample {

    public static final int MAX_TASKS = 1024;
    private static final String VERSION = "4.2.0";
    private static final long MASK = 0xdeadbeefL;
    private static final int BITS = 0b1010_1010;
    private static final int OCTAL = 0755;
    private static final double PI = 3.14159_26535_89793;
    private static final char QUOTE = '\'';

    /** How urgent a task is. */
    public enum Priority {
        LOW(0),
        NORMAL(1),
        HIGH(2);

        private final int weight;

        Priority(int weight) {
            this.weight = weight;
        }

        public int weight() {
            return weight;
        }
    }

    /** A unit of work, with labels and an optional owner. */
    public record Task(long id, String title, Priority priority, boolean done, Optional<String> owner) {

        public Task(long id, String title) {
            this(id, title, Priority.NORMAL, false, Optional.empty());
        }

        public boolean isOpen() {
            return !done;
        }

        public Task assign(String who) {
            return new Task(id, title, priority, done, Optional.of(who));
        }
    }

    /** Anything a board can fail with. */
    public static final class BoardException extends Exception {
        public BoardException(String message) {
            super(message);
        }
    }

    public interface Store {
        long add(String title, Priority priority) throws BoardException;

        long openCount();
    }

    private static final class MemoryStore implements Store {
        private final List<Task> tasks = new ArrayList<>();
        private long nextId = 1;

        @Override
        public long add(String title, Priority priority) throws BoardException {
            if (tasks.size() >= MAX_TASKS) {
                throw new BoardException("board is full");
            }
            long id = nextId++;
            tasks.add(new Task(id, title.strip(), priority, false, Optional.empty()));
            return id;
        }

        @Override
        public long openCount() {
            return tasks.stream().filter(Task::isOpen).count();
        }
    }

    private static Optional<Priority> parsePriority(String text) {
        try {
            return Optional.of(Priority.valueOf(text.toUpperCase()));
        } catch (IllegalArgumentException err) {
            return Optional.empty();
        }
    }

    private static String describe(List<Task> tasks) {
        Map<Priority, Long> byPriority = tasks.stream()
                .collect(Collectors.groupingBy(Task::priority, Collectors.counting()));
        return byPriority.entrySet().stream()
                .map(entry -> entry.getKey() + "=" + entry.getValue())
                .sorted()
                .collect(Collectors.joining(", ", "[", "]"));
    }

    public static void main(String[] args) {
        Store store = new MemoryStore();
        List<Task> seen = new ArrayList<>();
        String raw = """
                a text block keeps
                its lines and "quotes"
                """;

        try {
            long urgent = store.add("fix the \"urgent\" bug\n", Priority.HIGH);
            seen.add(new Task(urgent, "first", Priority.HIGH, false, Optional.of("ada")));
            store.add("write docs\twith tabs", Priority.LOW);
            store.add("ship it", Priority.NORMAL);
        } catch (BoardException err) {
            System.err.println("add failed: " + err.getMessage());
        }

        Function<Task, String> format = task -> "#" + task.id() + ' ' + task.title();

        for (Task task : seen) {
            if (task.isOpen() && task.priority() == Priority.HIGH) {
                System.out.println(format.apply(task));
            }
        }

        int i = 0;
        while (i < 3) {
            i++;
        }
        do {
            i--;
        } while (i > 0);

        switch (seen.size()) {
            case 0 -> System.out.println("empty");
            case 1 -> System.out.println("one");
            default -> System.out.println("many");
        }

        System.out.printf("v%s open=%d pi=%.4f mask=%x bits=%d oct=%d quote=%c%n",
                VERSION, store.openCount(), PI, MASK, BITS, OCTAL, QUOTE);
        System.out.println(raw + " " + describe(seen));
        parsePriority(args.length > 0 ? args[0] : "high").ifPresent(p -> System.out.println(p.weight()));
    }
}
