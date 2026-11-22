// A small task board: ordinary Kotlin, written for the syntax corpus.
package corpus.board

import java.time.Instant
import java.util.concurrent.ConcurrentHashMap
import kotlin.math.abs

const val MAX_TASKS = 1_024
const val VERSION = "1.9.0"
const val MASK = 0xdead_beef
val BITS = 0b1010_1010
val OCTAL = 0755

/**
 * How urgent a task is.
 * The enum carries a weight and a label.
 */
enum class Priority(val weight: Int) {
    LOW(0),
    NORMAL(1),
    HIGH(2);

    fun label(): String = name.lowercase()
}

/** A unit of work with labels and an optional owner. */
data class Task(
    val id: Long,
    val title: String,
    val priority: Priority = Priority.NORMAL,
    val done: Boolean = false,
    val owner: String? = null,
    val labels: Map<String, String> = emptyMap(),
) {
    val isOpen: Boolean
        get() = !done

    fun assign(who: String): Task = copy(owner = who)

    fun describe(): String = "#$id $title (${priority.label()})"
}

/** Anything a board can fail with. */
sealed interface BoardError {
    data object Full : BoardError
    data class Missing(val id: Long) : BoardError
}

interface Store {
    @Throws(BoardError::class)
    fun add(title: String, priority: Priority = Priority.NORMAL): Long

    fun openCount(): Int
}

class MemoryStore(private val capacity: Int = MAX_TASKS) : Store {
    private val tasks = ConcurrentHashMap<Long, Task>()
    private var nextId = 1L

    override fun add(title: String, priority: Priority): Long {
        if (tasks.size >= capacity) {
            throw IllegalStateException("board is full")
        }
        val id = nextId++
        tasks[id] = Task(id, title.trim(), priority)
        return id
    }

    override fun openCount(): Int = tasks.values.count { it.isOpen }

    fun find(id: Long): Task? = tasks[id]
}

fun Store.addAll(titles: List<String>, priority: Priority = Priority.NORMAL): List<Long> =
    titles.map { add(it, priority) }

fun parsePriority(text: String): Priority? = when (text.lowercase()) {
    "low" -> Priority.LOW
    "normal" -> Priority.NORMAL
    "high" -> Priority.HIGH
    else -> null
}

/* A block comment with a "quote" and a tab\tinside it. */

fun main(args: Array<String>) {
    val store = MemoryStore()
    val urgent = store.add("fix the \"urgent\" bug\n", Priority.HIGH)
    store.add("write docs\twith tabs")
    store.addAll(listOf("ship it", "tell everyone"), Priority.LOW)

    val raw = """
        a raw-ish string keeps
        its lines and "quotes"
    """.trimIndent()

    val format = { task: Task -> "${task.id}: ${task.title}" }
    val open = store.openCount()
    val total = 3 + 4 * 5 - abs(-2)
    val ratio = 1.5e-3
    val letter: Char = 'x'
    val maybe: String? = null

    println("v$VERSION open=$open total=$total ratio=$ratio letter=$letter mask=$MASK")
    println(raw)

    for (i in 0 until 3) {
        if (i == 1) continue
        println(format(Task(i.toLong(), "task $i", Priority.NORMAL)))
    }

    var n = 0
    while (n < 2) {
        n++
    }
    do {
        n--
    } while (n > 0)

    try {
        val task = store.find(urgent) ?: throw BoardError.Missing(urgent)
        println(task.assign("ada").describe())
        parsePriority(args.firstOrNull() ?: "high")?.let { println(it.weight) }
    } catch (err: BoardError) {
        println("board error: $err")
    } finally {
        println("done, maybe=${maybe ?: "unset"}, bits=$BITS, octal=$OCTAL, at=${Instant.now()}")
    }
}
