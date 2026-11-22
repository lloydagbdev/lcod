/*
 * A tiny ring buffer and a few helpers.
 * Written for the syntax corpus; it is ordinary C, not copied from anywhere.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define SLOTS 16
#define VERSION "1.4.2"
#define SQUARE(x) ((x) * (x))
#define DEBUG 1

typedef enum {
    LEVEL_LOW = 0,
    LEVEL_NORMAL = 1,
    LEVEL_HIGH = 2,
    LEVEL_MAX = 0x7f
} level_t;

typedef struct item {
    uint64_t id;
    const char *name;
    level_t level;
    float weight;
    struct item *next;
} item_t;

typedef int (*compare_fn)(const item_t *a, const item_t *b);

static const double pi = 3.141592653589793;
static const unsigned long mask = 0xdeadbeefUL;
static const int bits = 0b1010;
static const int octal = 0755;
static char quote = '\'';

struct ring {
    item_t slots[SLOTS];
    size_t head;
    size_t tail;
    size_t count;
    char label[32];
};

static void ring_init(struct ring *r, const char *label)
{
    memset(r, 0, sizeof *r);
    snprintf(r->label, sizeof r->label, "%s\tready\n", label);
}

static int ring_push(struct ring *r, const item_t *it)
{
    if (r->count == SLOTS) {
        return -1; /* full: caller decides */
    }
    r->slots[r->tail] = *it;
    r->tail = (r->tail + 1) % SLOTS;
    r->count++;
    return 0;
}

static item_t *ring_pop(struct ring *r)
{
    if (r->count == 0)
        return NULL;
    item_t *it = &r->slots[r->head];
    r->head = (r->head + 1) % SLOTS;
    r->count--;
    return it;
}

static int by_level(const item_t *a, const item_t *b)
{
    return (int)b->level - (int)a->level;
}

static void sort_items(item_t *items, size_t n, compare_fn cmp)
{
    /* insertion sort: short lists, and it keeps the sample small */
    for (size_t i = 1; i < n; i++) {
        item_t key = items[i];
        size_t j = i;
        while (j > 0 && cmp(&items[j - 1], &key) > 0) {
            items[j] = items[j - 1];
            j--;
        }
        items[j] = key;
    }
}

int main(int argc, char **argv)
{
    struct ring r;
    item_t items[3] = {
        { .id = 1, .name = "alpha", .level = LEVEL_HIGH, .weight = 1.5f, .next = NULL },
        { .id = 2, .name = "beta", .level = LEVEL_LOW, .weight = 2.25, .next = NULL },
        { .id = 3, .name = "gamma", .level = LEVEL_NORMAL, .weight = 1e-3, .next = NULL },
    };

    ring_init(&r, argc > 1 ? argv[1] : "default");
    for (size_t i = 0; i < sizeof items / sizeof items[0]; i++) {
        if (ring_push(&r, &items[i]) != 0)
            fprintf(stderr, "ring is full after %zu items\n", i);
    }

    sort_items(items, 3, by_level);
    for (size_t i = 0; i < 3; i++) {
        printf("%s: %llu (%s) w=%.3f sq=%d\n",
               r.label, (unsigned long long)items[i].id, items[i].name,
               (double)items[i].weight, SQUARE((int)items[i].level));
    }

    item_t *popped = ring_pop(&r);
    while (popped != NULL) {
        if (popped->level > LEVEL_LOW && (popped->id & mask) != 0)
            puts("high priority");
        popped = ring_pop(&r);
    }

#if DEBUG
    printf("version=%s bits=%d octal=%d quote=%c\n", VERSION, bits, octal, quote);
#endif
    return EXIT_SUCCESS;
}
